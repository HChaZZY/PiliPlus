import 'dart:async';

typedef FrameState = ({bool video, bool buffering, Duration position});

final class PlaybackFrameProbe {
  PlaybackFrameProbe({
    required this.state,
    required this.property,
    required this.onFrame,
    this.seek,
    this.from,
  }) : assert((seek == null) == (from == null));

  final FrameState Function() state;
  final String Function(String name) property;
  final void Function(bool rendered) onFrame;
  final Duration? seek;
  final Duration? from;

  static const _delays = [16, 32, 64, 128, 256, 500, 500, 500];
  final _watch = Stopwatch()..start();
  Timer? _timer;
  int _retry = 0;
  bool _queued = false;
  bool _sawSeek = false;
  Duration? _lastPosition;

  void cancel() {
    _watch.stop();
    _timer?.cancel();
  }

  void signal() {
    if (!_watch.isRunning || _queued || !state().video) return;
    _queued = true;
    _timer?.cancel();
    _timer = Timer(Duration.zero, _check);
  }

  void _check() {
    _queued = false;
    if (!_watch.isRunning || _watch.elapsedMilliseconds > 15000) {
      cancel();
      return;
    }
    final current = state();
    if (!current.video) return;
    final rendered = _frame(current);
    if (rendered != null) {
      cancel();
      onFrame(rendered);
    } else if (_retry < _delays.length) {
      _timer = Timer(Duration(milliseconds: _delays[_retry++]), _check);
    }
  }

  bool? _frame(FrameState current) {
    final seeking = property('seeking');
    if (seeking == 'yes') {
      _sawSeek = true;
      _lastPosition = null;
      return null;
    }
    final position = current.position;
    var landed = true;
    if (seek case final target?) {
      final distance = (target - position).abs();
      if (distance > const Duration(milliseconds: 500) ||
          (!_sawSeek && position == from)) {
        _lastPosition = null;
        return null;
      }
      if (!_sawSeek && position != target) {
        final before = (target - from!).abs();
        landed =
            before > const Duration(milliseconds: 100) && distance * 2 < before;
      }
    }
    final configured = property('vo-configured');
    if (configured == 'no') return null;
    final vo = property('current-vo');
    if (vo == 'null') return null;
    if (landed && seeking == 'no' && configured == 'yes' && vo.isNotEmpty) {
      // Both flag values require an actual current frame in the video output.
      final frame = property('video-frame-info/interlaced');
      if (frame == 'yes' || frame == 'no') return true;
    }
    final previous = _lastPosition;
    _lastPosition = current.buffering ? null : position;
    if (!current.buffering && previous != null && position > previous) {
      return false;
    }
    return null;
  }
}
