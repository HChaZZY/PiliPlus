import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

class CdnNetwork {
  const CdnNetwork(this.id, this.wifi);

  final String id;
  final bool wifi;
}

class CdnHistory {
  @visibleForTesting
  CdnHistory({
    this._now = DateTime.now,
    this._network = _currentNetwork,
    this._read,
    this._write,
  });

  static const _cacheKey = 'cdnHistory.v1';
  static const _channel = MethodChannel('com.example.piliplus/cdn_network');
  static const _maxEntries = 128;
  static final instance = CdnHistory(
    read: () => GStorage.localCache.get(_cacheKey),
    write: (data) async {
      final box = GStorage.localCache;
      if (box.isOpen) await box.put(_cacheKey, data);
    },
  );

  final DateTime Function() _now;
  final Future<CdnNetwork> Function() _network;
  final Object? Function()? _read;
  final Future<void> Function(Map<String, List<num?>>)? _write;
  final _entries = <String, _Quality>{};
  bool _loaded = false;
  Future<CdnNetwork>? _pending;
  Timer? _saveTimer;

  static Future<CdnNetwork> _currentNetwork() async {
    if (Platform.isAndroid) {
      try {
        final id = await _channel.invokeMethod<String>('scope');
        if (id != null) return CdnNetwork(id, id.startsWith('wifi:'));
      } on MissingPluginException {
        // The audio service can outlive the activity.
      } on PlatformException {
        // Fall back to the coarse transport if link properties are unavailable.
      }
    }
    final wifi = await ConnectivityUtils.isWiFi;
    return CdnNetwork(wifi ? 'wifi' : 'cell', wifi);
  }

  Future<CdnNetwork> scope() {
    final network = _pending ??= _network().whenComplete(() => _pending = null);
    if (!_loaded) {
      _loaded = true;
      final stored = _read?.call();
      if (stored is Map) {
        final now = _now().millisecondsSinceEpoch;
        for (final e in stored.entries) {
          final key = e.key;
          if (key is! String || !_digest.hasMatch(key)) continue;
          final quality = _Quality.restore(e.value);
          if (quality == null || quality.expired(now)) continue;
          _entries[key] = quality;
          if (_entries.length == _maxEntries) break;
        }
      }
    }
    return network;
  }

  static final _digest = RegExp(r'^[0-9a-f]{24}$');
  static String? _key(String scope, String url, bool audio) {
    if (scope.isEmpty || scope == 'offline') return null;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    final bytes = utf8.encode('$scope|$audio|${uri.origin}');
    return sha256.convert(bytes).toString().substring(0, 24);
  }

  List<String> ranked(String scope, List<String> urls, {bool audio = false}) {
    final now = _now().millisecondsSinceEpoch;
    final scored =
        [
          for (final (index, url) in urls.indexed)
            (
              index: index,
              score:
                  _entries[_key(scope, url, audio)]?.score(now, audio) ??
                  _Quality.unknown,
            ),
        ]..sort((a, b) {
          final cmp = b.score.compareTo(a.score);
          return cmp == 0 ? a.index.compareTo(b.index) : cmp;
        });
    return [for (final item in scored) urls[item.index]];
  }

  bool shouldRace(String scope, List<String> ranked, {bool audio = false}) {
    if (ranked.length < 2) return false;
    final first = _entries[_key(scope, ranked.first, audio)];
    return first == null ||
        !first.healthy(_now().millisecondsSinceEpoch, audio);
  }

  void record(
    String scope,
    String url, {
    bool audio = false,
    int? ttfbMs,
    int bytes = 0,
    int elapsedMs = 0,
    bool? success,
    bool? stalled,
  }) {
    final key = _key(scope, url, audio);
    if (key == null) return;
    final delay = ttfbMs != null && ttfbMs >= 0 ? ttfbMs.toDouble() : null;
    final mbps = bytes > 0 && elapsedMs > 0 ? bytes * .008 / elapsedMs : null;
    if (delay == null && mbps == null && success == null && stalled == null) {
      return;
    }
    final now = _now().millisecondsSinceEpoch;
    final previous = _entries.remove(key);
    final quality = previous == null || previous.expired(now)
        ? _Quality(now)
        : previous;
    _entries[key] = quality..update(now, delay, mbps, success, stalled);
    if (_entries.length > _maxEntries) _entries.remove(_entries.keys.first);
    if (_write != null) {
      _saveTimer ??= Timer(const Duration(seconds: 10), flush);
    }
  }

  Future<void> flush() async {
    if (_saveTimer == null) return;
    _saveTimer!.cancel();
    _saveTimer = null;
    final now = _now().millisecondsSinceEpoch;
    _entries.removeWhere((_, value) => value.expired(now));
    await _write!({for (final e in _entries.entries) e.key: e.value.encode()});
  }
}

class _Quality {
  _Quality(this.updated);

  static const unknown = .6;
  static const _ttl = Duration.millisecondsPerDay;
  static const _fresh = 15 * Duration.millisecondsPerMinute;
  static const _cooldown = 90 * Duration.millisecondsPerSecond;

  int updated;
  int? measured;
  int? failed;
  double? ttfb;
  double? mbps;
  double? reliability;
  double stability = 1;
  double? stalls;

  bool expired(int now) => now < updated || now - updated >= _ttl;
  bool fresh(int now) => measured != null && now - measured! < _fresh;

  static double _average(double? previous, double sample) =>
      previous == null ? sample : previous * .75 + sample * .25;

  void update(int now, double? delay, double? rate, bool? ok, bool? stalled) {
    if (ok != false && (delay != null || rate != null)) {
      if (!fresh(now)) {
        ttfb = mbps = null;
        stability = 1;
      }
      if (delay != null) ttfb = _average(ttfb, delay);
      if (rate != null) {
        final previous = mbps;
        if (previous != null) {
          stability = _average(
            stability,
            min(rate, previous) / max(rate, previous),
          );
        }
        mbps = _average(previous, rate);
      }
      measured = now;
    }
    if (ok != null) reliability = _average(reliability, ok ? 1 : 0);
    if (stalled != null) stalls = _average(stalls, stalled ? 1 : 0);
    if (ok == false || stalled == true) failed = now;
    updated = now;
  }

  double score(int now, bool audio) {
    if (expired(now)) return unknown;
    if (failed != null && now - failed! < _cooldown) return -1;
    final latency = ttfb == null ? .5 : 200 / (200 + ttfb!);
    final speed = mbps == null ? .5 : mbps! / (mbps! + (audio ? .6 : 8));
    final rating =
        .3 * latency +
        .3 * speed +
        .2 * (reliability ?? .5) +
        .1 * stability +
        .1 * (1 - (stalls ?? 0));
    return fresh(now) ? rating : unknown + .25 * (rating - unknown);
  }

  bool healthy(int now, bool audio) =>
      fresh(now) &&
      score(now, audio) >= .68 &&
      (ttfb ?? 0) <= 350 &&
      (mbps ?? double.infinity) >= (audio ? .4 : 3) &&
      (reliability ?? 1) >= .8 &&
      (stalls ?? 0) < .25;

  List<num?> encode() => [
    updated,
    measured,
    failed,
    ttfb,
    mbps,
    reliability,
    stability,
    stalls,
  ];

  static _Quality? restore(Object? value) {
    if (value case [
      int updated,
      int? measured,
      int? failed,
      double? ttfb,
      double? mbps,
      double? reliability,
      double stability,
      double? stalls,
    ]) {
      if ((measured ?? 0) > updated ||
          (failed ?? 0) > updated ||
          (ttfb != null && (!ttfb.isFinite || ttfb < 0)) ||
          (mbps != null && (!mbps.isFinite || mbps <= 0)) ||
          [
            reliability,
            stability,
            stalls,
          ].any((v) => v != null && !(v >= 0 && v <= 1))) {
        return null;
      }
      return _Quality(updated)
        ..measured = measured
        ..failed = failed
        ..ttfb = ttfb
        ..mbps = mbps
        ..reliability = reliability
        ..stability = stability
        ..stalls = stalls;
    }
    return null;
  }
}
