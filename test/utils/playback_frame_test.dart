import 'package:PiliPlus/plugin/pl_player/utils/playback_frame.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const start = Duration(seconds: 22);
  const target = Duration(seconds: 8);
  late FrameState state;
  late Map<String, String> properties;
  final frames = <bool>[];

  setUp(() {
    frames.clear();
    state = (video: true, buffering: false, position: start);
    properties = {
      'seeking': 'no',
      'vo-configured': 'yes',
      'current-vo': 'gpu',
      'video-frame-info/interlaced': 'no',
    };
  });

  PlaybackFrameProbe watch({Duration? seek}) {
    final probe = PlaybackFrameProbe(
      state: () => state,
      property: (name) => properties[name] ?? '',
      seek: seek,
      from: seek == null ? null : start,
      onFrame: frames.add,
    );
    addTearDown(probe.cancel);
    return probe;
  }

  Future<void> tick(PlaybackFrameProbe probe) {
    probe.signal();
    return Future<void>.delayed(Duration.zero);
  }

  test('resume reports a single current output frame per open', () async {
    final first = watch();
    await tick(first);
    await tick(first);
    expect(frames, [true]);
    await tick(watch());
    expect(frames, [true, true]);
  });

  test('seek ignores the old frame and waits for playback restart', () async {
    final probe = watch(seek: target);
    await tick(probe);
    properties['seeking'] = 'yes';
    state = (video: true, buffering: false, position: target);
    await tick(probe);
    expect(frames, isEmpty);
    properties['seeking'] = 'no';
    await tick(probe);
    await tick(probe);
    expect(frames, [true]);
  });

  test('only the last uncancelled seek can finish', () async {
    watch(seek: target)
      ..signal()
      ..cancel();
    final current = watch(seek: Duration.zero);
    state = (video: true, buffering: false, position: target);
    await tick(current);
    expect(frames, isEmpty);
    state = (video: true, buffering: false, position: Duration.zero);
    await tick(current);
    expect(frames, [true]);
  });

  test('a seek to the same position cannot reuse the visible frame', () async {
    final probe = watch(seek: start);
    await tick(probe);
    expect(frames, isEmpty);
    properties['seeking'] = 'yes';
    await tick(probe);
    properties['seeking'] = 'no';
    await tick(probe);
    expect(frames, [true]);
  });

  test('buffer changes do not establish a rendered frame', () async {
    properties.remove('video-frame-info/interlaced');
    final probe = watch();
    state = (video: true, buffering: true, position: start);
    await tick(probe);
    state = (video: true, buffering: false, position: start);
    await tick(probe);
    expect(frames, isEmpty);
    state = (
      video: true,
      buffering: false,
      position: const Duration(seconds: 23),
    );
    await tick(probe);
    expect(frames, [false]);
  });

  test('audio-only and null outputs cannot report frames', () async {
    final probe = watch();
    state = (video: false, buffering: false, position: start);
    await tick(probe);
    state = (video: false, buffering: false, position: target);
    await tick(probe);
    properties['current-vo'] = 'null';
    state = (video: true, buffering: false, position: target);
    await tick(probe);
    state = (video: true, buffering: false, position: start);
    await tick(probe);
    expect(frames, isEmpty);
  });
}
