import 'dart:async';

import 'package:PiliPlus/services/playback_request.dart';
import 'package:PiliPlus/services/playback_streams.dart';

class EpisodePreload {
  EpisodePreload(this.network, PlaybackTarget target)
    : request = PlaybackRequest(target, foreground: false) {
    _expiry = Timer(const Duration(seconds: 90), cancel);
  }

  final String network;
  final PlaybackRequest request;
  PlaybackStreams? streams;
  late final Timer _expiry;

  static bool inWindow({
    required Duration position,
    required int durationMs,
    required int bufferedSeconds,
    required double speed,
  }) {
    if (position.inSeconds < 3 || speed <= 0) return false;
    final remaining = durationMs - position.inMilliseconds;
    if (remaining <= 0 || remaining > 20000 * speed) return false;
    final ahead = bufferedSeconds * 1000 - position.inMilliseconds;
    return ahead >= 8000 * speed || (ahead > 0 && ahead + 1000 >= remaining);
  }

  bool matches(PlaybackTarget target) =>
      _expiry.isActive && !request.cancelled && request.target == target;

  void adopt() {
    _expiry.cancel();
    request.activate();
  }

  void cancel() {
    _expiry.cancel();
    request.cancel();
    unawaited(streams?.close());
    streams = null;
  }
}
