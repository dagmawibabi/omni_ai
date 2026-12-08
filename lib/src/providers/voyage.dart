import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/models.dart';
import 'openai_compatible.dart';
import 'rerank.dart';

/// Voyage AI with your Voyage key (`pa-…`): embeddings for search and
/// retrieval, and reranking.
///
/// ```dart
/// final ai = OmniAI(voyageKey: 'pa-…');
/// final v = await ai.embed('How do I reset my password?', model: 'voyage:voyage-3.5');
/// final top = await ai.rerank('How do I reset my password?', faqs, model: 'voyage:rerank-2.5', topN: 3);
/// ```
class VoyageProvider extends OpenAICompatibleProvider {
  VoyageProvider({super.apiKey, super.baseUrl = 'https://api.voyageai.com/v1', super.headers, super.httpClient})
      : super(id: 'voyage', name: 'Voyage AI', supportedTypes: const {ModelType.embedding});

  @override
  String get apiKeyUrl => 'https://dashboard.voyageai.com/organization/api-keys';
  @override
  String get docsUrl => 'https://docs.voyageai.com';
  @override
  String get modelsDevId => 'voyage';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.embedding: 'voyage-3.5'};

  /// The default rerank model.
  static const defaultRerankModel = 'rerank-2.5';

  static const embeddingModels = ['voyage-3.5', 'voyage-3.5-lite', 'voyage-3-large', 'voyage-code-3', 'voyage-finance-2', 'voyage-law-2'];
  static const rerankModels = ['rerank-2.5', 'rerank-2.5-lite'];

  @override
  RerankModel rerankModel(String modelId) =>
      HttpRerankModel(provider: id, modelId: modelId, net: net, url: Uri.parse('$baseUrl/rerank'), headers: authHeaders);

  /// Voyage has no model list.
  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final m in embeddingModels)
          ModelInfo(provider: id, modelId: m, name: m, lab: 'voyage', types: const {ModelType.embedding}),
        for (final m in rerankModels) ModelInfo(provider: id, modelId: m, name: m, lab: 'voyage', types: const {}, tags: const ['rerank']),
      ];

  /// Embeds one word to check the key.
  @override
  Future<String?> verify() async {
    try {
      net.json(await net.post(Uri.parse('$baseUrl/embeddings'),
          headers: authHeaders(),
          json: {
            'model': 'voyage-3.5-lite',
            'input': ['hi'],
          },
          timeout: const Duration(seconds: 30)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}
