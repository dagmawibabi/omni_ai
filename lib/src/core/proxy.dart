import 'dart:async';

import 'package:http/http.dart' as http;

/// Sends every provider request through your own server, so API keys stay
/// on the server instead of in the app.
///
/// ```dart
/// final ai = OmniAI(proxy: AiProxy(
///   Uri.parse('https://api.example.com/ai'),
///   headers: () async => {'Authorization': 'Bearer ${await auth.idToken()}'},
/// ));
/// await ai.ask('Hi', model: 'openai:gpt-6-luna'); // no OpenAI key in the app
/// ```
///
/// A request to `https://api.openai.com/v1/responses` goes to
/// `https://api.example.com/ai/api.openai.com/v1/responses`, with the
/// provider's key headers (`Authorization`, `x-api-key`, `api-key`,
/// `x-goog-api-key`, `xi-api-key`…) and `key` query parameter removed and
/// [headers] added. Your server checks the user, adds the real key for that
/// host and forwards it. `example/proxy/server.dart` is a ready server.
///
/// Only requests that carry a key go through it. Downloads of generated
/// files (image and video links) and other keyless requests go directly.
class AiProxy {
  AiProxy(this.url, {this.headers, this.hosts, this.providers});

  /// Your server's base address.
  final Uri url;

  /// Headers for your server (the user's session token…), fetched for each
  /// request so tokens can refresh.
  final FutureOr<Map<String, String>> Function()? headers;

  /// Only these hosts go through the proxy; others are sent directly.
  /// Null sends everything through it.
  final Set<String>? hosts;

  /// Ids of the providers your server serves (`openai`, `anthropic`…).
  /// `OmniAI` gives these [placeholderKey] so they count as set up. Null
  /// means every cloud provider. Keys set in the app still win.
  final Set<String>? providers;

  /// The key providers are given in proxy mode, so they count as set up.
  /// Your server never sees it: key headers are removed.
  static const placeholderKey = 'omni-proxy';

  /// Header names that carry provider keys. Removed before sending.
  static const keyHeaders = {
    'authorization',
    'x-api-key',
    'api-key',
    'x-goog-api-key',
    'xi-api-key',
    'x-key',
    'cartesia-api-key',
  };

  /// The proxied address of [target].
  Uri rewrite(Uri target) {
    final base = url.path.endsWith('/') ? url.path.substring(0, url.path.length - 1) : url.path;
    final query = Map.of(target.queryParametersAll)..remove('key');
    return url.replace(
      path: '$base/${target.host}${target.hasPort && target.port != 443 && target.port != 80 ? ':${target.port}' : ''}${target.path}',
      queryParameters: query.isEmpty ? null : query,
    );
  }

  /// Whether [target] goes through the proxy.
  bool covers(Uri target) {
    if (target.host == url.host && target.path.startsWith(url.path)) return false;
    if (target.host == 'localhost' || target.host == '127.0.0.1' || target.host == '::1') return false;
    return hosts == null || hosts!.contains(target.host);
  }

  /// Whether [request] carries a provider key, in a header or `?key=`.
  static bool carriesKey(http.BaseRequest request) =>
      request.url.queryParameters.containsKey('key') || request.headers.keys.any((k) => keyHeaders.contains(k.toLowerCase()));

  /// An HTTP client that sends through this proxy.
  http.Client client([http.Client? inner]) => ProxyClient(this, inner);
}

/// The [http.Client] behind [AiProxy].
class ProxyClient extends http.BaseClient {
  ProxyClient(this.proxy, [http.Client? inner]) : _inner = inner ?? http.Client();
  final AiProxy proxy;
  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!proxy.covers(request.url) || !AiProxy.carriesKey(request)) return _inner.send(request);
    final extra = await proxy.headers?.call() ?? const {};
    final out = http.StreamedRequest(request.method, proxy.rewrite(request.url))
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
    request.headers.forEach((k, v) {
      if (!AiProxy.keyHeaders.contains(k.toLowerCase())) out.headers[k] = v;
    });
    out.headers.addAll(extra);
    if (request.contentLength != null) out.contentLength = request.contentLength;
    final body = request.finalize();
    // Not listen().asFuture(): asFuture replaces onDone, so the body
    // would never close.
    unawaited(out.sink.addStream(body).then((_) => out.sink.close(), onError: (Object e, StackTrace st) {
      out.sink.addError(e, st);
      return out.sink.close();
    }));
    return _inner.send(out);
  }

  @override
  void close() => _inner.close();
}
