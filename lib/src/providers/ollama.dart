import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';
import 'provider.dart';

/// Ollama: open models on your own computer or server, free and private.
/// Also Ollama's cloud (`https://ollama.com`) with an Ollama key.
///
/// ```dart
/// final ai = OmniAI(ollamaUrl: 'http://192.168.1.20:11434');
/// await ai.ask('Hi', model: 'ollama:llama3.2');
/// ```
///
/// On a phone, `localhost` is the phone itself: use your computer's
/// address and start Ollama with `OLLAMA_HOST=0.0.0.0`. The Android
/// emulator reaches the host at `http://10.0.2.2:11434`.
class OllamaProvider extends OpenAICompatibleProvider implements HasEndpoint {
  OllamaProvider({String serverUrl = defaultServerUrl, super.apiKey, super.headers, super.httpClient})
      : super(
          id: 'ollama',
          name: 'Ollama',
          baseUrl: '${_trim(serverUrl)}/v1',
          supportedTypes: const {ModelType.text, ModelType.embedding},
        );

  static const defaultServerUrl = 'http://localhost:11434';

  static String _trim(String url) {
    var u = url.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    if (u.endsWith('/v1')) u = u.substring(0, u.length - 3);
    return u;
  }

  /// The server, e.g. `http://localhost:11434`.
  String get serverUrl => baseUrl.substring(0, baseUrl.length - 3);
  set serverUrl(String url) => baseUrl = '${_trim(url.isEmpty ? defaultServerUrl : url)}/v1';

  @override
  String get endpoint => serverUrl;
  @override
  set endpoint(String value) => serverUrl = value;
  @override
  String get endpointLabel => 'Server';
  @override
  String get endpointHint => defaultServerUrl;

  @override
  String get apiKeyUrl => 'https://ollama.com/settings/keys';
  @override
  String get docsUrl => 'https://docs.ollama.com';
  @override
  bool get needsApiKey => false;
  @override
  bool get isConfigured => serverUrl.isNotEmpty;
  @override
  Duration get connectTimeout => const Duration(minutes: 5);

  @override
  bool thinksInTags(String modelId) => true;

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null) return const {};
    return {
      'reasoning_effort': switch (effort) {
        ReasoningEffort.none => 'none',
        ReasoningEffort.minimal || ReasoningEffort.low => 'low',
        ReasoningEffort.medium => 'medium',
        _ => 'high',
      },
    };
  }

  /// Installed models, from Ollama's own `/api/tags`, marked loaded when
  /// they are in memory.
  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final h = authHeaders();
    final tags = net.json(await net.get(Uri.parse('$serverUrl/api/tags'), headers: h, cancelToken: cancelToken)) as Map;
    final loaded = <String>{};
    try {
      final ps = net.json(await net.get(Uri.parse('$serverUrl/api/ps'), headers: h, cancelToken: cancelToken));
      for (final m in ((ps is Map ? ps['models'] : null) as List? ?? const []).whereType<Map>()) {
        loaded.add('${m['name'] ?? m['model']}');
      }
    } on AiException {
      // Older servers have no /api/ps.
    }
    return [
      for (final m in (tags['models'] as List? ?? const []).whereType<Map>())
        () {
          final name = '${m['name'] ?? m['model']}';
          final details = (m['details'] as Map?) ?? const {};
          final embed = name.contains('embed') || '${details['family']}'.contains('bert');
          return ModelInfo(
            provider: id,
            modelId: name,
            name: name,
            family: details['family'] as String?,
            types: embed ? const {ModelType.embedding} : const {ModelType.text},
            description: [details['parameter_size'], details['quantization_level']].whereType<String>().join(' · '),
            openWeights: true,
            toolCall: !embed,
            loaded: loaded.contains(name),
            extra: {'size': m['size']},
          );
        }(),
    ];
  }

  @override
  Future<String?> verify() async {
    try {
      net.json(await net.get(Uri.parse('$serverUrl/api/version'), headers: authHeaders(), timeout: const Duration(seconds: 10)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}
