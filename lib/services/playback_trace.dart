import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';

final class PlaybackRecord {
  PlaybackRecord._(this._mode, this._data);

  String _mode;
  final Map<String, int> _data;
  bool _live = false;

  String get mode => _mode;
  bool get live => _live;
  DateTime get time => DateTime.fromMillisecondsSinceEpoch(_data['time']!);
  bool get manual => _data.containsKey('manual');
  bool get preparedFrame => _data.containsKey('preparedFrame');
  bool get preloaded => _data.containsKey('preloaded');
  bool get resumed => _data.containsKey('resumed');
  bool get audioOnly => _data.containsKey('audioOnly');
  int? get firstMs => _data['frame'];
  bool get rendered => _data['rendered'] == 1;
  int? get seekMs => _data['seek'];
  bool get seekRendered => _data['seekRendered'] == 1;
  int? get peak => _data['peak'];
  int? stage(String name) => _data[name];

  double? get mbps => switch (_data['bytes5s']) {
    final bytes? => bytes * 8 / 5000000,
    null => null,
  };

  int? get extraBytes => switch ((_data['received'], _data['delivered'])) {
    (final received?, final delivered?) => max(0, received - delivered),
    _ => null,
  };

  double? get stallRatio {
    final active = _data['active'] ?? 0;
    return active < 1000 ? null : (_data['stall'] ?? 0) / active;
  }
}

final class PlaybackTrace {
  PlaybackTrace({this._elapsedMs});

  static const stages = {
    'network': '网络检测',
    'playurl': '播放接口',
    'warm': '播放器预热',
    'tracks': '选定轨道',
    'source': '选定线路',
    'open': '打开媒体',
    'ready': '播放器就绪',
    'video': '视频首包',
    'audio': '音频首包',
    'videoFallback': '视频回退直连',
    'audioFallback': '音频回退直连',
  };
  static const _modes = {'普通 CDN', 'CDN 竞速', 'PCDN', '直连', '仅音频'};
  static const _key = 'playbackTraceV1';
  static const _limit = 40;
  static const _retention = Duration(days: 7);
  static final _history = ValueNotifier<List<PlaybackRecord>>(_load());
  static ValueListenable<List<PlaybackRecord>> get recent => _history;
  static bool _queued = false;

  static Box<dynamic>? get _cache =>
      Hive.isBoxOpen('localCache') ? Hive.box('localCache') : null;

  static List<PlaybackRecord> _load() {
    final saved = _cache?.get(_key);
    if (saved is! List) return const [];
    final cutoff = DateTime.now().subtract(_retention).millisecondsSinceEpoch;
    final records = [
      for (final row in saved.take(_limit))
        if (row case {'mode': final String mode, 'data': final Map data})
          if (data['time'] is int && data['time'] >= cutoff)
            PlaybackRecord._(_modes.contains(mode) ? mode : '其他', {
              for (final MapEntry(:key, :value) in data.entries)
                if (key is String && value is int) key: value,
            }),
    ];
    if (records.length != saved.length) _save();
    return List.unmodifiable(records);
  }

  static void _save() {
    if (_queued) return;
    _queued = true;
    scheduleMicrotask(() async {
      _queued = false;
      final box = _cache;
      if (box == null) return;
      final rows = [
        for (final item in _history.value)
          {
            'mode': item.mode,
            'data': {...item._data},
          },
      ];
      try {
        if (rows.isEmpty) {
          await box.delete(_key);
        } else {
          await box.put(_key, rows);
        }
      } catch (error, stack) {
        FlutterError.reportError(
          FlutterErrorDetails(exception: error, stack: stack),
        );
      }
    });
  }

  static void clear() {
    _history.value = const [];
    _save();
  }

  static ({int p50, int p95, int count})? percentiles(Iterable<int?> values) {
    final sorted = values.whereType<int>().toList()..sort();
    final count = sorted.length;
    if (count == 0) return null;
    int rank(int p) => sorted[(count * p - 1) ~/ 100];
    return (p50: rank(50), p95: rank(95), count: count);
  }

  final Stopwatch _watch = Stopwatch()..start();
  final int Function()? _elapsedMs;
  int _origin = 0;
  int get _now => (_elapsedMs?.call() ?? _watch.elapsedMilliseconds) - _origin;
  final _record = PlaybackRecord._('其他', {
    'time': DateTime.now().millisecondsSinceEpoch,
  });
  Map<String, int> get _data => _record._data;
  bool _visible = false;
  bool _done = false;
  bool _playing = false;
  bool _buffering = false;
  bool _started = false;
  bool _interrupted = false;
  int _last = 0;
  (int, bool)? _pendingFrame;
  Duration? _target;
  int _seekStart = 0;
  bool _seeking = false;
  int? _trafficStart;
  int _baseBytes = 0;
  int _lastTraffic = 0;

  void _publish() {
    if (_visible) {
      _history.value = List.unmodifiable(_history.value);
    } else {
      _visible = true;
      final cutoff = DateTime.now().subtract(_retention);
      _history.value = List.unmodifiable([
        _record,
        ..._history.value
            .where((r) => !r.time.isBefore(cutoff))
            .take(_limit - 1),
      ]);
    }
  }

  void mark(String name) {
    if (_done || !stages.containsKey(name) || _data.containsKey(name)) return;
    _data[name] = _now;
    if (_visible) _publish();
  }

  void manualStart() {
    if (_done || _playing || _record.manual || _record.firstMs != null) return;
    _origin += _now;
    _last = _lastTraffic = 0;
    _trafficStart = null;
    _data
      ..removeWhere((key, _) => stages.containsKey(key))
      ..['time'] = DateTime.now().millisecondsSinceEpoch
      ..['manual'] = 1;
    if (_pendingFrame != null) {
      _pendingFrame = null;
      _data['preparedFrame'] = 1;
      _started = !_buffering;
    }
  }

  void route(
    String mode, {
    bool preloaded = false,
    bool resumed = false,
    bool audioOnly = false,
  }) {
    if (_done) return;
    _record
      .._mode = _modes.contains(mode) ? mode : '其他'
      .._live = true;
    if (preloaded) _data['preloaded'] = 1;
    if (resumed) _data['resumed'] = 1;
    if (audioOnly || mode == '仅音频') _data['audioOnly'] = 1;
    _publish();
  }

  int _advance() {
    final now = _now;
    final delta = now - _last;
    _last = now;
    if (_playing && !_seeking && _started) {
      _data['active'] = (_data['active'] ?? 0) + delta;
      if (_buffering) _data['stall'] = (_data['stall'] ?? 0) + delta;
    }
    return now;
  }

  void buffering(bool value) {
    if (_done || value == _buffering) return;
    _advance();
    _buffering = value;
    if (!value &&
        (_record.firstMs != null ||
            _record.preparedFrame ||
            _record.seekMs != null)) {
      _started = true;
    }
    if (_visible) _publish();
  }

  void playing(bool value) {
    if (_done || value == _playing) return;
    final now = _advance();
    _playing = value;
    if (!value) {
      _interrupted = true;
      _seeking = false;
      _target = null;
    } else if (_pendingFrame case (final ms, final rendered)) {
      if (now - ms > 250) _interrupted = true;
      if (!_interrupted) _first(ms, rendered);
      _pendingFrame = null;
    }
    if (_visible) _publish();
  }

  void _first(int now, bool rendered) {
    _data['frame'] = now;
    _data['rendered'] = rendered ? 1 : 0;
    _started = !_buffering;
  }

  void frame(Duration? seek, bool rendered) {
    if (_done || _record.audioOnly) return;
    if (seek == null) {
      if (_interrupted ||
          _record.rendered ||
          (!rendered && _record.firstMs != null)) {
        return;
      }
      if (!_playing) {
        if (_pendingFrame == null || rendered) _pendingFrame = (_now, rendered);
        return;
      }
      _first(_advance(), rendered);
    } else {
      if (!_playing || _target != seek || (!_seeking && !rendered)) return;
      _data['seek'] = _advance() - _seekStart;
      _data['seekRendered'] = rendered ? 1 : 0;
      _seeking = false;
      _started = !_buffering;
      if (rendered) _target = null;
    }
    _publish();
    if (seek == null && _visible) _save();
  }

  void seek(Duration position) {
    if (_done || _record.audioOnly) return;
    _interrupted = true;
    _seekStart = _advance();
    _target = _playing ? position : null;
    _seeking = _playing;
  }

  void traffic({
    required int received,
    required int delivered,
    required int concurrency,
  }) {
    if (_done) return;
    final now = _advance();
    final start = _trafficStart;
    if (start == null) {
      _trafficStart = now;
      _baseBytes = delivered;
    } else if (!_interrupted &&
        now - start >= 5000 &&
        _lastTraffic - start < 5000) {
      final end = start + 5000;
      final previous = _data['delivered'] ?? 0;
      final gap = now - _lastTraffic;
      if (_playing && delivered >= previous && (now == end || gap <= 2000)) {
        final bytes =
            previous +
            (delivered - previous) * (end - _lastTraffic) ~/ gap -
            _baseBytes;
        if (bytes > 0) _data['bytes5s'] = bytes;
      }
      if (_visible) _save();
    }
    _lastTraffic = now;
    if (received > 0 || delivered > 0) {
      _data['received'] = received;
      _data['delivered'] = delivered;
    }
    if (concurrency > (_record.peak ?? 0)) _data['peak'] = concurrency;
    if (_visible) _publish();
  }

  void finish() {
    if (_done) return;
    _advance();
    _done = true;
    _watch.stop();
    _record._live = false;
    if (_visible) {
      _publish();
      _save();
    }
  }
}
