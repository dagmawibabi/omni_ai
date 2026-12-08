import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/models.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';
import 'rerank.dart';

/// Together AI: 200+ open models for chat, images (FLUX), embeddings,
/// reranking, speech and transcription, with your Together key.
///
/// ```dart
/// final ai = OmniAI(togetherKey: '…');
/// await ai.ask('Hi', model: 'together:meta-llama/Llama-3.3-70B-Instruct-Turbo');
/// final img = await ai.generateImage('A lighthouse at dawn', model: 'together:black-forest-labs/FLUX.1-schnell');
/// final best = await ai.rerank('capital of Ethiopia', docs, model: 'together:Salesforce/Llama-Rank-V1');
/// ```
class TogetherProvider extends OpenAICompatibleProvider {
  TogetherProvider({super.apiKey, super.baseUrl = 'https://api.together.xyz/v1', super.headers, super.httpClient})
      : super(
          id: 'together',
          name: 'Together AI',
          supportedTypes: const {ModelType.text, ModelType.image, ModelType.embedding, ModelType.speech, ModelType.transcription},
        );

  @override
  String get apiKeyUrl => 'https://api.together.ai/settings/api-keys';
  @override
  String get docsUrl => 'https://docs.together.ai';
  @override
  String get modelsDevId => 'togetherai';

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'meta-llama/Llama-3.3-70B-Instruct-Turbo',
        ModelType.image: 'black-forest-labs/FLUX.1-schnell',
        ModelType.embedding: 'intfloat/multilingual-e5-large-instruct',
        ModelType.speech: 'cartesia/sonic-2',
        ModelType.transcription: 'openai/whisper-large-v3',
      };

  @override
  bool thinksInTags(String modelId) => RegExp(r'deepseek-r1|qwq|qwen3').hasMatch(modelId.toLowerCase());

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null || !modelId.contains('gpt-oss')) return const {};
    return {
      'reasoning_effort': switch (effort) {
        ReasoningEffort.none || ReasoningEffort.minimal || ReasoningEffort.low => 'low',
        ReasoningEffort.medium => 'medium',
        _ => 'high',
      },
    };
  }

  @override
  RerankModel rerankModel(String modelId) =>
      HttpRerankModel(provider: id, modelId: modelId, net: net, url: Uri.parse('$baseUrl/rerank'), headers: authHeaders);

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/models'), headers: authHeaders(), cancelToken: cancelToken));
    final out = <ModelInfo>[];
    for (final m in ((j is Map ? j['data'] : j) as List? ?? const []).whereType<Map>()) {
      final mid = '${m['id'] ?? ''}';
      if (mid.isEmpty) continue;
      final types = switch ('${m['type']}') {
        'chat' || 'language' || 'code' => const {ModelType.text},
        'image' => const {ModelType.image},
        'embedding' => const {ModelType.embedding},
        'audio' => const {ModelType.speech},
        'transcribe' => const {ModelType.transcription},
        _ => const <ModelType>{},
      };
      if (types.isEmpty && m['type'] != 'rerank') continue;
      final price = (m['pricing'] as Map?) ?? const {};
      double? perToken(Object? v) => v is num && v > 0 ? v / 1e6 : null;
      out.add(ModelInfo(
        provider: id,
        modelId: mid,
        name: '${m['display_name'] ?? mid}',
        lab: (m['organization'] as String?)?.toLowerCase(),
        types: types,
        contextWindow: (m['context_length'] as num?)?.toInt(),
        inputPrice: perToken(price['input']),
        outputPrice: perToken(price['output']),
        openWeights: true,
        toolCall: types.contains(ModelType.text),
        reasoning: thinksInTags(mid) || mid.contains('gpt-oss'),
        tags: [if (m['type'] == 'rerank') 'rerank'],
      ));
    }
    return out;
  }
}
