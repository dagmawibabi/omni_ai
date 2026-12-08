// A small server that keeps your AI keys off your users' devices.
//
// The app sends every provider request here (`OmniAI(proxy: AiProxy(...))`),
// with its own session token instead of a key. This server checks the
// token, adds the real key for the provider's host and forwards the
// request, streaming the answer back.
//
//   OPENAI_API_KEY=sk-… ANTHROPIC_API_KEY=sk-ant-… APP_TOKEN=secret dart run example/proxy/server.dart
//
// In the app:
//
//   final ai = OmniAI(proxy: AiProxy(
//     Uri.parse('http://localhost:8787'),
//     headers: () async => {'Authorization': 'Bearer ${await auth.idToken()}'},
//     providers: {'openai', 'anthropic'},
//   ));
//
// Replace [checkUser] with your own sign-in check (Firebase, Supabase, your
// session cookies…), and add rate limits per user before going live.
//
// Uses only dart:io, so it runs anywhere Dart does.
import 'dart:io';

/// How each provider host wants its key: the environment variable holding
/// it and the headers to send it in.
final Map<String, (String, Map<String, String> Function(String key))> keys = {
  'api.openai.com': ('OPENAI_API_KEY', bearer),
  'api.anthropic.com': ('ANTHROPIC_API_KEY', (k) => {'x-api-key': k}),
  'generativelanguage.googleapis.com': ('GOOGLE_API_KEY', (k) => {'x-goog-api-key': k}),
  'aiplatform.googleapis.com': ('VERTEX_API_KEY', (k) => {'x-goog-api-key': k}),
  'api.groq.com': ('GROQ_API_KEY', bearer),
  'api.x.ai': ('XAI_API_KEY', bearer),
  'api.deepseek.com': ('DEEPSEEK_API_KEY', bearer),
  'api.mistral.ai': ('MISTRAL_API_KEY', bearer),
  'api.together.xyz': ('TOGETHER_API_KEY', bearer),
  'api.fireworks.ai': ('FIREWORKS_API_KEY', bearer),
  'api.cerebras.ai': ('CEREBRAS_API_KEY', bearer),
  'api.perplexity.ai': ('PERPLEXITY_API_KEY', bearer),
  'api.cohere.ai': ('COHERE_API_KEY', bearer),
  'api.cohere.com': ('COHERE_API_KEY', bearer),
  'api.voyageai.com': ('VOYAGE_API_KEY', bearer),
  'openrouter.ai': ('OPENROUTER_API_KEY', bearer),
  'ai-gateway.vercel.sh': ('AI_GATEWAY_API_KEY', bearer),
  'opencode.ai': ('OPENCODE_API_KEY', bearer),
  'api.elevenlabs.io': ('ELEVENLABS_API_KEY', (k) => {'xi-api-key': k}),
  'api.deepgram.com': ('DEEPGRAM_API_KEY', (k) => {'Authorization': 'Token $k'}),
  'api.assemblyai.com': ('ASSEMBLYAI_API_KEY', (k) => {'Authorization': k}),
  'api.cartesia.ai': ('CARTESIA_API_KEY', (k) => {'X-API-Key': k}),
  'queue.fal.run': ('FAL_KEY', (k) => {'Authorization': 'Key $k'}),
  'api.replicate.com': ('REPLICATE_API_TOKEN', bearer),
  'api.addisassistant.com': ('ADDIS_API_KEY', (k) => {'x-api-key': k}),
};

Map<String, String> bearer(String k) => {'Authorization': 'Bearer $k'};

/// The key and headers for [host], including hosts that depend on your
/// account (Azure resources, Bedrock and Vertex regions).
(String, Map<String, String> Function(String))? keyFor(String host) {
  if (keys[host] case final k?) return k;
  if (host.endsWith('.openai.azure.com') || host.endsWith('.services.ai.azure.com')) {
    return ('AZURE_OPENAI_API_KEY', (k) => {'api-key': k});
  }
  if (host.startsWith('bedrock') && host.endsWith('.amazonaws.com')) return ('AWS_BEARER_TOKEN_BEDROCK', bearer);
  if (host.endsWith('-aiplatform.googleapis.com')) return ('VERTEX_API_KEY', (k) => {'x-goog-api-key': k});
  return null;
}

/// Whether the request comes from one of your users. Replace this.
Future<bool> checkUser(HttpRequest request) async {
  final expected = Platform.environment['APP_TOKEN'];
  if (expected == null || expected.isEmpty) return true; // Local testing only.
  return request.headers.value('authorization') == 'Bearer $expected';
}

/// Headers never passed on, in either direction.
const hopHeaders = {
  'host', 'connection', 'keep-alive', 'transfer-encoding', 'upgrade', 'proxy-authorization', 'te', 'trailer', //
  'content-length', 'authorization', 'x-api-key', 'api-key', 'x-goog-api-key', 'xi-api-key', 'x-key', 'cartesia-api-key',
};

Future<void> main(List<String> args) async {
  final port = int.tryParse(Platform.environment['PORT'] ?? '') ?? 8787;
  final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
  final client = HttpClient()..autoUncompress = false;
  stdout.writeln('omni_ai proxy on http://localhost:$port');

  await for (final req in server) {
    _handle(req, client).catchError((Object e) {
      stderr.writeln('proxy error: $e');
      try {
        req.response
          ..statusCode = HttpStatus.badGateway
          ..write('{"error":{"message":"The AI proxy could not reach the provider."}}');
        req.response.close();
      } catch (_) {}
    });
  }
}

Future<void> _handle(HttpRequest req, HttpClient client) async {
  final res = req.response;
  // CORS, for Flutter web.
  res.headers
    ..set('access-control-allow-origin', '*')
    ..set('access-control-allow-headers', '*')
    ..set('access-control-allow-methods', 'GET, POST, PUT, PATCH, DELETE, OPTIONS');
  if (req.method == 'OPTIONS') return res.close();

  if (!await checkUser(req)) {
    res.statusCode = HttpStatus.unauthorized;
    res.write('{"error":{"message":"Sign in first."}}');
    return res.close();
  }

  // /api.openai.com/v1/responses → https://api.openai.com/v1/responses
  final segments = req.uri.pathSegments;
  if (segments.isEmpty) {
    res.statusCode = HttpStatus.notFound;
    return res.close();
  }
  final host = segments.first;
  final key = keyFor(host);
  final secret = key == null ? null : Platform.environment[key.$1];
  if (key == null || secret == null || secret.isEmpty) {
    res.statusCode = HttpStatus.forbidden;
    res.write('{"error":{"message":"This server does not serve $host."}}');
    return res.close();
  }
  final target = Uri.https(host, '/${segments.skip(1).join('/')}', req.uri.queryParameters.isEmpty ? null : req.uri.queryParameters);

  final out = await client.openUrl(req.method, target);
  req.headers.forEach((name, values) {
    if (!hopHeaders.contains(name.toLowerCase())) {
      for (final v in values) {
        out.headers.add(name, v, preserveHeaderCase: true);
      }
    }
  });
  key.$2(secret).forEach(out.headers.set);
  await out.addStream(req);
  final answer = await out.close();

  res.statusCode = answer.statusCode;
  answer.headers.forEach((name, values) {
    if (!hopHeaders.contains(name.toLowerCase()) && !name.toLowerCase().startsWith('access-control-')) {
      for (final v in values) {
        res.headers.add(name, v);
      }
    }
  });
  res.bufferOutput = false; // Stream server-sent events as they come.
  await res.addStream(answer);
  await res.close();
}
