import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/models.dart';
import '../core/realtime.dart';
import 'google.dart';
import 'provider.dart';

/// Gemini on Google Cloud Vertex AI: the same models as [GoogleProvider],
/// billed to your Google Cloud project, with its data-residency and
/// enterprise terms.
///
/// ```dart
/// // Vertex AI express mode: just an API key.
/// final ai = OmniAI(vertexKey: 'AQ.…');
/// // Or a project and region, with an access token from your backend.
/// final ai = OmniAI(vertexKey: 'ya29.…', vertexProject: 'my-project/europe-west4');
/// await ai.ask('Hi', model: 'vertex:gemini-2.5-flash');
/// ```
///
/// [endpoint] is empty for express mode, or `project` / `project/region`
/// (region defaults to `global`). A key starting with `ya29.` or `Bearer `
/// is sent as an OAuth access token; anything else as an API key.
/// Chat, tools, thinking, files, JSON output, image output and
/// transcription work as on [GoogleProvider].
class VertexProvider extends GoogleProvider implements HasApiKey, HasEndpoint {
  VertexProvider({super.apiKey, String project = '', super.httpClient}) : super(baseUrl: urlFor(project)) {
    _endpoint = project.trim();
  }

  var _endpoint = '';

  /// The base URL for [project] (`project` or `project/region`), or
  /// express mode when empty.
  static String urlFor(String project) {
    final p = project.trim();
    if (p.isEmpty) return 'https://aiplatform.googleapis.com/v1/publishers/google';
    final parts = p.split('/');
    final region = parts.length > 1 && parts[1].isNotEmpty ? parts[1] : 'global';
    final host = region == 'global' ? 'aiplatform.googleapis.com' : '$region-aiplatform.googleapis.com';
    return 'https://$host/v1/projects/${parts[0]}/locations/$region/publishers/google';
  }

  /// Models to offer when the list can't be read with this key.
  static const knownModels = ['gemini-2.5-pro', 'gemini-2.5-flash', 'gemini-2.5-flash-lite', 'gemini-2.5-flash-image'];

  @override
  String get endpoint => _endpoint;
  @override
  set endpoint(String value) {
    _endpoint = value.trim();
    baseUrl = urlFor(_endpoint);
  }

  @override
  String get endpointLabel => 'Project / region';
  @override
  String get endpointHint => 'Empty for express mode, or my-project/us-central1';

  @override
  String get id => 'vertex';
  @override
  String get name => 'Google Vertex AI';
  @override
  String get apiKeyUrl => 'https://console.cloud.google.com/vertex-ai/studio/settings/api-keys';
  @override
  String get docsUrl => 'https://cloud.google.com/vertex-ai/generative-ai/docs';
  @override
  String get modelsDevId => 'google-vertex';

  @override
  Set<ModelType> get capabilities => const {ModelType.text, ModelType.image, ModelType.transcription};

  /// Gemini Live on Vertex needs a different socket; use `google` for it.
  @override
  RealtimeModel realtimeModel(String modelId) =>
      throw UnsupportedFeatureException('Gemini Live is not built in for Vertex AI yet; use the google provider.', provider: id);

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'gemini-2.5-flash',
        ModelType.image: 'gemini-2.5-flash-image',
        ModelType.transcription: 'gemini-2.5-flash',
      };

  @override
  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    final token = key.startsWith('Bearer ') ? key.substring(7) : (key.startsWith('ya29.') ? key : null);
    return {
      if (token != null) 'Authorization': 'Bearer $token' else 'x-goog-api-key': key,
      'Content-Type': 'application/json',
    };
  }

  @override
  SpeechModel speechModel(String modelId) => throw UnsupportedFeatureException('Speech through Vertex AI is not supported here; use google.', provider: id);
  @override
  VideoModel videoModel(String modelId) => throw UnsupportedFeatureException('Video through Vertex AI is not supported here; use google.', provider: id);
  @override
  EmbeddingModel embeddingModel(String modelId) =>
      throw UnsupportedFeatureException('Embeddings through Vertex AI are not supported here; use google.', provider: id);

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final m in knownModels)
          ModelInfo(
            provider: id,
            modelId: m,
            name: m,
            lab: 'google',
            types: m.contains('image') ? const {ModelType.image} : const {ModelType.text, ModelType.transcription},
            reasoning: !m.contains('image'),
            toolCall: !m.contains('image'),
            structuredOutput: true,
            attachment: true,
          ),
      ];

  /// Counts the tokens of "Hi" to check the key and project.
  @override
  Future<String?> verify() async {
    try {
      net.json(await net.post(
        Uri.parse('$baseUrl/models/gemini-2.5-flash:countTokens'),
        headers: headers(),
        json: {
          'contents': [
            {
              'role': 'user',
              'parts': [
                {'text': 'Hi'},
              ],
            },
          ],
        },
        timeout: const Duration(seconds: 20),
      ));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}
