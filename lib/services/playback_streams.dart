import 'dart:async';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/btr_proxy.dart';
import 'package:PiliPlus/services/cdn_history.dart';
import 'package:PiliPlus/services/cdn_race.dart';
import 'package:PiliPlus/services/playback_trace.dart';
import 'package:PiliPlus/utils/video_utils.dart';

typedef PlaybackInputs = ({
  VideoItem video,
  AudioItem? audio,
  String network,
  String? proxy,
  CDNService service,
  bool disableAudioCDN,
  bool audioOnly,
});

class SourcePlan {
  const SourcePlan(this.urls, {required this.peer, required this.race});

  final List<String> urls;
  final bool peer;
  final bool race;

  static SourcePlan? choose(
    Iterable<String> urls, {
    required CdnHistory history,
    required String network,
    required CDNService service,
    required bool audio,
    Set<String> failed = const {},
  }) {
    final candidates = CdnCandidates(
      urls.where((url) => !failed.contains(url)),
    );
    final peer = candidates.normal.isEmpty;
    final available = peer ? candidates.peer : candidates.normal;
    if (available.isEmpty) return null;
    String? preferred;
    if (!peer && service != CDNService.baseUrl) {
      final selected = VideoUtils.getCdnUrl(
        available,
        defaultCDNService: service,
      );
      if (!failed.contains(selected) &&
          (available.contains(selected) ||
              (service.host != null &&
                  Uri.tryParse(selected)?.host == service.host))) {
        preferred = selected;
      }
    }
    final ranked = history.ranked(network, [
      ?preferred,
      for (final url in available)
        if (url != preferred) url,
    ], audio: audio);
    if (service.host != null && preferred != null) {
      ranked
        ..remove(preferred)
        ..insert(0, preferred);
    }
    return SourcePlan(
      ranked,
      peer: peer,
      race:
          ranked.length > 1 &&
          (peer || history.shouldRace(network, ranked, audio: audio)),
    );
  }
}

class PlaybackStreams {
  PlaybackStreams(
    this.inputs, {
    required double Function() speed,
    required double Function() bufferSeconds,
    Duration? startAt,
    Set<String> failed = const {},
    CdnHistory? history,
  }) : _history = history ?? CdnHistory.instance,
       network = inputs.network {
    final (ua, ref) = playerHeaders(false);
    final sound = inputs.audio;
    BtrProxy? proxy(BaseItem track, bool audio) {
      final plan = SourcePlan.choose(
        track.playUrls,
        history: _history,
        network: network,
        service: audio && inputs.disableAudioCDN && inputs.service != .baseUrl
            ? .backupUrl
            : inputs.service,
        audio: audio,
        failed: failed,
      );
      if (plan == null) return null;
      return BtrProxy(
        plan.urls,
        userAgent: ua,
        referer: ref!,
        proxy: inputs.proxy,
        audio: audio,
        peer: plan.peer,
        race: plan.race,
        bandwidth: (track.bandWidth ?? 0) + (audio ? 0 : sound?.bandWidth ?? 0),
        speed: speed,
        bufferSeconds: bufferSeconds,
        segmentBase: track.segmentBase,
        startAt: startAt,
        onFirstByte: () => _trace?.mark(audio ? 'audio' : 'video'),
        onSample: (url, bytes, ms, ttfb, ok) {
          if (_closed) return;
          _history.record(
            network,
            url,
            audio: audio,
            ttfbMs: ttfb,
            bytes: bytes,
            elapsedMs: ms,
            success: ok,
          );
        },
      );
    }

    _audio = sound == null ? null : proxy(sound, true);
    _video = inputs.audioOnly && _audio != null
        ? null
        : proxy(inputs.video, false);
  }

  final PlaybackInputs inputs;
  final CdnHistory _history;
  String network;
  late final BtrProxy? _video;
  late final BtrProxy? _audio;
  PlaybackTrace? _trace;
  Future<void>? _opening;
  bool _closed = false;
  String? videoSource;
  String? audioSource;

  String? get videoUrl => _video?.winner ?? _video?.activeUrl;
  String? get audioUrl => _audio?.winner ?? _audio?.activeUrl;
  int get received =>
      (_video?.receivedBytes ?? 0) + (_audio?.receivedBytes ?? 0);
  int get delivered =>
      (_video?.deliveredBytes ?? 0) + (_audio?.deliveredBytes ?? 0);
  int get concurrency => _video?.concurrency ?? _audio?.concurrency ?? 0;
  bool get videoFallback => _video?.direct ?? false;
  bool get audioFallback => _audio?.direct ?? false;
  String get mode {
    final video = _video;
    if (video == null) return _audio == null ? '直连' : '仅音频';
    if (video.peer) return 'PCDN';
    return video.race ? 'CDN 竞速' : '普通 CDN';
  }

  void attach(PlaybackTrace trace) {
    _trace = trace;
    if ((_video?.receivedBytes ?? 0) > 0) trace.mark('video');
    if ((_audio?.receivedBytes ?? 0) > 0) trace.mark('audio');
  }

  Future<void> open() => _opening ??= _open();

  Future<void> _open() async {
    final (video, audio) = await (
      _video?.start(eager: true) ?? Future<String?>.value(),
      _audio?.start(eager: true) ?? Future<String?>.value(),
    ).wait;
    videoSource = video;
    audioSource = audio;
  }

  Future<void> prefetch() async {
    await open();
    if (_closed) return;
    final budget = ((inputs.video.bandWidth ?? 0) ~/ 8).clamp(
      512 * 1024,
      1536 * 1024,
    );
    await Future.wait([
      if (_video case final video?) video.prefetch(budget),
      if (_audio case final audio?) audio.prefetch(64 * 1024),
    ]);
  }

  void seek(Duration position) {
    _video?.seek(position);
    _audio?.seek(position);
  }

  void reportStall(bool stalled, {bool audio = false}) {
    final sound = audio || _video == null;
    final url = (sound ? _audio : _video)?.activeUrl;
    if (url != null) {
      _history.record(network, url, audio: sound, stalled: stalled);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _trace = null;
    await Future.wait([
      if (_video case final video?) video.close(),
      if (_audio case final audio?) audio.close(),
    ]);
  }
}

class PlaybackSession {
  PlaybackSession(this.trace);

  final PlaybackTrace trace;
  PlaybackStreams? streams;
  Timer? _trafficTimer;
  Timer? _stallTimer;
  int _received = 0;
  int _delivered = 0;
  bool _playing = false;
  bool _inPlayback = false;
  bool _stalled = false;
  bool _closed = false;

  void _sample() {
    final current = streams;
    if (current == null) return;
    if (current.videoFallback) trace.mark('videoFallback');
    if (current.audioFallback) trace.mark('audioFallback');
    trace.traffic(
      received: _received + current.received,
      delivered: _delivered + current.delivered,
      concurrency: current.concurrency,
    );
  }

  Future<void> open(
    PlaybackStreams next, {
    Duration? startAt,
    bool preloaded = false,
  }) async {
    _detach();
    streams = next;
    trace.route(
      next.mode,
      preloaded: preloaded,
      resumed: startAt != null && startAt > Duration.zero,
      audioOnly: next.inputs.audioOnly,
    );
    next.attach(trace);
    _sample();
    _trafficTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _sample(),
    );
    await next.open();
    if (_closed || streams != next) return;
    if (preloaded && startAt != null) next.seek(startAt);
    trace.mark('source');
  }

  void playing(bool playing) {
    _playing = playing;
    if (!playing) _stallTimer?.cancel();
    trace.playing(playing);
  }

  void buffering(bool buffering) {
    trace.buffering(buffering);
    _stallTimer?.cancel();
    if (_closed || !buffering || !_inPlayback || !_playing) return;
    _stallTimer = Timer(const Duration(milliseconds: 800), () {
      _stalled = true;
      streams?.reportStall(true);
    });
  }

  void seek(Duration target, {required bool buffered}) {
    _inPlayback = false;
    _stallTimer?.cancel();
    trace.seek(target);
    if (!buffered) streams?.seek(target);
  }

  void frame(Duration? seek, bool rendered) {
    _inPlayback = true;
    trace.frame(seek, rendered);
  }

  void _detach() {
    _stallTimer?.cancel();
    _trafficTimer?.cancel();
    final current = streams;
    if (current == null) return;
    if (_inPlayback && !_stalled) current.reportStall(false);
    _sample();
    _received += current.received;
    _delivered += current.delivered;
    unawaited(current.close());
    _inPlayback = _stalled = false;
    streams = null;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _detach();
    trace.finish();
  }
}
