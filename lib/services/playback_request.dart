import 'dart:io' show Platform;

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/cdn_history.dart';
import 'package:PiliPlus/services/playback_trace.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart' show CancelToken;

typedef PlaybackTarget = ({
  String bvid,
  int cid,
  int? epId,
  int? seasonId,
  VideoType type,
  String? language,
  bool tryLook,
  bool voiceBalance,
  Object account,
});

PlaybackTarget playbackTarget({
  required String bvid,
  required int cid,
  required VideoType type,
  int? epId,
  int? seasonId,
  String? language,
  bool? voiceBalance,
}) {
  final account = Accounts.video;
  return (
    bvid: bvid,
    cid: cid,
    epId: epId,
    seasonId: seasonId,
    type: type == .pgc && !account.isLogin ? VideoType.ugc : type,
    language: language,
    tryLook: !account.isLogin && Pref.p1080,
    voiceBalance:
        voiceBalance ?? (Platform.isAndroid && Pref.audioNormalization != '0'),
    account: account,
  );
}

class PlaybackRequest {
  PlaybackRequest(this.target, {bool foreground = true}) {
    if (foreground) activate();
    result = fetch(VideoQuality.hdrVivid.code).then((response) {
      _completed = true;
      trace?.mark('playurl');
      return response;
    });
  }

  final PlaybackTarget target;
  final _cancel = CancelToken();
  late final Future<LoadingState<PlayUrlModel>> result;
  Future<CdnNetwork>? network;
  PlaybackTrace? trace;
  bool _completed = false;
  bool get cancelled => _cancel.isCancelled;

  void activate() {
    final watch = trace ??= PlaybackTrace();
    if (_completed) watch.mark('playurl');
    network ??= CdnHistory.instance.scope().then((scope) {
      watch.mark('network');
      return scope;
    });
  }

  Future<LoadingState<PlayUrlModel>> fetch(int quality) async {
    try {
      return await VideoHttp.videoUrl(
        cid: target.cid,
        bvid: target.bvid,
        qn: quality,
        epid: target.epId,
        seasonId: target.seasonId,
        tryLook: target.tryLook,
        videoType: target.type,
        language: target.language,
        voiceBalance: target.voiceBalance,
        cancelToken: _cancel,
      );
    } on Exception catch (error) {
      return Error(error.toString());
    }
  }

  void cancel() {
    if (!cancelled) _cancel.cancel();
  }
}
