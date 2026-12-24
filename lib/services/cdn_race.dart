import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

class CdnCandidates {
  final normal = <String>[];
  final peer = <String>[];
  static final _peerHost = RegExp(
    r'(^|[.-])(mcdn|pcdn|p2p|mountaintoys|szbdyd|saxysec|pkoplink|xycdn|'
    r'onething|bsccdn|uhabo|gjfzpt|jomodns)([.-]|$)',
  );
  static final _resource = RegExp(r'^/v\d+/resource');

  CdnCandidates(Iterable<String> urls) {
    final secondary = <String>[];
    for (final url in urls.toSet()) {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty) {
        continue;
      }
      final ip = InternetAddress.tryParse(uri.host) != null;
      if (_peerHost.hasMatch(uri.host) ||
          (ip && _resource.hasMatch(uri.path)) ||
          const {
            'mcdn',
            'pcdn',
          }.contains(uri.queryParameters['os']?.toLowerCase())) {
        peer.add(url);
      } else if (ip || (uri.port != 80 && uri.port != 443)) {
        secondary.add(url);
      } else {
        normal.add(url);
      }
    }
    normal.addAll(secondary);
  }
}

typedef CdnSample = void Function(
  String url,
  int bytes,
  int elapsedMs,
  int? ttfbMs,
  bool success,
);

class CdnRace {
  CdnRace({
    required this.userAgent,
    required this.referer,
    this.proxy,
    this.audio = false,
    this.keepWinner = false,
    this.onSample,
    this.onFirstByte,
    this.onPrefix,
  });

  final String userAgent;
  final String referer;
  final String? proxy;
  final bool audio;
  final bool keepWinner;
  final CdnSample? onSample;
  final void Function()? onFirstByte;
  final void Function(int total, Uint8List prefix)? onPrefix;

  ({int total, Uint8List bytes})? sample;
  String? contentType;
  int receivedBytes = 0;
  bool _notified = false;
  HttpClient? _winner;
  static final _range = RegExp(
    r'^bytes 0-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );
  final _result = Completer<String?>();
  final _running = <_Probe>{};
  Timer? _next;
  Timer? _deadline;

  HttpClient createClient() {
    final client = HttpClient()
      ..userAgent = userAgent
      ..connectionTimeout = const Duration(seconds: 4)
      ..autoUncompress = false;
    if (proxy != null) client.findProxy = (_) => 'PROXY $proxy';
    return client;
  }

  Future<HttpClientResponse> openRange(
    HttpClient client,
    String url,
    int start,
    int end,
  ) async {
    var uri = Uri.parse(url);
    for (var redirects = 0; ; redirects++) {
      final req = await client.getUrl(uri);
      req.followRedirects = false;
      req.headers
        ..set(HttpHeaders.refererHeader, referer)
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final res = await req.close();
      if (!res.isRedirect) return res;
      final location = res.headers.value(HttpHeaders.locationHeader);
      if (location == null || redirects >= 3) {
        throw const HttpException('Invalid media redirect');
      }
      uri = uri.resolve(location);
      if (uri.scheme != 'https' && uri.scheme != 'http') {
        throw const HttpException('Unsupported media redirect');
      }
      await res.drain<void>();
    }
  }

  static bool isMedia(HttpClientResponse response) {
    final type = response.headers.contentType;
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    return type?.primaryType != 'text' &&
        type?.subType != 'json' &&
        type?.subType != 'xml' &&
        (encoding == null || encoding.toLowerCase() == 'identity');
  }

  HttpClient? takeClient() {
    final client = _winner;
    _winner = null;
    return client;
  }

  void cancel() {
    _finish(null);
    takeClient()?.close(force: true);
  }

  void _finish(String? url, {bool timedOut = false}) {
    if (_result.isCompleted) return;
    _result.complete(url);
    _deadline?.cancel();
    _next?.cancel();
    final active = _running.toList();
    _running.clear();
    for (final attempt in active) {
      attempt.client.close(force: true);
      if (timedOut) attempt.report(onSample, false);
    }
  }

  Future<String?> run(List<String> urls, {bool race = true}) {
    if (_deadline != null || _result.isCompleted) return _result.future;
    var index = 0;
    void launch() {
      if (_result.isCompleted) return;
      _next?.cancel();
      if (index == urls.length) {
        if (_running.isEmpty) _finish(null);
        return;
      }
      final attempt = _Probe(urls[index++], createClient());
      _running.add(attempt);
      _probe(attempt, !race && urls.length == 1).then((ok) {
        if (!_running.remove(attempt)) return;
        if (ok && keepWinner && attempt.sample != null) {
          _winner = attempt.client;
        } else {
          attempt.client.close(force: true);
        }
        if (ok) {
          sample = attempt.sample;
          contentType = attempt.contentType;
          _finish(attempt.url);
        }
        attempt.report(onSample, ok);
        if (!ok) {
          launch();
        }
      });
      if (_running.length < 3 && index < urls.length) {
        _next = Timer(Duration(milliseconds: race ? 50 : 250), launch);
      }
    }

    _deadline = Timer(
      const Duration(milliseconds: 1500),
      () => _finish(null, timedOut: true),
    );
    launch();
    return _result.future;
  }

  Future<bool> _probe(_Probe attempt, bool streamPrefix) async {
    try {
      var target = (audio ? 8 : 32) * 1024;
      final res = await openRange(attempt.client, attempt.url, 0, target - 1);
      if (_result.isCompleted || !isMedia(res)) return false;
      attempt.contentType = res.headers.contentType?.mimeType;
      int? total;
      if (res.statusCode == 206) {
        final match = _range.firstMatch(
          res.headers.value('content-range') ?? '',
        );
        if (match == null) return false;
        total = int.tryParse(match[2]!);
        if (total == null && match[2] != '*') return false;
        if (total != null && total < target) target = total;
        if (int.tryParse(match[1]!) != target - 1 ||
            (res.contentLength >= 0 && res.contentLength != target)) {
          return false;
        }
      } else if (res.statusCode == 200) {
        if (res.contentLength >= 0 && res.contentLength < target) {
          target = res.contentLength;
        }
      } else {
        return false;
      }
      if (target <= 0) return false;
      final bytes = total == null ? null : Uint8List(target);
      await for (final chunk in res) {
        if (_result.isCompleted) return false;
        if (chunk.isEmpty) continue;
        receivedBytes += chunk.length;
        final offset = attempt.received;
        attempt.received += chunk.length;
        if (offset == 0 && const [60, 123, 91].contains(chunk.first)) {
          return false;
        }
        if (res.statusCode == 206 && attempt.received > target) return false;
        attempt.ttfb ??= attempt.watch.elapsedMilliseconds;
        if (!_notified) {
          _notified = true;
          onFirstByte?.call();
        }
        if (res.statusCode == 200 && attempt.received >= target) return true;
        if (total != null) {
          bytes!.setRange(offset, attempt.received, chunk);
          if (streamPrefix && res.contentLength == target) {
            contentType = attempt.contentType;
            onPrefix?.call(
              total,
              Uint8List.sublistView(bytes, 0, attempt.received),
            );
          }
        }
      }
      if (attempt.received != target) return false;
      if (total != null) attempt.sample = (total: total, bytes: bytes!);
      return true;
    } on IOException {
      return false;
    } on FormatException {
      return false;
    } on StateError {
      return false;
    } on ArgumentError {
      return false;
    }
  }
}

class _Probe {
  _Probe(this.url, this.client);

  final String url;
  final HttpClient client;
  final watch = Stopwatch()..start();
  int received = 0;
  int? ttfb;
  String? contentType;
  ({int total, Uint8List bytes})? sample;

  void report(CdnSample? callback, bool success) {
    callback?.call(
      url,
      received,
      watch.elapsedMilliseconds.clamp(1, 1 << 31),
      ttfb,
      success,
    );
  }
}
