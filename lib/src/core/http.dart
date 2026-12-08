import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;

import 'cancel.dart';
import 'errors.dart';

/// When to send a request again after it failed: rate limits (429),
/// overloaded or broken servers (5xx, 529) and dropped connections.
///
/// Waits grow 0.5 s, 1 s, 2 s… (with jitter, at most [maxDelay]), and a
/// `Retry-After` header from the provider wins. Streams retry only before
/// their first byte, so no text is ever sent twice.
///
/// ```dart
/// AiHttp.defaultRetry = const RetryPolicy(maxRetries: 4);
/// AiHttp.defaultRetry = RetryPolicy.none; // fail at once
/// ```
class RetryPolicy {
  const RetryPolicy({
    this.maxRetries = 2,
    this.initialDelay = const Duration(milliseconds: 500),
    this.maxDelay = const Duration(seconds: 20),
    this.retryOn = const {408, 409, 425, 429, 500, 502, 503, 504, 529},
    this.retryConnectionErrors = true,
  });

  /// Never retry.
  static const none = RetryPolicy(maxRetries: 0);

  /// Retries after the first try; 2 means up to 3 requests.
  final int maxRetries;
  final Duration initialDelay;

  /// The longest wait, including one asked for by `Retry-After`.
  final Duration maxDelay;

  /// HTTP statuses worth another try.
  final Set<int> retryOn;

  /// Retry when the connection fails before an answer (not on timeouts).
  final bool retryConnectionErrors;

  static final _random = Random();

  /// The wait before retry number [attempt] (1-based).
  Duration delay(int attempt, {Map<String, String>? headers}) {
    final asked = retryAfter(headers);
    if (asked != null) return asked > maxDelay ? maxDelay : asked;
    final base = initialDelay.inMicroseconds * pow(2, attempt - 1);
    final jitter = 0.8 + _random.nextDouble() * 0.4;
    final us = min((base * jitter).round(), maxDelay.inMicroseconds);
    return Duration(microseconds: us);
  }

  /// The wait a response asks for in `retry-after-ms` or `Retry-After`
  /// (seconds or an HTTP date).
  static Duration? retryAfter(Map<String, String>? headers) {
    if (headers == null) return null;
    String? h(String k) => headers[k] ?? headers.entries.where((e) => e.key.toLowerCase() == k).firstOrNull?.value;
    final ms = double.tryParse(h('retry-after-ms') ?? '');
    if (ms != null && ms >= 0) return Duration(milliseconds: ms.round());
    final v = h('retry-after');
    if (v == null) return null;
    final s = double.tryParse(v);
    if (s != null && s >= 0) return Duration(milliseconds: (s * 1000).round());
    try {
      final at = HttpDateParser.parse(v);
      final d = at.difference(DateTime.now().toUtc());
      return d.isNegative ? Duration.zero : d;
    } catch (_) {
      return null;
    }
  }
}

/// Parses RFC 1123 dates (`Wed, 21 Oct 2026 07:28:00 GMT`).
class HttpDateParser {
  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static DateTime parse(String v) {
    final m = RegExp(r'(\d{1,2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2})').firstMatch(v);
    if (m == null) throw FormatException('Not an HTTP date', v);
    final month = _months.indexOf(m[2]!) + 1;
    if (month == 0) throw FormatException('Not an HTTP date', v);
    return DateTime.utc(int.parse(m[3]!), month, int.parse(m[1]!), int.parse(m[4]!), int.parse(m[5]!), int.parse(m[6]!));
  }
}

/// One HTTP attempt, for logging and metrics. Holds no headers or bodies,
/// so no keys or prompts leak into logs.
class AiHttpEvent {
  const AiHttpEvent({
    required this.provider,
    required this.method,
    required this.url,
    required this.duration,
    required this.attempt,
    this.statusCode,
    this.error,
    this.willRetry = false,
  });

  /// e.g. `OpenAI`.
  final String provider;
  final String method;

  /// The URL without its query (which may hold a key).
  final Uri url;

  /// Until the answer's headers (streams keep going after this).
  final Duration duration;

  /// 1 for the first try.
  final int attempt;
  final int? statusCode;
  final Object? error;

  /// Whether another try follows.
  final bool willRetry;

  bool get ok => statusCode != null && statusCode! >= 200 && statusCode! < 300;

  @override
  String toString() =>
      '$provider $method ${url.host}${url.path} → ${statusCode ?? error} in ${duration.inMilliseconds} ms${attempt > 1 ? ' (try $attempt)' : ''}${willRetry ? ', retrying' : ''}';
}

/// Shared HTTP plumbing: cancellable requests, timeouts, retries and
/// readable errors.
class AiHttp {
  AiHttp({required this.provider, http.Client? client, this.retry}) : _injected = client;

  final String provider;
  final http.Client? _injected;

  /// This client's retries; [defaultRetry] when null.
  RetryPolicy? retry;

  /// Retries for every provider that has none of its own.
  static RetryPolicy defaultRetry = const RetryPolicy();

  /// Called after every HTTP attempt by every provider: log, count, time.
  ///
  /// ```dart
  /// AiHttp.observers.add((e) => debugPrint('$e'));
  /// ```
  static final observers = <void Function(AiHttpEvent event)>[];

  RetryPolicy get _policy => retry ?? defaultRetry;

  void _emit(AiHttpEvent e) {
    for (final o in List.of(observers)) {
      try {
        o(e);
      } catch (_) {}
    }
  }

  static Uri _bare(Uri u) => Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null, path: u.path);

  /// A client for one request; closed on cancel unless it was injected.
  ({http.Client client, void Function() done}) _open(CancelToken? token) {
    if (_injected != null) {
      return (client: _injected, done: () {});
    }
    final c = http.Client();
    final remove = token?.onCancel(c.close) ?? () {};
    return (
      client: c,
      done: () {
        remove();
        c.close();
      }
    );
  }

  Future<http.Response> get(
    Uri url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 45),
    CancelToken? cancelToken,
  }) =>
      _run(cancelToken, 'GET', url, (c) => c.get(url, headers: headers).timeout(timeout));

  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? json,
    Object? body,
    Duration timeout = const Duration(seconds: 120),
    CancelToken? cancelToken,
  }) =>
      _run(
        cancelToken,
        'POST',
        url,
        (c) => c
            .post(
              url,
              headers: {if (json != null) 'Content-Type': 'application/json', ...?headers},
              body: json != null ? jsonEncode(json) : body,
            )
            .timeout(timeout),
      );

  Future<http.Response> delete(
    Uri url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 45),
    CancelToken? cancelToken,
  }) =>
      _run(cancelToken, 'DELETE', url, (c) => c.delete(url, headers: headers).timeout(timeout));

  /// Sends [request] and waits for the whole body. Use [lines] or [bytes]
  /// when the answer is a stream.
  Future<http.Response> sendRequest(
    http.BaseRequest request, {
    CancelToken? cancelToken,
    Duration timeout = const Duration(seconds: 120),
  }) {
    final template = request is http.Request ? _snapshot(request) : null;
    var first = true;
    return _run(cancelToken, request.method, request.url, (c) async {
      final r = first ? request : (template?.call() ?? request);
      first = false;
      return http.Response.fromStream(await c.send(r).timeout(timeout));
    }, canRepeat: template != null);
  }

  Future<http.Response> multipart(
    Uri url, {
    Map<String, String>? headers,
    Map<String, String> fields = const {},
    List<http.MultipartFile> files = const [],
    Duration timeout = const Duration(seconds: 120),
    CancelToken? cancelToken,
  }) {
    // MultipartFile streams are read once; keep the bytes to send again.
    final ready = Future.wait([
      for (final f in files)
        f.finalize().toBytes().then((b) => (field: f.field, bytes: b, filename: f.filename, type: MediaTypeLike(f.contentType.toString()))),
    ]);
    return _run(cancelToken, 'POST', url, (c) async {
      final kept = await ready;
      final req = http.MultipartRequest('POST', url)
        ..headers.addAll(headers ?? const {})
        ..fields.addAll(fields)
        ..files.addAll([
          for (final k in kept) http.MultipartFile.fromBytes(k.field, k.bytes, filename: k.filename, contentType: k.type.parsed),
        ]);
      return http.Response.fromStream(await c.send(req).timeout(timeout));
    });
  }

  Future<http.Response> _run(CancelToken? token, String method, Uri url, Future<http.Response> Function(http.Client) f,
      {bool canRepeat = true}) async {
    final policy = _policy;
    for (var attempt = 1;; attempt++) {
      if (token?.isCancelled ?? false) throw const AiCancelledException();
      final h = _open(token);
      final watch = Stopwatch()..start();
      http.Response? res;
      Object? failure;
      try {
        res = await f(h.client);
      } on TimeoutException {
        _emit(AiHttpEvent(provider: provider, method: method, url: _bare(url), duration: watch.elapsed, attempt: attempt, error: 'timeout'));
        throw AiException('$provider took too long to answer.', provider: provider);
      } catch (e) {
        if (token?.isCancelled ?? false) throw const AiCancelledException();
        if (e is AiException) rethrow;
        failure = e;
      } finally {
        h.done();
      }
      final again = canRepeat &&
          attempt <= policy.maxRetries &&
          (res == null ? policy.retryConnectionErrors : policy.retryOn.contains(res.statusCode));
      _emit(AiHttpEvent(
        provider: provider,
        method: method,
        url: _bare(url),
        duration: watch.elapsed,
        attempt: attempt,
        statusCode: res?.statusCode,
        error: failure,
        willRetry: again,
      ));
      if (!again) {
        if (res != null) return res;
        throw AiException('Could not reach $provider: $failure', provider: provider);
      }
      await _wait(policy.delay(attempt, headers: res?.headers), token);
    }
  }

  static Future<void> _wait(Duration d, CancelToken? token) async {
    if (d <= Duration.zero) return;
    await Future.any([Future<void>.delayed(d), if (token != null) token.whenCancelled]);
    if (token?.isCancelled ?? false) throw const AiCancelledException();
  }

  /// A function that makes fresh copies of [r], to send it again.
  static http.Request Function() _snapshot(http.Request r) {
    final method = r.method, url = r.url, headers = Map.of(r.headers), body = r.bodyBytes;
    final follow = r.followRedirects, max = r.maxRedirects, persistent = r.persistentConnection;
    return () => http.Request(method, url)
      ..headers.addAll(headers)
      ..bodyBytes = body
      ..followRedirects = follow
      ..maxRedirects = max
      ..persistentConnection = persistent;
  }

  /// Sends a streaming request, retrying failed connections and retryable
  /// statuses before any of the answer is read.
  Future<http.StreamedResponse> _sendStreaming(
      http.BaseRequest request, ({http.Client client, void Function() done}) Function() open, CancelToken? token,
      {required Duration connectTimeout, required void Function(void Function()) keep}) async {
    final policy = _policy;
    final template = request is http.Request ? _snapshot(request) : null;
    for (var attempt = 1;; attempt++) {
      if (token?.isCancelled ?? false) throw const AiCancelledException();
      final h = open();
      final watch = Stopwatch()..start();
      final req = attempt == 1 ? request : template!();
      http.StreamedResponse? res;
      Object? failure;
      try {
        res = await h.client.send(req).timeout(connectTimeout);
      } on TimeoutException {
        h.done();
        _emit(AiHttpEvent(provider: provider, method: req.method, url: _bare(req.url), duration: watch.elapsed, attempt: attempt, error: 'timeout'));
        throw AiException('$provider took too long to answer.', provider: provider);
      } catch (e) {
        h.done();
        if (token?.isCancelled ?? false) throw const AiCancelledException();
        failure = e;
      }
      final ok = res != null && res.statusCode >= 200 && res.statusCode < 300;
      final again = !ok &&
          template != null &&
          attempt <= policy.maxRetries &&
          (res == null ? policy.retryConnectionErrors : policy.retryOn.contains(res.statusCode));
      _emit(AiHttpEvent(
        provider: provider,
        method: req.method,
        url: _bare(req.url),
        duration: watch.elapsed,
        attempt: attempt,
        statusCode: res?.statusCode,
        error: failure,
        willRetry: again,
      ));
      if (res == null) {
        if (again) {
          await _wait(policy.delay(attempt), token);
          continue;
        }
        throw AiException('Lost the connection to $provider: $failure', provider: provider);
      }
      if (ok) {
        keep(h.done);
        return res;
      }
      final body = await res.stream.bytesToString().catchError((Object _) => '');
      h.done();
      if (!again) throw apiError(res.statusCode, body);
      await _wait(policy.delay(attempt, headers: res.headers), token);
    }
  }

  /// Sends [request] and returns its body as a stream of text lines.
  /// Throws [AiException] on a non-2xx answer.
  Stream<String> lines(
    http.BaseRequest request, {
    CancelToken? cancelToken,
    Duration connectTimeout = const Duration(seconds: 120),
    Duration idleTimeout = const Duration(seconds: 180),
  }) async* {
    if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
    void Function() done = () {};
    try {
      final res = await _sendStreaming(request, () => _open(cancelToken), cancelToken,
          connectTimeout: connectTimeout, keep: (d) => done = d);
      await for (final line in res.stream.timeout(idleTimeout).transform(utf8.decoder).transform(const LineSplitter())) {
        if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
        yield line;
      }
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw AiException('$provider stopped answering.', provider: provider);
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
      throw AiException('Lost the connection to $provider: $e', provider: provider);
    } finally {
      done();
    }
  }

  /// Sends [request] and streams its raw bytes (for audio streaming).
  Stream<List<int>> bytes(http.BaseRequest request, {CancelToken? cancelToken}) async* {
    void Function() done = () {};
    try {
      final res = await _sendStreaming(request, () => _open(cancelToken), cancelToken,
          connectTimeout: const Duration(seconds: 120), keep: (d) => done = d);
      yield* res.stream;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
      rethrow;
    } finally {
      done();
    }
  }

  /// Throws unless [r] is 2xx; returns its decoded JSON otherwise.
  dynamic json(http.Response r) {
    ensureOk(r);
    final text = utf8.decode(r.bodyBytes);
    if (text.trim().isEmpty) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      throw AiException('$provider answered with something that is not JSON.', provider: provider, body: text);
    }
  }

  void ensureOk(http.Response r) {
    if (r.statusCode >= 200 && r.statusCode < 300) return;
    throw apiError(r.statusCode, utf8.decode(r.bodyBytes, allowMalformed: true));
  }

  AiException apiError(int status, String body) {
    final text = errorText(body);
    final hint = switch (status) {
      401 || 403 => ' Check your $provider API key.',
      429 => ' Slow down or check your $provider quota.',
      _ => '',
    };
    return AiException(
      text.isEmpty ? '$provider answered $status.$hint' : '$text$hint',
      provider: provider,
      statusCode: status,
      body: body,
    );
  }

  /// The readable message inside an error body from any provider.
  static String errorText(String body) {
    try {
      var j = jsonDecode(body);
      // Google wraps errors in a one-item list sometimes.
      if (j is List && j.isNotEmpty) j = j.first;
      if (j is Map) {
        final e = j['error'];
        if (e is Map && e['message'] != null) return '${e['message']}';
        if (e is String) return e;
        final d = j['detail'];
        if (d is Map && d['message'] != null) return '${d['message']}';
        if (d is String) return d;
        if (d is List && d.isNotEmpty && d.first is Map) return '${(d.first as Map)['msg'] ?? d.first}';
        if (j['message'] != null) return '${j['message']}';
      }
    } catch (_) {}
    final t = body.trim();
    return t.length > 300 ? '${t.substring(0, 300)}…' : t;
  }
}

/// Reads Server-Sent Events from text lines: yields each `data:` payload
/// (multi-line data joined), skipping `[DONE]`.
Stream<String> sseData(Stream<String> lines) async* {
  final buf = StringBuffer();
  await for (final raw in lines) {
    final line = raw.trimRight();
    if (line.isEmpty) {
      if (buf.isNotEmpty) {
        final data = buf.toString();
        buf.clear();
        if (data != '[DONE]') yield data;
      }
      continue;
    }
    if (line.startsWith(':')) continue;
    if (line.startsWith('data:')) {
      final d = line.substring(5).trimLeft();
      // Many servers send one JSON object per data line without a blank
      // line between; emit those at once.
      if (buf.isEmpty && _looksWhole(d)) {
        if (d != '[DONE]') yield d;
        continue;
      }
      if (buf.isNotEmpty) buf.write('\n');
      buf.write(d);
    }
  }
  if (buf.isNotEmpty && buf.toString() != '[DONE]') yield buf.toString();
}

bool _looksWhole(String d) {
  if (d == '[DONE]') return true;
  if (!(d.startsWith('{') || d.startsWith('['))) return false;
  try {
    jsonDecode(d);
    return true;
  } catch (_) {
    return false;
  }
}

Map<String, String> bearer(String key) => {'Authorization': 'Bearer $key'};

/// A content type kept as text, to rebuild multipart files for a retry.
class MediaTypeLike {
  MediaTypeLike(this.value);
  final String value;
  MediaType? get parsed {
    try {
      return MediaType.parse(value);
    } catch (_) {
      return null;
    }
  }
}
