import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/cdn_history.dart';
import 'package:PiliPlus/services/episode_preload.dart';
import 'package:PiliPlus/services/playback_streams.dart';
import 'package:PiliPlus/services/playback_trace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const a = 'https://a.example/upgcxcode/v.m4s?sign=%2b%2f';
  const b = 'https://b.example/upgcxcode/v.m4s?sign=123';
  const peer = 'https://p.mcdn.example/v1/resource?id=4';
  late CdnHistory history;

  setUp(() {
    history = CdnHistory();
  });

  SourcePlan? plan(
    List<String> urls, {
    Set<String> failed = const {},
    CDNService service = .baseUrl,
    bool audio = false,
  }) => SourcePlan.choose(
    urls,
    failed: failed,
    history: history,
    network: 'wifi',
    service: service,
    audio: audio,
  );

  test('mixed sources filter peers before learning and after failover', () {
    final first = plan([peer, a, a, b])!;
    expect(first.urls, [a, b]);
    expect(first.race, isTrue);
    expect(first.peer, isFalse);
    final remaining = plan([peer, a, b], failed: {a})!;
    expect(remaining.urls, [b]);
    expect(remaining.race, isFalse);
    final last = plan([peer, a, b], failed: {a, b})!;
    expect(last.peer, isTrue);
    expect(last.urls, [peer]);
    expect(plan([a, b], failed: {a, b}), isNull);
  });

  test(
    'a healthy known video origin skips the startup race only for that track',
    () {
      history.record(
        'wifi',
        b,
        ttfbMs: 9,
        elapsedMs: 22,
        bytes: 256 * 1024,
        success: true,
      );
      final selection = plan([a, b])!;
      expect(selection.urls, [b, a]);
      expect(selection.race, isFalse);
      expect(plan([a, b], audio: true)!.race, isTrue);
      history.record('wifi', b, stalled: true);
      expect(plan([a, b])!.urls, [a, b]);
    },
  );

  test('a custom mirror never synthesizes an Akamai signature', () {
    const ak = 'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/x?hdnts=%2F';
    expect(plan([a, ak], service: .akamai)!.urls, [ak, a]);
    expect(plan([a], service: .akamai)!.urls, [a]);
    expect(plan([ak, b], failed: {ak}, service: .akamai)!.urls, [b]);
  });

  test('preload is limited to the last 20 real seconds with spare buffer', () {
    bool eligible(int position, int buffered, {double speed = 1}) =>
        EpisodePreload.inWindow(
          position: Duration(seconds: position),
          durationMs: 60000,
          bufferedSeconds: buffered,
          speed: speed,
        );
    expect(eligible(20, 60), isFalse);
    expect(eligible(20, 60, speed: 2), isTrue);
    expect(eligible(46, 47), isFalse);
    expect(eligible(46, 54), isTrue);
    expect(eligible(57, 60), isTrue);
    expect(eligible(60, 60), isFalse);
  });

  group('DASH session', () {
    const size = 1024 * 1024;
    late HttpServer origin;
    late HttpClient player;
    late String base;
    late PlaybackSession session;
    final paths = <String>[];
    Completer<void>? audioGate;
    setUp(() async {
      PlaybackTrace.clear();
      paths.clear();
      origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      player = HttpClient()..findProxy = (_) => 'DIRECT';
      base = 'http://127.0.0.1:${origin.port}';
      session = PlaybackSession(PlaybackTrace());
      origin.listen((req) async {
        final path = req.uri.path;
        paths.add(path);
        final audio = path == '/a.m4s';
        if (audio) await audioGate?.future;
        try {
          final value = req.headers.value('range')!.substring(6).split('-');
          final start = int.parse(value.first);
          final end = int.parse(value.last);
          final length = end - start + 1;
          final response = req.response
            ..statusCode = 206
            ..contentLength = length;
          response.headers
            ..contentType = ContentType(audio ? 'audio' : 'video', 'mp4')
            ..set('content-range', 'bytes $start-$end/$size');
          response.add(
            Uint8List(length)..fillRange(0, length, audio ? 17 : 43),
          );
          await response.close();
        } on IOException {
          // A cancelled media generation can close a connection in flight.
        }
      });
    });
    tearDown(() async {
      if (audioGate?.isCompleted == false) audioGate!.complete();
      audioGate = null;
      player.close(force: true);
      session.close();
      await origin.close(force: true);
    });

    PlaybackStreams streams({bool audioOnly = false, bool peers = false}) {
      final query = peers ? '?os=pcdn' : '';
      return PlaybackStreams(
        (
          video: VideoItem(
            id: 80,
            quality: VideoQuality.high1080,
            baseUrl: '$base/v.m4s$query',
            bandWidth: 4000000,
          ),
          audio: AudioItem.fromJson({
            'id': 30280,
            'base_url': '$base/a.m4s$query',
            'bandwidth': 192000,
          }),
          service: CDNService.baseUrl,
          disableAudioCDN: true,
          audioOnly: audioOnly,
          proxy: null,
          network: 'wifi',
        ),
        history: history,
        speed: () => 1,
        bufferSeconds: () => 10,
      );
    }

    Future<void> read(String source, int offset, int expected) async {
      final req = await player.getUrl(Uri.parse(source));
      req.headers.set('range', 'bytes=$offset-${offset + 1023}');
      final response = await req.close().timeout(const Duration(seconds: 2));
      expect(response.statusCode, 206);
      final data = await response.expand((chunk) => chunk).toList();
      expect(data, hasLength(1024));
      expect(data, everyElement(expected));
    }

    test('a stalled audio origin cannot hold up video handoff', () async {
      audioGate = Completer<void>();
      final tracks = streams();
      await session.open(tracks);
      await read(tracks.videoSource!, 10, 43);
      expect(paths, containsAll(['/v.m4s', '/a.m4s']));
      expect(tracks.videoUrl, '$base/v.m4s');
      audioGate!.complete();
      await read(tracks.audioSource!, 20, 17);
      expect(PlaybackTrace.recent.value.first.stage('video'), isNotNull);
      expect(PlaybackTrace.recent.value.first.stage('audio'), isNotNull);
    });

    test(
      'next episode keeps both prepared tracks, no duplicate fetch',
      () async {
        final tracks = streams();
        await tracks.prefetch();
        final count = paths.length;
        final first = tracks.videoSource;
        expect(tracks.received, 576 * 1024);
        await session.open(tracks, preloaded: true);
        expect(tracks.videoSource, first);
        await read(first!, 480 * 1024, 43);
        await read(tracks.audioSource!, 32 * 1024, 17);
        expect(paths.length, count);
        expect(PlaybackTrace.recent.value.first.preloaded, isTrue);
      },
    );

    test('audio-only does not start a video probe even on PCDN', () async {
      final tracks = streams(audioOnly: true, peers: true);
      await session.open(tracks);
      await read(tracks.audioSource!, 0, 17);
      expect(tracks.videoSource, isNull);
      expect(paths, ['/a.m4s']);
      expect(tracks.concurrency, 1);
      expect(PlaybackTrace.recent.value.first.audioOnly, isTrue);
    });

    test(
      'recovery replaces local media and closes the old generation',
      () async {
        final old = streams();
        await session.open(old);
        await read(old.videoSource!, 0, 43);
        final next = streams(peers: true);
        await session.open(next, startAt: const Duration(seconds: 5));
        expect(next.concurrency, 2);
        expect(old.concurrency, 0);
        await read(next.videoSource!, 3000, 43);
        expect(PlaybackTrace.recent.value, hasLength(1));
        expect(PlaybackTrace.recent.value.first.mode, 'PCDN');
        session.close();
        expect(PlaybackTrace.recent.value.first.live, isFalse);
      },
    );
  });
}
