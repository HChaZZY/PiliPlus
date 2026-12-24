import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/services/btr_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

const _piece = 256 * 1024;
const _size = 8 * _piece + 379;
const _prefix = 32 * 1024;
const _indexAt = 40000;
const _indexEnd = _indexAt + 68;

void _buildIndex(Uint8List video) {
  final data = ByteData.sublistView(video, _indexAt, _indexEnd)
    ..setUint32(0, _indexEnd - _indexAt)
    ..setUint32(4, 0x73696478)
    ..setUint32(8, 0)
    ..setUint32(12, 1)
    ..setUint32(16, 1000)
    ..setUint32(20, 0)
    ..setUint32(24, _piece - _indexEnd)
    ..setUint16(28, 0)
    ..setUint16(30, 3);
  for (var i = 0; i < 3; i++) {
    data
      ..setUint32(32 + i * 12, _piece)
      ..setUint32(36 + i * 12, 10000)
      ..setUint32(40 + i * 12, 0);
  }
}

void main() {
  final video = Uint8List(_size);
  for (var i = 0; i < video.length; i++) {
    video[i] = (i * 13 + i ~/ _piece * 31) & 255;
  }
  _buildIndex(video);
  final origins = <HttpServer>[];
  final pending = <int>[0, 0];
  final requests = <({int source, int start, int end})>[];
  final calls = <({int source, int port, int start, int end})>[];
  final reports = <({String url, int bytes, int? ttfb, bool ok})>[];
  Future<bool> Function(HttpRequest, int, int, int)? intercept;
  var overlap = false;
  var breakSecondary = false;
  var differentVideo = false;
  var peak = 0;
  var delay = [75, 10];
  var firstBytes = 0;
  late BtrProxy proxy;
  late HttpClient player;
  late Uri url;

  Future<void> serve(HttpRequest req, int source) async {
    final res = req.response;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
    final start = match == null ? 0 : int.parse(match[1]!);
    final end = math.min(
      _size - 1,
      match == null ? _size - 1 : int.tryParse(match[2]!) ?? _size - 1,
    );
    final length = end - start + 1;
    final piece = req.method == 'GET' && start > 0;
    final invalid = piece && source == 1 && breakSecondary;
    calls.add((
      source: source,
      port: req.connectionInfo!.remotePort,
      start: start,
      end: end,
    ));
    res.headers
      ..contentType = ContentType('video', 'mp4')
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.etagHeader, '"video-1"');
    if (range != null) {
      res.statusCode = 206;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        invalid ? 'bytes 1-$_piece/$_size' : 'bytes $start-$end/$_size',
      );
    }
    res.contentLength = length;
    if (piece) {
      requests.add((source: source, start: start, end: end));
      pending[source]++;
      peak = math.max(peak, pending.first + pending.last);
      if (pending[1 - source] > 0) overlap = true;
    }
    try {
      if (await intercept?.call(req, source, start, end) == true) return;
      if (piece && delay[source] > 0) {
        await Future<void>.delayed(
          Duration(milliseconds: delay[source]),
        );
      }
      if (req.method != 'HEAD') {
        res.add(
          invalid || (differentVideo && source == 1)
              ? Uint8List(length)
              : video.sublist(start, end + 1),
        );
      }
      await res.close();
    } on IOException {
      // The proxy may abort a rejected range before consuming its body.
    } finally {
      if (piece) pending[source]--;
    }
  }

  setUp(() async {
    requests.clear();
    reports.clear();
    calls.clear();
    firstBytes = 0;
    peak = 0;
    delay = [75, 10];
    intercept = null;
    overlap = false;
    breakSecondary = false;
    differentVideo = false;
    for (final source in [0, 1]) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origins.add(server);
      server.listen((req) => serve(req, source));
    }
    player = HttpClient()..findProxy = (_) => 'DIRECT';
    proxy = BtrProxy(
      [for (final server in origins) 'http://127.0.0.1:${server.port}/v.m4s'],
      userAgent: 'BTR-Test',
      referer: 'https://www.bilibili.com/',
    );
    url = Uri.parse(await proxy.start());
  });

  String sourceUrl(HttpServer server) =>
      'http://127.0.0.1:${server.port}/v.m4s?sign=%2F%2B&token=1%3D';

  Future<void> connect({
    bool eager = false,
    bool audio = false,
    bool race = false,
    int sources = 1,
    int bandwidth = 0,
    double Function()? speed,
    double Function()? buffer,
    Duration? startAt,
    Map? segmentBase,
    String? upstreamProxy,
  }) async {
    await proxy.close();
    calls.clear();
    delay = [0, 0];
    proxy = BtrProxy(
      [for (final origin in origins.take(sources)) sourceUrl(origin)],
      userAgent: 'BTR-Test',
      referer: 'https://www.bilibili.com/',
      audio: audio,
      peer: false,
      race: race,
      bandwidth: bandwidth,
      speed: speed,
      bufferSeconds: buffer,
      startAt: startAt,
      segmentBase: segmentBase,
      proxy: upstreamProxy,
      onFirstByte: () => firstBytes++,
      onSample: (url, bytes, ms, ttfb, ok) {
        reports.add((url: url, bytes: bytes, ttfb: ttfb, ok: ok));
      },
    );
    url = Uri.parse(await proxy.start(eager: eager));
  }

  tearDown(() async {
    player.close(force: true);
    await proxy.close();
    for (final server in origins) {
      await server.close(force: true);
    }
    origins.clear();
  });

  Future<HttpClientResponse> request({
    String method = 'GET',
    String? range,
    bool follow = true,
  }) async {
    final req = await player.openUrl(method, url)
      ..followRedirects = follow;
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    return req.close();
  }

  Future<void> verify(HttpClientResponse res, int start, int end) async {
    expect(res.contentLength, end - start + 1);
    var offset = start;
    await for (final chunk in res) {
      for (final byte in chunk) {
        if (offset > end || byte != video[offset]) {
          fail('Unexpected byte at offset $offset');
        }
        offset++;
      }
    }
    expect(offset, end + 1);
  }

  Future<void> read(int start, int end) async {
    final res = await request(range: 'bytes=$start-$end');
    expect(res.statusCode, 206);
    await verify(res, start, end);
  }

  test('parallel sources produce an ordered complete stream', () async {
    final res = await request();
    expect(res.statusCode, 200);
    await verify(res, 0, _size - 1);
    expect(overlap, isTrue);
  });

  test('unaligned seek and open-ended tail preserve byte positions', () async {
    const first = _piece + 13;
    const last = 4 * _piece + 87;
    final res = await request(range: 'bytes=$first-$last');
    expect(res.statusCode, 206);
    expect(res.headers.value('content-range'), 'bytes $first-$last/$_size');
    await verify(res, first, last);
    final tail = await request(range: 'bytes=${_size - 17}-');
    expect(tail.statusCode, 206);
    await verify(tail, _size - 17, _size - 1);
  });

  test('HEAD advertises length and byte ranges without a body', () async {
    final res = await request(method: 'HEAD');
    expect(res.statusCode, 200);
    expect(res.headers.value('accept-ranges'), 'bytes');
    expect(res.contentLength, _size);
    expect(await res.isEmpty, isTrue);
  });

  test('out-of-bounds range returns 416', () async {
    final res = await request(range: 'bytes=$_size-');
    expect(res.statusCode, 416);
    expect(res.headers.value('content-range'), 'bytes */$_size');
    await res.drain<void>();
  });

  test('invalid, overflowing and multi-range requests are rejected', () async {
    for (final range in [
      'bytes=8-4',
      'bytes=1-3,6-10',
      'bytes=-0',
      'bytes=2-9223372036854775808',
    ]) {
      final res = await request(range: range);
      expect(res.statusCode, 416);
      await res.drain<void>();
    }
    expect(calls, hasLength(1));
  });

  test('the initial sample is reused without a second request', () async {
    await origins.first.close(force: true);
    await origins.last.close(force: true);
    final res = await request(range: 'bytes=0-32767');
    await verify(res, 0, 32767);
  });

  test('secondary serving a different prefix cannot contribute', () async {
    differentVideo = true;
    await verify(await request(), 0, _size - 1);
    expect(requests.every((r) => r.source == 0), isTrue);
  });

  test('a single origin can supply multiple ranges', () async {
    await proxy.close();
    proxy = BtrProxy(
      ['http://127.0.0.1:${origins.first.port}/v.m4s'],
      userAgent: 'BTR-Test',
      referer: 'https://www.bilibili.com/',
    );
    url = Uri.parse(await proxy.start());
    await verify(await request(), 0, _size - 1);
    expect(requests.length, greaterThan(1));
    await verify(await request(range: 'bytes=-7'), _size - 7, _size - 1);
  });

  test('unknown paths do not expose the video', () async {
    final req = await player.getUrl(url.replace(path: '/video.m4s'));
    final res = await req.close();
    expect(res.statusCode, 404);
    await res.drain<void>();
  });

  test('upstream ignoring Range falls back to direct playback', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origins.add(origin);
    origin.listen((req) async {
      req.response.headers.contentType = ContentType.binary;
      req.response.contentLength = 65536;
      req.response.add(video.sublist(0, 65536));
      await req.response.close();
    });
    await proxy.close();
    final source = 'http://127.0.0.1:${origin.port}/v.m4s?sign=%2B';
    proxy = BtrProxy(
      [source],
      userAgent: 'BTR-Test',
      referer: 'https://www.bilibili.com/',
    );
    expect(await proxy.start(), source);
  });

  test('wrong secondary Content-Range is retried on the primary', () async {
    breakSecondary = true;
    final res = await request();
    await verify(res, 0, _size - 1);
    final rejected = requests.indexWhere((r) => r.source == 1);
    expect(rejected, greaterThanOrEqualTo(0));
    final bad = requests[rejected];
    expect(
      requests
          .skip(rejected + 1)
          .any(
            (r) => r.source == 0 && r.start == bad.start && r.end == bad.end,
          ),
      isTrue,
    );
  });

  test('winner socket survives the probe and each progressive range', () async {
    await connect(race: true);
    await read(0, 2 * _piece - 1);
    expect(calls.map((r) => r.port).toSet(), hasLength(1));
    expect(calls.map((r) => r.end - r.start + 1), [
      _prefix,
      _prefix,
      2 * _prefix,
      4 * _prefix,
      _piece,
    ]);
    expect(proxy.receivedBytes, 2 * _piece);
    expect(proxy.deliveredBytes, 2 * _piece);
    expect(proxy.activeUrl, sourceUrl(origins.first));
    expect(proxy.concurrency, 1);
    expect(firstBytes, 1);
    expect(reports, hasLength(calls.length));
    expect(reports.every((r) => r.ok && r.ttfb != null), isTrue);
  });

  test(
    'all upstream requests use the configured proxy and raw signature',
    () async {
      final uris = <String>[];
      intercept = (req, _, _, _) async {
        uris.add(req.uri.toString());
        return false;
      };
      await connect(upstreamProxy: '127.0.0.1:${origins.last.port}');
      await read(0, _piece - 1);
      expect(calls.every((r) => r.source == 1), isTrue);
      expect(uris.toSet(), {sourceUrl(origins.first)});
      expect(proxy.winner, sourceUrl(origins.first));
    },
  );

  test('audio keeps a single lane and uses an 8 KiB probe', () async {
    await connect(audio: true, sources: 2, bandwidth: 200000000);
    delay = [10, 10];
    final res = await request(range: 'bytes=0-${_piece - 1}');
    expect(res.headers.contentType?.mimeType, 'audio/mp4');
    await verify(res, 0, _piece - 1);
    expect(calls.first.end, 8191);
    expect(peak, 1);
    expect(proxy.concurrency, 1);
    expect(calls.every((r) => r.source == 0), isTrue);
  });

  test(
    'single-origin eager startup streams before the probe finishes',
    () async {
      final gate = Completer<void>();
      intercept = (req, _, start, end) async {
        if (start > 0) return false;
        req.response
          ..bufferOutput = false
          ..add(video.sublist(0, 4096));
        await req.response.flush();
        await gate.future;
        req.response.add(video.sublist(4096, end + 1));
        await req.response.close();
        return true;
      };
      await connect(eager: true);
      try {
        await read(0, 4095).timeout(const Duration(seconds: 1));
        expect(proxy.winner, isNull);
        expect(firstBytes, 1);
        expect(proxy.deliveredBytes, 4096);
      } finally {
        gate.complete();
      }
      await proxy.start();
      await read(4096, _prefix * 2 - 1);
      expect(proxy.receivedBytes, _prefix * 2);
      expect(firstBytes, 1);
      expect(calls.map((r) => r.port).toSet(), hasLength(1));
    },
  );

  test('eager startup failure redirects to the unchanged signed URL', () async {
    final gate = Completer<void>();
    intercept = (req, _, _, _) async {
      await gate.future;
      req.response
        ..statusCode = 403
        ..contentLength = 0;
      await req.response.close();
      return true;
    };
    await connect(eager: true);
    final response = request(follow: false);
    gate.complete();
    final res = await response;
    expect(res.statusCode, 307);
    expect(res.headers.value('location'), sourceUrl(origins.first));
    await res.drain<void>();
    expect(reports.single.ok, isFalse);
    expect(firstBytes, 0);
    expect(await proxy.start(), sourceUrl(origins.first));
  });

  test(
    'range failure before first delivery redirects instead of truncating',
    () async {
      await connect();
      intercept = (req, _, _, _) async {
        req.response.headers.set('content-range', 'bytes 0-1023/$_size');
        return false;
      };
      final res = await request(range: 'bytes=32768-65535', follow: false);
      expect(res.statusCode, 307);
      expect(res.headers.value('location'), sourceUrl(origins.first));
      expect(res.headers.value('content-range'), isNull);
      await res.drain<void>();
      expect(reports.last.ok, isFalse);
    },
  );

  test(
    'prefetch is bounded, reused, and ranges bridge its end exactly',
    () async {
      await connect(eager: true);
      const cap = 2 * 1024 * 1024;
      await proxy.prefetch(_size);
      expect(proxy.receivedBytes, cap);
      expect(proxy.deliveredBytes, 0);
      final before = calls.length;
      await proxy.prefetch(_piece);
      await read(7, 2 * _piece + 9);
      expect(calls, hasLength(before));
      await read(cap - 21, cap + 50);
      expect(calls, hasLength(before + 1));
      expect(calls.last.start, cap);
      expect(calls.last.end, cap + 50);
    },
  );

  test(
    'an in-flight prefetch can feed playback without duplicating ranges',
    () async {
      final gate = Completer<void>();
      final working = Completer<void>();
      intercept = (req, _, start, end) async {
        if (start != _prefix) return false;
        req.response
          ..bufferOutput = false
          ..add(video.sublist(start, start + 4096));
        await req.response.flush();
        working.complete();
        await gate.future;
        req.response.add(video.sublist(start + 4096, end + 1));
        await req.response.close();
        return true;
      };
      await connect(eager: true);
      final warming = proxy.prefetch(_piece);
      final more = proxy.prefetch(2 * _piece);
      try {
        await working.future.timeout(const Duration(seconds: 1));
        await read(0, _prefix + 4095).timeout(const Duration(seconds: 1));
      } finally {
        gate.complete();
      }
      await Future.wait([warming, more]);
      await read(13, 2 * _piece - 1);
      expect(calls.where((r) => r.start == _prefix), hasLength(1));
      expect(proxy.receivedBytes, 2 * _piece);
    },
  );

  test('cancel aborts prefetch without reporting a network failure', () async {
    final working = Completer<void>();
    intercept = (req, _, start, _) async {
      if (start == 0) return false;
      working.complete();
      return true;
    };
    await connect(eager: true);
    final warming = proxy.prefetch(_piece);
    await working.future;
    await proxy.close();
    await warming.timeout(const Duration(seconds: 1));
    expect(reports.single.ok, isTrue);
    expect(proxy.concurrency, 0);
    expect(proxy.receivedBytes, _prefix);
    expect(calls, hasLength(2));
  });

  test('close during eager probe resolves concurrent prefetch', () async {
    final entered = Completer<void>();
    intercept = (_, _, _, _) async {
      entered.complete();
      return true;
    };
    await connect(eager: true);
    final loading = proxy.prefetch(_piece);
    await entered.future;
    await proxy.close();
    await loading.timeout(const Duration(seconds: 1));
    expect(await proxy.start(), sourceUrl(origins.first));
    expect(reports, isEmpty);
    expect(firstBytes, 0);
    expect(proxy.receivedBytes, 0);
  });

  test('a slow queue head is hedged from the first unsent byte', () async {
    await connect(sources: 2);
    intercept = (req, source, start, _) async {
      if (source != 0 || start != _prefix) return false;
      req.response
        ..bufferOutput = false
        ..add(video.sublist(start, start + 7777));
      await req.response.flush();
      return true;
    };
    await read(_prefix, 2 * _prefix - 1).timeout(const Duration(seconds: 2));
    expect(calls, hasLength(4));
    expect(calls[2].end, 4095);
    expect(calls.last.source, 1);
    expect(calls.last.start, _prefix + 7777);
    expect(proxy.deliveredBytes, _prefix);
    expect(proxy.receivedBytes, 2 * _prefix + 4096);
    expect(proxy.activeUrl, sourceUrl(origins.last));
    expect(reports.every((r) => r.ok), isTrue);
  });

  test(
    'a mid-body disconnect resumes exactly without duplicating bytes',
    () async {
      await connect(sources: 2);
      intercept = (req, source, start, _) async {
        if (source != 0 || start != _prefix) return false;
        final socket = await req.response.detachSocket();
        socket.add(video.sublist(start, start + 12345));
        await socket.flush();
        await socket.close();
        return true;
      };
      await read(_prefix, 2 * _prefix - 1);
      expect(calls.last.start, _prefix + 12345);
      expect(calls.last.end, 2 * _prefix - 1);
      expect(reports.where((r) => !r.ok).single.bytes, 12345);
      expect(proxy.deliveredBytes, _prefix);
    },
  );

  test(
    'single-lane playback scales up under load and backs down with buffer',
    () async {
      var buffer = .5;
      var speed = 8.0;
      await connect(
        sources: 2,
        bandwidth: 50000000,
        speed: () => speed,
        buffer: () => buffer,
      );
      expect(proxy.concurrency, 1);
      delay = [40, 40];
      await verify(await request(), 0, _size - 1);
      expect(proxy.concurrency, 4);
      expect(peak, inInclusiveRange(2, 4));
      expect(overlap, isTrue);
      buffer = 20;
      speed = 1;
      delay = [0, 0];
      for (var i = 0; i < 18; i++) {
        await read(_piece, _piece + _prefix - 1);
      }
      expect(proxy.concurrency, 1);
      await verify(await request(), 0, _size - 1);
      expect(requests.any((r) => r.end - r.start + 1 > _piece), isTrue);
      expect(requests.every((r) => r.end - r.start < 4 * _piece), isTrue);
    },
  );

  test(
    'extended SIDX header, start position and seek reuse exact offsets',
    () async {
      final resumed = Completer<void>();
      intercept = (_, _, start, _) async {
        if (start == 2 * _piece && !resumed.isCompleted) resumed.complete();
        return false;
      };
      await connect(
        startAt: const Duration(seconds: 12),
        segmentBase: {
          'initialization': '0-${_indexAt - 1}',
          'index_range': '$_indexAt-${_indexEnd - 1}',
        },
      );
      await resumed.future.timeout(const Duration(seconds: 1));
      await read(2 * _piece + 3, 2 * _piece + 65535);
      await read(0, _indexEnd - 1);
      expect(calls.map((r) => r.start), [0, _prefix, 2 * _piece]);
      await read(2 * _piece - 10, 2 * _piece + 65542);
      expect(calls[calls.length - 2].end, 2 * _piece - 1);
      expect(calls.last.start, 2 * _piece + 65536);
      proxy
        ..seek(const Duration(seconds: 21))
        ..seek(const Duration(seconds: 25));
      await read(3 * _piece, 3 * _piece + 65535);
      expect(calls.where((r) => r.start == 3 * _piece), hasLength(1));
    },
  );
}
