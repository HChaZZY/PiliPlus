import 'dart:async';

import 'package:PiliPlus/services/cdn_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const wifi = 'wifi:private-network';
  const cell = 'cell:other-network';
  const a = 'https://a.example/v?sign=%2B%2F';
  const b = 'https://b.example/v?sign=x+y';
  const urls = [a, b];
  late DateTime now;
  late CdnHistory history;

  setUp(() {
    now = DateTime.utc(2026);
    history = CdnHistory(now: () => now);
  });

  void sample(String url, {int delay = 25, int mbps = 20, bool audio = false}) {
    history.record(
      wifi,
      url,
      audio: audio,
      ttfbMs: delay,
      bytes: mbps * 12500,
      elapsedMs: 100,
      success: true,
    );
  }

  test(
    'coalesces concurrent network queries but refreshes on the next play',
    () async {
      var reads = 0;
      var queries = 0;
      final first = Completer<CdnNetwork>();
      history = CdnHistory(
        read: () => ++reads,
        network: () => ++queries == 1
            ? first.future
            : Future.value(const CdnNetwork(cell, false)),
      );
      final pending = history.scope();
      expect(history.scope(), same(pending));
      first.complete(const CdnNetwork(wifi, true));
      expect((await pending).wifi, isTrue);
      expect((await history.scope()).id, cell);
      expect(queries, 2);
      expect(reads, 1);
    },
  );

  test(
    'unknown, poor and stale leaders race only if there are alternatives',
    () {
      expect(history.shouldRace(wifi, []), isFalse);
      expect(history.shouldRace(wifi, [a]), isFalse);
      expect(history.shouldRace(wifi, urls), isTrue);
      sample(a, delay: 900);
      sample(b, mbps: 1);
      expect(history.shouldRace(wifi, urls), isTrue);
      expect(history.shouldRace(wifi, [b, a]), isTrue);
      sample(b, mbps: 1, audio: true);
      expect(history.shouldRace(wifi, [b, a], audio: true), isFalse);
      now = now.add(const Duration(minutes: 16));
      history.record(wifi, b, audio: true, stalled: false);
      expect(history.shouldRace(wifi, [b, a], audio: true), isTrue);
    },
  );

  test(
    'orders signed URLs by origin without changing ties, track or network',
    () {
      const rotated = 'https://B.example:443/next?sign=%26%2B';
      const otherPort = 'https://b.example:444/v';
      const available = [a, rotated, b, otherPort];
      expect(history.ranked(wifi, available), available);
      sample(b);
      final ranked = history.ranked(wifi, available);
      expect(ranked, [rotated, b, a, otherPort]);
      expect(history.shouldRace(wifi, ranked), isFalse);
      expect(history.ranked(cell, available), available);
      expect(history.ranked('wifi:another', available), available);
      expect(history.ranked(wifi, available, audio: true), available);
      expect(history.shouldRace(cell, ranked), isTrue);
      expect(history.shouldRace(wifi, ranked, audio: true), isTrue);
      expect(history.ranked(wifi, [a]), [a]);
      sample(a);
      expect(history.ranked(wifi, available), available);
    },
  );

  test('learns recent latency and throughput, favors less jitter on a tie', () {
    sample(a, mbps: 8);
    sample(a, mbps: 16);
    sample(b, mbps: 10);
    expect(history.ranked(wifi, urls).first, b);
    for (var n = 0; n < 8; n++) {
      sample(a, mbps: 60);
    }
    expect(history.ranked(wifi, urls).first, a);
    for (var n = 0; n < 8; n++) {
      sample(a, delay: 500, mbps: 60);
    }
    expect(history.ranked(wifi, urls).first, b);
  });

  test(
    'cooldown and independent failure and stall metrics affect recovery',
    () {
      sample(a);
      history.record(wifi, a, success: false);
      expect(history.ranked(wifi, urls).first, b);
      expect(history.shouldRace(wifi, urls), isTrue);
      for (var n = 0; n < 10; n++) {
        history.record(wifi, a, stalled: false);
      }
      now = now.add(const Duration(minutes: 2));
      expect(history.shouldRace(wifi, urls), isTrue);
      sample(a);
      expect(history.shouldRace(wifi, urls), isFalse);
      history.record(wifi, a, stalled: true);
      expect(history.ranked(wifi, urls).first, b);
      now = now.add(const Duration(minutes: 2));
      expect(history.shouldRace(wifi, urls), isTrue);
      history.record(wifi, a, stalled: false);
      expect(history.shouldRace(wifi, urls), isFalse);
    },
  );

  test(
    'expired or future records and malformed sources cannot bias rankings',
    () {
      history
        ..record(wifi, 'bad', success: false)
        ..record(wifi, 'file:///tmp/file', success: true);
      sample(b);
      expect(history.ranked(wifi, urls).first, b);
      now = now.add(const Duration(days: 1));
      expect(history.ranked(wifi, urls), urls);
      expect(history.shouldRace(wifi, [b, a]), isTrue);
      sample(b);
      now = now.subtract(const Duration(seconds: 1));
      expect(history.ranked(wifi, urls), urls);
      expect(history.shouldRace(wifi, [b, a]), isTrue);
    },
  );

  testWidgets('persists bounded anonymous snapshots, not per-chunk writes', (
    tester,
  ) async {
    final writes = <Map<String, List<num?>>>[];
    history = CdnHistory(
      now: () => now,
      write: (data) async => writes.add(data),
    );
    for (var n = 0; n < 160; n++) {
      sample('https://$n.example/a');
    }
    for (var n = 0; n < 100; n++) {
      sample(b);
    }
    expect(writes, isEmpty);
    await tester.pump(const Duration(seconds: 10));
    expect(writes.single, hasLength(128));
    expect(writes.single.keys, everyElement(matches(r'^[a-f0-9]{24}$')));
    await history.flush();
    expect(writes, hasLength(1));
    history = CdnHistory(
      now: () => now,
      network: () => Future.value(const CdnNetwork(wifi, true)),
      read: () => {
        'not-a-digest': [0],
        '0123456789abcdef01234567': 'corrupt',
        ...writes.single,
      },
    );
    await history.scope();
    expect(history.ranked(wifi, urls).first, b);
    expect(history.shouldRace(wifi, [b, a]), isFalse);
    expect(history.ranked(cell, urls), urls);
  });
}
