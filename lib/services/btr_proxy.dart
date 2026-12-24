import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_race.dart';
import 'package:PiliPlus/services/dash_index.dart';
import 'package:flutter/foundation.dart' show listEquals;

const _kib = 1024;

class BtrProxy {
  BtrProxy(
    List<String> urls, {
    required String userAgent,
    required String referer,
    String? proxy,
    this.audio = false,
    this.peer = true,
    this.race = true,
    this.bandwidth = 0,
    this.speed,
    this.bufferSeconds,
    this.onSample,
    this.segmentBase,
    Duration? startAt,
    void Function()? onFirstByte,
  }) : _urls = urls.toSet().toList(),
       _position = startAt,
       _width = peer && !audio ? 2 : 1 {
    if (_urls.isEmpty) throw ArgumentError.value(urls, 'urls');
    _race = CdnRace(
      userAgent: userAgent,
      referer: referer,
      proxy: proxy,
      audio: audio,
      keepWinner: true,
      onFirstByte: onFirstByte,
      onSample: onSample,
      onPrefix: _receivePrefix,
    );
  }

  final List<String> _urls;
  final bool audio;
  final bool peer;
  final bool race;
  final int bandwidth;
  final double Function()? speed;
  final double Function()? bufferSeconds;
  final CdnSample? onSample;
  final Map? segmentBase;
  late final CdnRace _race;

  final _nodes = <_Node>[];
  final _streams = <_Transfer>{};
  final _pending = <_Piece>[];
  final _active = <_Piece>{};
  _Piece? _rescue;
  bool _scheduling = false;
  int _width;
  int _good = 0;
  int _slow = 0;
  double _laneRate = 0;
  int _received = 0;
  int _delivered = 0;
  String? _latest;
  String? winner;
  int get receivedBytes => _received + _race.receivedBytes;
  int get deliveredBytes => _delivered;
  bool get direct => _direct;
  int get concurrency => _closed ? 0 : _width;
  String? get activeUrl => _latest ?? winner ?? _urls.first;
  String get _fallback => winner ?? _urls.first;
  double get _buffer => bufferSeconds?.call() ?? 0;

  HttpServer? _server;
  Future<void>? _ready;
  Future<String>? _bound;
  late final String _path;
  bool _closed = false;
  bool _direct = false;
  bool _opening = true;
  int _size = 0;
  static final _range = RegExp(r'^bytes=(\d*)-(\d*)$', caseSensitive: false);

  Uint8List _prefix = Uint8List(0);
  int _length = 0;
  int _target = 0;
  Completer<void>? _progress;
  Future<void>? _warming;
  _Piece? _prefixPiece;
  _Piece? _seekPiece;
  ({int start, Uint8List bytes})? _location;
  Duration? _position;
  DashIndex? _index;

  Future<String> start({bool eager = false}) async {
    if (_closed) return _fallback;
    final ready = _ready ??= _prepare();
    if (!eager) await ready;
    if (_closed || _direct) return _fallback;
    return _bound ??= _bind();
  }

  Future<void> _prepare() async {
    final url = winner = await _race.run(_urls, race: race);
    _opening = false;
    _notify();
    final sample = _race.sample;
    if (_closed || url == null || sample == null) {
      _direct = true;
      return;
    }
    _nodes.add(
      _Node(url)
        ..verified = true
        ..idle.add(_race.takeClient()!),
    );
    _nodes.addAll(_urls.where((s) => s != url).take(3).map(_Node.new));
    _receivePrefix(sample.total, sample.bytes);
    final header = DashIndex.headerLength(segmentBase);
    if (header > 0 && header <= _size) {
      _target = header;
      if (_length < header) {
        unawaited(_warm());
      } else {
        _parseIndex();
      }
    }
  }

  Future<String> _bind() async {
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(24, (_) => random.nextInt(256)),
    );
    final ext = switch (Uri.tryParse(_urls.first)?.path
        .split('.')
        .last
        .toLowerCase()) {
      'flv' => 'flv',
      'mp4' => 'mp4',
      'm4a' => 'm4a',
      _ => 'm4s',
    };
    _path = '/$token/${audio ? "audio" : "video"}.$ext';
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (_closed || _direct) {
        await server.close(force: true);
        return _fallback;
      }
      _server = server;
      server.listen(_serve, onError: (Object error) => close());
      return 'http://127.0.0.1:${server.port}$_path';
    } on SocketException {
      _direct = true;
      await close();
      return _fallback;
    }
  }

  void _notify() {
    _progress?.complete();
    _progress = null;
  }

  Future<void> get _nextData => (_progress ??= Completer<void>()).future;

  void _receivePrefix(int total, Uint8List bytes) {
    if (_closed) return;
    _size = total;
    _prefix = bytes;
    _length = bytes.length;
    _notify();
  }

  Future<void> prefetch(int bytes) async {
    if (_closed || bytes <= 0) return;
    await _ready;
    if (_closed || _direct || _opening) return;
    _target = max(_target, min(bytes, min(2 * 1024 * _kib, _size)));
    if (_length < _target) await _warm();
  }

  Future<void> _warm() => _warming ??= _extend().whenComplete(() {
    _warming = null;
    _notify();
  });

  void _append(Uint8List chunk) {
    _prefix.setRange(_length, _length + chunk.length, chunk);
    _length += chunk.length;
    _notify();
  }

  Future<void> _extend() async {
    final header = DashIndex.headerLength(segmentBase);
    while (!_closed && !_direct && _length < _target) {
      if (_prefix.length < _target) {
        _prefix = Uint8List(_target)..setRange(0, _length, _prefix);
      }
      final end = min(_target, _length + 256 * _kib) - 1;
      final piece = _prefixPiece = _Piece(this, _length, end)..sink = _append;
      _schedule(piece);
      final data = await piece.result;
      _prefixPiece = null;
      if (_closed || data == null) break;
      _append(data);
      if (header > 0 && piece.start < header && _length >= header) {
        _parseIndex();
      }
    }
  }

  void _parseIndex() {
    _index = DashIndex.parse(
      segmentBase,
      Uint8List.sublistView(_prefix, 0, _length),
      total: _size,
    );
    if (_position case final position?) seek(position);
  }

  void seek(Duration position) {
    if (_closed || _direct) return;
    _position = position;
    final range = _index?.rangeAt(position);
    final start = range == null || position <= Duration.zero
        ? null
        : max(range.start, _length);
    if (_seekPiece case final current?) {
      if (current.start == start) return;
      _seekPiece = null;
      current.cancel();
      _notify();
    }
    if (range == null ||
        start == null ||
        range.end < start ||
        _location?.start == start ||
        start < _target && _warming != null) {
      return;
    }
    final end =
        start + min<int>(range.end - start, (audio ? 16 : 64) * _kib - 1);
    final piece = _seekPiece = _Piece(this, start, end);
    _schedule(piece);
    piece.result.then((bytes) {
      if (_seekPiece != piece) return;
      _seekPiece = null;
      if (!_closed && bytes != null) _location = (start: start, bytes: bytes);
      _notify();
    });
  }

  Uint8List? _cached(int cursor, int end) {
    if (cursor < _length) {
      return Uint8List.sublistView(_prefix, cursor, min(_length, end + 1));
    }
    if (_location case final cached?) {
      final offset = cursor - cached.start;
      if (offset >= 0 && offset < cached.bytes.length) {
        return Uint8List.sublistView(
          cached.bytes,
          offset,
          min(cached.bytes.length, end - cached.start + 1),
        );
      }
    }
    return null;
  }

  int _limit(int start, int end) {
    final location = _location?.start;
    final seeking = _seekPiece?.start;
    if (location != null && location > start) end = min(end, location - 1);
    if (seeking != null && seeking > start) end = min(end, seeking - 1);
    return end;
  }

  (int, int)? _parse(String? range) {
    if (range == null) return (0, _size - 1);
    final match = _range.firstMatch(range);
    if (match == null) return null;
    if (match[1]!.isEmpty) {
      final suffix = int.tryParse(match[2]!) ?? 0;
      return suffix > 0 ? (max(0, _size - suffix), _size - 1) : null;
    }
    final start = int.tryParse(match[1]!);
    final end = match[2]!.isEmpty ? _size - 1 : int.tryParse(match[2]!);
    if (start == null || end == null || start >= _size || end < start) {
      return null;
    }
    return (start, min(end, _size - 1));
  }

  void _redirect(HttpResponse out) {
    out
      ..statusCode = HttpStatus.temporaryRedirect
      ..contentLength = 0;
    out.headers
      ..removeAll(HttpHeaders.contentRangeHeader)
      ..set(HttpHeaders.locationHeader, _fallback);
  }

  String get _type {
    final type = _race.contentType;
    if (audio && type == 'video/mp4') return 'audio/mp4';
    if (type != null &&
        (type.startsWith('audio/') || type.startsWith('video/'))) {
      return type;
    }
    if (_path.endsWith('.flv')) return 'video/x-flv';
    return audio ? 'audio/mp4' : 'video/mp4';
  }

  Future<void> _serve(HttpRequest request) async {
    final out = request.response;
    _Transfer? transfer;
    try {
      if (_closed || request.uri.path != _path) {
        out.statusCode = 404;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        out.statusCode = 405;
        return;
      }
      while (!_closed && _opening && _size == 0) {
        await _nextData;
      }
      if (_closed) return;
      if (_direct) return _redirect(out);
      final range = request.headers[HttpHeaders.rangeHeader]?.join(',');
      final bounds = _parse(range);
      if (bounds == null) {
        out.statusCode = 416;
        out.headers.set('content-range', 'bytes */$_size');
        return;
      }
      final (start, end) = bounds;
      out.headers
        ..set('accept-ranges', 'bytes')
        ..set('content-type', _type)
        ..set('cache-control', 'no-store');
      if (range != null) {
        out.statusCode = 206;
        out.headers.set('content-range', 'bytes $start-$end/$_size');
      }
      out.contentLength = end - start + 1;
      if (request.method == 'HEAD') return;
      out.bufferOutput = false;
      if (_streams.length >= 2) _streams.first.cancel();
      final stream = transfer = _Transfer(this, out);
      _streams.add(stream);
      unawaited(
        out.done.then<void>(
          (_) => stream.cancel(),
          onError: (Object _) => stream.cancel(),
        ),
      );
      final ok = await stream.send(start, end);
      if (!ok && !stream.cancelled) {
        _direct = true;
        if (!stream.started) _redirect(out);
      }
    } on IOException {
      transfer?.cancel();
    } on StateError {
      if (!_closed && transfer?.cancelled != true) rethrow;
    } finally {
      transfer?.cancel();
      try {
        await out.close();
      } on IOException {
        // A seek can disconnect before the last flush.
      }
    }
  }

  void _schedule(_Piece piece) {
    _pending.add(piece);
    _pump();
  }

  void _pump() {
    if (_scheduling || _closed) return;
    _scheduling = true;
    while (_active.length < _width && _pending.isNotEmpty) {
      final next = _pending.reduce((a, b) => a.priority <= b.priority ? a : b);
      _pending.remove(next);
      _active.add(next);
      next.startDownload();
    }
    _scheduling = false;
  }

  void _tune(int length, int ms) {
    if (audio || length < 32 * _kib) return;
    final rate = length * 8000 / ms;
    final weight = length < 128 * _kib ? .2 : .5;
    _laneRate = _laneRate == 0 ? rate : _laneRate + (rate - _laneRate) * weight;
    final buffer = _buffer;
    final demand = bandwidth * (speed?.call() ?? 1);
    final ratio = demand > 0 ? _laneRate * _width / demand : 0.0;
    final low = demand > 0
        ? ratio < 1.3 && buffer < 3 || ratio < 1 && buffer < 8
        : ms > 150 && buffer < 3;
    final high = demand > 0
        ? ratio * (_width - 1) / _width > 1.5 || buffer > 12
        : ms < 20 && _width > (peer ? 2 : 1);
    _slow = low ? _slow + 1 : 0;
    _good = high ? _good + 1 : 0;
    if (_slow >= 2 && _width < 4) {
      _width++;
      _slow = 0;
    } else if (_good >= 6 && _width > 1) {
      _width--;
      _good = 0;
    }
  }

  int _pieceSize(int index) {
    if (audio) return (16 << min(3, index)) * _kib;
    if (index < 3) return (32 << index) * _kib;
    if (_laneRate > 0 && _buffer < 3) {
      if (_laneRate < 1e6) return 64 * _kib;
      if (_laneRate < 3e6) return 128 * _kib;
    }
    if (_laneRate >= 120e6 && _buffer >= 6) return 1024 * _kib;
    if (_laneRate >= 50e6 && _buffer >= 3) return 512 * _kib;
    return 256 * _kib;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _race.cancel();
    _notify();
    for (final stream in _streams.toList()) {
      stream.cancel();
    }
    for (final piece in [..._pending, ..._active]) {
      piece.cancel();
    }
    for (final node in _nodes) {
      for (final client in node.idle) {
        client.close(force: true);
      }
      node.idle.clear();
    }
    _prefix = Uint8List(0);
    _length = 0;
    _location = null;
    await _server?.close(force: true);
  }
}

class _Node {
  _Node(this.url);
  final String url;
  final idle = <HttpClient>[];
  bool verified = false;
  bool excluded = false;
  int busy = 0;
  double millis = 0;

  double get score => busy > 0 && !verified
      ? double.infinity
      : (busy + 1) * (millis == 0 ? 200 : millis);
}

class _Transfer {
  _Transfer(this.proxy, this.out);
  final BtrProxy proxy;
  final HttpResponse out;
  final queue = Queue<_Piece>();
  bool cancelled = false;
  bool started = false;

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    proxy._streams.remove(this);
    proxy._pending.removeWhere(queue.contains);
    for (final piece in queue) {
      piece.cancel();
    }
    proxy._notify();
  }

  void _send(Uint8List data) {
    if (cancelled || data.isEmpty) return;
    try {
      out.add(data);
      started = true;
      proxy._delivered += data.length;
    } on IOException {
      cancel();
    } on StateError {
      cancel();
    }
  }

  Future<bool> send(int cursor, int end) async {
    var index = 0;
    while (!cancelled && (cursor <= end || queue.isNotEmpty)) {
      while (!cancelled && cursor <= end && queue.length < proxy._width) {
        final cached = proxy._cached(cursor, end);
        if (cached != null) {
          if (queue.isNotEmpty) break;
          _send(cached);
          cursor += cached.length;
          await out.flush();
          continue;
        }
        if (proxy._direct) return false;
        final warming = proxy._prefixPiece?.contains(cursor) == true
            ? proxy._prefixPiece
            : proxy._seekPiece?.contains(cursor) == true
            ? proxy._seekPiece
            : null;
        if (proxy._opening || warming != null) {
          if (queue.isNotEmpty) break;
          warming?.promote();
          await proxy._nextData;
          continue;
        }
        final limit =
            cursor + min<int>(proxy._pieceSize(index++) - 1, end - cursor);
        final last = proxy._limit(cursor, limit);
        final piece = _Piece(proxy, cursor, last);
        if (queue.isEmpty) piece.promote(_send);
        queue.add(piece);
        proxy._schedule(piece);
        cursor = last + 1;
      }
      if (cancelled) return false;
      if (queue.isEmpty) break;
      final head = queue.first..promote(_send);
      final data = await head.result;
      if (data == null || cancelled) return false;
      queue.removeFirst();
      _send(data);
      await out.flush();
    }
    return !cancelled;
  }
}

class _Piece {
  _Piece(this.proxy, this.start, this.end);

  final BtrProxy proxy;
  final int start;
  final int end;
  final _done = Completer<Uint8List?>();
  final _attempted = <_Node>{};
  final _requests = <_Request>{};
  void Function(Uint8List)? sink;
  int _sent = 0;
  bool _head = false;
  bool _hedged = false;
  Timer? _timer;

  Future<Uint8List?> get result => _done.future;
  bool contains(int cursor) => start <= cursor && cursor <= end;
  int get priority => _head
      ? 0
      : this == proxy._seekPiece
      ? 1
      : this == proxy._prefixPiece
      ? 3
      : 2;

  void promote([void Function(Uint8List)? send]) {
    if (_head || _done.isCompleted) return;
    _head = true;
    if (send != null) sink = send;
    if (_requests.isNotEmpty) _watch();
  }

  void _watch() {
    if (!_head || proxy.audio || _hedged || proxy._nodes.length < 2) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 220), _checkHead);
  }

  void _checkHead() {
    if (_done.isCompleted || _requests.isEmpty || proxy._closed) return;
    final first = _requests.first;
    final ms = first.watch.elapsedMilliseconds;
    final estimate = first.node.millis * (end - start + 1) / (256 * _kib);
    final slow = ms - first.progress >= 210 || ms >= max(450, 2 * estimate);
    if (slow &&
        proxy._rescue == null &&
        (proxy._buffer < 3 || end - start < 128 * _kib)) {
      if (_tryStart(rescue: true)) return;
    }
    _watch();
  }

  void startDownload() {
    if (!_tryStart()) {
      _finish(null);
    } else {
      _watch();
    }
  }

  bool _tryStart({bool rescue = false}) {
    if (_attempted.length >= 3 || proxy._closed) return false;
    final available = proxy._nodes.where(
      (n) => !n.excluded && !_attempted.contains(n),
    );
    if (available.isEmpty) return false;
    final explore = proxy._width > 1 && available.any((node) => node.busy > 0)
        ? available
              .where((node) => !node.verified && node.busy == 0)
              .firstOrNull
        : null;
    final node = proxy._width == 1 && !rescue
        ? available.firstWhere(
            (n) => n.url == proxy.activeUrl,
            orElse: () => available.first,
          )
        : explore ?? available.reduce((a, b) => a.score <= b.score ? a : b);
    if (rescue) {
      proxy._rescue = this;
      _hedged = true;
    }
    _attempted.add(node);
    final req = _Request(this, node, _sent);
    _requests.add(req);
    unawaited(_run(req));
    return true;
  }

  void _forward(_Request req, Uint8List bytes) {
    final send = sink;
    if (send == null || _requests.length != 1 || !_requests.contains(req)) {
      return;
    }
    final count = req.offset + bytes.length;
    if (count <= _sent) return;
    final chunk = Uint8List.sublistView(bytes, _sent - req.offset);
    _sent = count;
    send(chunk);
  }

  Future<void> _run(_Request req) async {
    Uint8List? data;
    try {
      data = await req.download().timeout(const Duration(seconds: 4));
    } on Exception {
      data = null;
    } on StateError {
      data = null;
    }
    if (!_requests.remove(req)) return;
    req.release(reuse: data != null);
    final node = req.node;
    final ms = max(1, req.watch.elapsedMilliseconds);
    proxy.onSample?.call(node.url, req.received, ms, req.ttfb, data != null);
    if (_done.isCompleted) return;
    if (data != null) {
      if (data.length >= 16 * _kib) {
        final latency = min(req.ttfb ?? 0, ms - 1);
        final cost = latency + (ms - latency) * (256 * _kib) / data.length;
        node.millis = node.millis == 0 ? cost : node.millis * .75 + cost * .25;
      }
      proxy._latest = node.url;
      if (this != proxy._prefixPiece && this != proxy._seekPiece) {
        proxy._tune(data.length, ms);
      }
      _finish(Uint8List.sublistView(data, _sent - req.offset));
    } else {
      node.excluded = true;
      if (proxy._rescue == this) proxy._rescue = null;
      if (_requests.isEmpty) startDownload();
    }
  }

  void cancel() => _finish(null);

  void _finish(Uint8List? data) {
    if (_done.isCompleted) return;
    _timer?.cancel();
    final outstanding = _requests.toList();
    _requests.clear();
    for (final req in outstanding) {
      req.release(reuse: false);
    }
    _done.complete(data);
    if (proxy._rescue == this) proxy._rescue = null;
    proxy._pending.remove(this);
    proxy._active.remove(this);
    proxy._pump();
  }
}

class _Request {
  _Request(this.piece, this.node, this.offset)
    : client = node.idle.isEmpty
          ? piece.proxy._race.createClient()
          : node.idle.removeLast() {
    node.busy++;
  }
  final _Piece piece;
  final _Node node;
  final int offset;
  final HttpClient client;
  final watch = Stopwatch()..start();
  int? ttfb;
  int received = 0;
  int progress = 0;
  bool _closed = false;

  void release({required bool reuse}) {
    _closed = true;
    node.busy--;
    if (reuse) {
      node.idle.add(client);
    } else {
      client.close(force: true);
    }
  }

  Future<Uint8List> download() async {
    if (!node.verified) {
      final prefix = piece.proxy._prefix;
      final count = min(4096, piece.proxy._length);
      final header = await _read(0, count - 1, check: true);
      if (!listEquals(header, Uint8List.sublistView(prefix, 0, count))) {
        throw const HttpException('Different media');
      }
      if (_closed) throw const HttpException('Cancelled');
      node.verified = true;
      watch.reset();
      received = progress = 0;
      ttfb = null;
    }
    return _read(piece.start + offset, piece.end);
  }

  Future<Uint8List> _read(int start, int end, {bool check = false}) async {
    final proxy = piece.proxy;
    final response = await proxy._race.openRange(client, node.url, start, end);
    final length = end - start + 1;
    if (_closed ||
        response.statusCode != 206 ||
        response.headers.value('content-range')?.toLowerCase() !=
            'bytes $start-$end/${proxy._size}' ||
        (response.contentLength >= 0 && response.contentLength != length) ||
        !CdnRace.isMedia(response)) {
      throw const HttpException('Invalid media range');
    }
    final bytes = Uint8List(length);
    await for (final chunk in response) {
      if (_closed) throw const HttpException('Cancelled');
      if (chunk.isEmpty) continue;
      proxy._received += chunk.length;
      progress = watch.elapsedMilliseconds;
      ttfb ??= progress;
      if (received + chunk.length > length) {
        throw const HttpException('Oversized range');
      }
      bytes.setRange(received, received + chunk.length, chunk);
      received += chunk.length;
      if (!check && received < length && response.contentLength == length) {
        piece._forward(this, Uint8List.sublistView(bytes, 0, received));
      }
    }
    if (received != length) throw const HttpException('Incomplete range');
    return bytes;
  }
}
