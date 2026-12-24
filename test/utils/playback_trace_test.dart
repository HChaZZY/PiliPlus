import 'dart:typed_data';

import 'package:PiliPlus/pages/setting/widgets/playback_stats_dialog.dart';
import 'package:PiliPlus/services/playback_trace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late Box<dynamic> cache;
  late PlaybackTrace trace;
  var ms = 0;
  PlaybackRecord latest() => PlaybackTrace.recent.value.first;

  setUpAll(() async {
    cache = await Hive.openBox('localCache', bytes: Uint8List(0));
  });
  setUp(() async {
    PlaybackTrace.clear();
    await pumpEventQueue();
    ms = 0;
    trace = PlaybackTrace(elapsedMs: () => ms);
  });
  tearDownAll(() async {
    await pumpEventQueue();
    await cache.close();
  });

  test(
    'unused clicks and cancelled preparations do not create history',
    () async {
      trace
        ..mark('warm')
        ..finish();
      await pumpEventQueue();
      expect(PlaybackTrace.recent.value, isEmpty);
      expect(cache.isEmpty, isTrue);
    },
  );

  test('first observations win and a real render replaces an estimate', () {
    ms = 28;
    trace.mark('playurl');
    ms = 40;
    trace
      ..mark('playurl')
      ..route('CDN 竞速', preloaded: true, resumed: true)
      ..playing(false)
      ..playing(true);
    expect(latest().stage('playurl'), 28);
    expect(latest().preloaded, isTrue);
    expect(latest().resumed, isTrue);
    expect(latest().firstMs, isNull);
    ms = 120;
    trace.frame(null, false);
    expect(latest().firstMs, 120);
    expect(latest().rendered, isFalse);
    ms = 142;
    trace.frame(null, true);
    ms = 300;
    trace
      ..frame(null, true)
      ..finish()
      ..mark('ready')
      ..finish();
    expect(latest().firstMs, 142);
    expect(latest().rendered, isTrue);
    expect(latest().stage('ready'), isNull);
    expect(latest().live, isFalse);
    expect(PlaybackTrace.recent.value, hasLength(1));
  });

  test('a frame must belong to a playing video, not user wait or audio', () {
    trace
      ..route('直连')
      ..frame(null, true);
    expect(latest().firstMs, isNull);
    ms = 5000;
    trace
      ..playing(true)
      ..playing(false)
      ..frame(null, false)
      ..playing(true)
      ..frame(null, true)
      ..finish();
    PlaybackTrace(elapsedMs: () => ms)
      ..route('仅音频')
      ..playing(true)
      ..frame(null, false)
      ..frame(null, true)
      ..finish();
    expect(
      PlaybackTrace.recent.value.map((r) => r.firstMs),
      everyElement(isNull),
    );
  });

  test('manual play excludes dwell time on the cover', () {
    ms = 2400;
    trace.mark('playurl');
    ms = 95000;
    trace
      ..manualStart()
      ..route('普通 CDN');
    ms = 95015;
    trace
      ..mark('open')
      ..playing(true);
    ms = 95230;
    trace
      ..frame(null, true)
      ..finish();
    expect(latest().manual, isTrue);
    expect(latest().stage('playurl'), isNull);
    expect(latest().stage('open'), 15);
    expect(latest().firstMs, 230);
  });

  test('a frame ready before manual playback is not timed as a new render', () {
    trace
      ..route('PCDN')
      ..frame(null, true);
    ms = 10000;
    trace
      ..manualStart()
      ..playing(true);
    ms = 12000;
    trace.finish();
    expect(latest().preparedFrame, isTrue);
    expect(latest().firstMs, isNull);
    expect(latest().stallRatio, 0);
  });

  test(
    'startup, pauses and superseded seeks do not count as playback stalls',
    () {
      trace
        ..route('普通 CDN')
        ..playing(true)
        ..buffering(true);
      ms = 80;
      trace.frame(null, true);
      ms = 500;
      trace.buffering(false);
      ms = 1500;
      trace.buffering(true);
      ms = 2000;
      trace.playing(false);
      ms = 7000;
      trace.playing(true);
      ms = 7500;
      trace.buffering(false);
      ms = 8500;
      const old = Duration(seconds: 20);
      const current = Duration(seconds: 40);
      trace.seek(old);
      ms = 8800;
      trace.seek(current);
      ms = 8950;
      trace.frame(old, true);
      expect(latest().seekMs, isNull);
      ms = 9000;
      trace.frame(current, false);
      expect(latest().seekMs, 200);
      expect(latest().seekRendered, isFalse);
      ms = 9200;
      trace.frame(current, true);
      expect(latest().seekMs, 400);
      expect(latest().seekRendered, isTrue);
      ms = 10000;
      trace.finish();
      expect(latest().stallRatio, .25);
    },
  );

  test(
    'effective Mbps uses five seconds of delivered bytes, excluding baseline',
    () {
      trace
        ..route('PCDN')
        ..playing(true);
      for (final offset in [0, 1000, 2000, 3000, 4000, 5500, 8000]) {
        ms = 100 + offset;
        final bytes = 500000 + offset * 125;
        trace.traffic(
          received: bytes + 7000,
          delivered: bytes,
          concurrency: offset == 2000 ? 4 : 1,
        );
      }
      expect(latest().mbps, 1);
      expect(latest().peak, 4);
      expect(latest().extraBytes, 7000);
      trace
        ..traffic(received: 1600000, delivered: 1700000, concurrency: 0)
        ..finish();
      expect(latest().mbps, 1);
      expect(latest().extraBytes, 0);
    },
  );

  for (final stop in ['pause', 'seek', 'short', 'gap']) {
    test('an incomplete or interrupted 5s window is not a speed: $stop', () {
      trace
        ..route('PCDN')
        ..playing(true)
        ..traffic(received: 0, delivered: 0, concurrency: 1);
      expect(latest().extraBytes, isNull);
      ms = 2000;
      if (stop == 'pause') {
        trace.playing(false);
        ms = 4000;
        trace.playing(true);
      } else if (stop == 'seek') {
        trace.seek(const Duration(seconds: 50));
      }
      ms = switch (stop) {
        'short' => 4999,
        'gap' => 9000,
        _ => 5000,
      };
      trace
        ..traffic(received: 900000, delivered: 850000, concurrency: 0)
        ..finish();
      expect(latest().mbps, isNull);
    });
  }

  test('nearest-rank percentiles use only measured values', () {
    expect(PlaybackTrace.percentiles([null, null]), isNull);
    expect(PlaybackTrace.percentiles([null, 10]), (p50: 10, p95: 10, count: 1));
    expect(
      PlaybackTrace.percentiles([null, for (int i = 20; i > 0; i--) i]),
      (p50: 10, p95: 19, count: 20),
    );
  });

  test(
    'only bounded local metric snapshots survive; clear covers active traces',
    () async {
      const url = 'https://media.invalid/user?token=credential';
      for (var i = 0; i < 45; i++) {
        PlaybackTrace()
          ..mark(url)
          ..route(url)
          ..finish();
      }
      trace.route('直连');
      await pumpEventQueue();
      expect(PlaybackTrace.recent.value, hasLength(40));
      expect(cache.values.single, hasLength(40));
      expect(cache.values.single.toString(), isNot(contains('credential')));
      PlaybackTrace.clear();
      trace
        ..playing(true)
        ..frame(null, true)
        ..finish();
      await pumpEventQueue();
      expect(PlaybackTrace.recent.value, isEmpty);
      expect(cache.isEmpty, isTrue);
    },
  );

  testWidgets('the open dialog reflects new frames and clears local history', (
    tester,
  ) async {
    trace
      ..route('普通 CDN')
      ..playing(true);
    await tester.pumpWidget(const MaterialApp(home: PlaybackStatsDialog()));
    ms = 130;
    trace.frame(null, true);
    await tester.pump();
    expect(find.textContaining('实测首帧 · 1 次'), findsOneWidget);
    expect(find.textContaining('P95  130 ms'), findsOneWidget);
    await tester.tap(find.text('清空'));
    await tester.pump();
    expect(find.text('暂无播放记录'), findsOneWidget);
  });
}
