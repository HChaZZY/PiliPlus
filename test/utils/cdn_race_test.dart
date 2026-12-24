import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_race.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('classify and deduplicate signed sources', () {
    const signed = 'https://upos.example/v?os=mcdn&sign=%2F%2B';
    final sources = CdnCandidates([
      'bad',
      signed,
      signed,
      'https://1.2.3.4/v1/resource',
      'https://example.net:8080/v',
      'https://cdn.example/v',
      'https://x.MCDN.bilivideo.cn/v',
    ]);
    expect(sources.peer, [
      signed,
      'https://1.2.3.4/v1/resource',
      'https://x.MCDN.bilivideo.cn/v',
    ]);
    expect(sources.normal, [
      'https://cdn.example/v',
      'https://example.net:8080/v',
    ]);
  });
  late HttpServer server;
  late String root;
  final hits = <String>[];
  final bytes = Uint8List(32768);
  setUp(() async {
    hits.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      hits.add(path);
      final res = req.response;
      res.headers.contentType = ContentType.binary;
      if (path == '/hang') return;
      if (path == '/redirect') {
        await res.redirect(Uri.parse('$root/ok'));
        return;
      }
      if (path == '/html') {
        res.headers.contentType = ContentType.html;
        res.write('bad');
      } else if (path == '/full') {
        res.add(bytes);
      } else {
        final audio = path == '/audio';
        final last = audio ? 8191 : 32767;
        if (req.headers.value('range') != 'bytes=0-$last' ||
            req.headers.value('user-agent') != 'test' ||
            req.headers.value('accept-encoding') != 'identity' ||
            req.headers.value('referer') != root) {
          throw StateError('headers');
        }
        res.statusCode = 206;
        res.headers.set('content-range', switch (path) {
          '/wrong' => 'bytes 1-32768/99999',
          '/unknown' => 'bytes 0-$last/*',
          '/short' => 'bytes 0-3/4',
          _ => 'bytes 0-$last/99999',
        });
        if (path == '/slow') {
          res
            ..contentLength = 32768
            ..bufferOutput = false
            ..add([0]);
          await res.flush();
          return;
        }
        if (path == '/delayed') {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        res.add(switch (path) {
          '/short' || '/cut' => Uint8List(4),
          '/audio' => Uint8List(8192),
          '/error' => Uint8List(32768)..[0] = 123,
          '/oversized' => Uint8List(32769),
          _ => bytes,
        });
      }
      await res.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
  });
  CdnRace race() => CdnRace(userAgent: 'test', referer: root);
  test('first complete body wins and retains signature', () async {
    var first = 0;
    final samples = <String>[];
    final selection = CdnRace(
      userAgent: 'test',
      referer: root,
      onFirstByte: () => first++,
      onSample: (url, size, ms, ttfb, ok) {
        samples.add(url);
        expect(ok, isTrue);
        expect(ttfb, isNotNull);
        expect(size, 32768);
      },
    );
    final winner = await selection.run([
      '$root/slow',
      '$root/ok?s=%2B',
      '$root/unused',
    ]);
    expect(winner, '$root/ok?s=%2B');
    expect(hits, ['/slow', '/ok']);
    expect(first, 1);
    expect(samples, [winner]);
    expect(selection.sample!.bytes.length, 32768);
    expect(selection.receivedBytes, inInclusiveRange(32768, 32769));
  });
  for (final path in ['full', 'short', 'redirect']) {
    test(path, () async {
      expect(await race().run(['$root/$path']), '$root/$path');
    });
  }
  test('reject invalid responses', () async {
    expect(
      await race().run([
        '$root/wrong',
        '$root/html',
        '$root/cut',
        '$root/oversized',
        '$root/error',
      ]),
      isNull,
    );
  });
  test('audio uses an 8 KiB sample', () async {
    final selection = CdnRace(userAgent: 'test', referer: root, audio: true);
    expect(await selection.run(['$root/audio']), '$root/audio');
    expect(selection.sample!.bytes.length, 8192);
  });
  test('direct-only responses do not create a reusable sample', () async {
    for (final path in ['unknown', 'full']) {
      final selection = CdnRace(
        userAgent: 'test',
        referer: root,
        keepWinner: true,
      );
      expect(await selection.run(['$root/$path']), '$root/$path');
      expect(selection.sample, isNull);
      expect(selection.takeClient(), isNull);
    }
  });
  test(
    'preferred origin has a head start but a stalled one can lose',
    () async {
      final fresh = await race().run([
        '$root/delayed',
        '$root/ok',
      ], race: false);
      expect(fresh, '$root/delayed');
      expect(hits, ['/delayed']);
      final stalled = await race().run(['$root/hang', '$root/ok'], race: false);
      expect(stalled, '$root/ok');
      expect(hits, ['/delayed', '/hang', '/ok']);
    },
  );
  test('cancel prevents further launches', () async {
    final reports = <bool>[];
    final active = CdnRace(
      userAgent: 'test',
      referer: root,
      onSample: (_, _, _, _, ok) => reports.add(ok),
    );
    final pending = active.run(['$root/hang', '$root/unused']);
    Timer(const Duration(milliseconds: 20), active.cancel);
    expect(await pending, isNull);
    expect(hits, isNot(contains('/unused')));
    expect(reports, isEmpty);
  });
  test('deadline and three-way limit bound stalled probes', () async {
    final reports = <bool>[];
    final active = CdnRace(
      userAgent: 'test',
      referer: root,
      onSample: (_, _, _, _, ok) => reports.add(ok),
    );
    final clock = Stopwatch()..start();
    expect(
      await active.run([
        '$root/hang?1',
        '$root/hang?2',
        '$root/hang?3',
        '$root/unused',
      ]),
      isNull,
    );
    expect(clock.elapsedMilliseconds, inInclusiveRange(1350, 3300));
    expect(hits, ['/hang', '/hang', '/hang']);
    expect(reports, [false, false, false]);
  });
}
