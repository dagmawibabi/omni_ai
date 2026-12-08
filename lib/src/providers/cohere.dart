import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/models.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';
import 'rerank.dart';

/// Cohere with your Cohere key: Command chat (with tools and reasoning),
/// Embed (multilingual, images too) and Rerank.
///
/// ```dart
/// final ai = OmniAI(cohereKey: '…');
/// await ai.ask('Hi', model: 'cohere:command-a-03-2025');
/// final top = await ai.rerank('How do I reset my password?', faqs, model: 'cohere:rerank-v3.5', topN: 3);
/// ```
class CohereProvider extends OpenAICompatibleProvider {
  CohereProvider({
    super.apiKey,
    super.baseUrl = 'https://api.cohere.ai/compatibility/v1',
    this.nativeUrl = 'https://api.cohere.com',
    super.headers,
    super.httpClient,
  }) : super(id: 'cohere', name: 'Cohere', supportedTypes: const {ModelType.text, ModelType.embedding});

  /// Cohere's own API, for reranking and the model list.
  final String nativeUrl;

  @override
  String get apiKeyUrl => 'https://dashboard.cohere.com/api-keys';
  @override
  String get docsUrl => 'https://docs.cohere.com';
  @override
  String get modelsDevId => 'cohere';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'command-a-03-2025', ModelType.embedding: 'embed-v4.0'};

  /// The default rerank model.
  static const defaultRerankModel = 'rerank-v3.5';

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null || !modelId.contains('reasoning')) return const {};
    return {'reasoning_effort': effort == ReasoningEffort.none ? 'none' : 'high'};
  }

  @override
  RerankModel rerankModel(String modelId) =>
      HttpRerankModel(provider: id, modelId: modelId, net: net, url: Uri.parse('$nativeUrl/v2/rerank'), headers: authHeaders);

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j =
        net.json(await net.get(Uri.parse('$nativeUrl/v1/models?page_size=1000'), headers: authHeaders(), cancelToken: cancelToken)) as Map;
    final out = <ModelInfo>[];
    for (final m in (j['models'] as List? ?? const []).whereType<Map>()) {
      final mid = '${m['name'] ?? ''}';
      final endpoints = {for (final e in (m['endpoints'] as List? ?? const [])) '$e'};
      if (mid.isEmpty || m['is_deprecated'] == true) continue;
      final types = <ModelType>{
        if (endpoints.contains('chat')) ModelType.text,
        if (endpoints.contains('embed')) ModelType.embedding,
      };
      final rerank = endpoints.contains('rerank');
      if (types.isEmpty && !rerank) continue;
      out.add(ModelInfo(
        provider: id,
        modelId: mid,
        name: mid,
        lab: 'cohere',
        types: types,
        contextWindow: (m['context_length'] as num?)?.toInt(),
        toolCall: types.contains(ModelType.text),
        reasoning: mid.contains('reasoning'),
        attachment: '${m['features'] ?? ''}'.contains('vision') || mid.contains('vision'),
        tags: [if (rerank) 'rerank'],
      ));
    }
    return out;
  }
}
