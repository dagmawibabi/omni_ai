import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// xAI's Grok models with your xAI key (`xai-…`): chat, tools, vision,
/// reasoning and image generation.
///
/// ```dart
/// final ai = OmniAI(xaiKey: 'xai-…');
/// await ai.ask('Hi', model: 'xai:grok-4');
/// ```
///
/// Grok 4 always reasons and refuses `reasoning_effort`; Grok 3 Mini takes
/// `low` or `high`, which `reasoning:` is mapped to. Reasoning text streams
/// as [ReasoningDelta]s where the model shares it.
class XaiProvider extends OpenAICompatibleProvider {
  XaiProvider({super.apiKey, super.baseUrl = 'https://api.x.ai/v1', super.headers, super.httpClient})
      : super(id: 'xai', name: 'xAI', supportedTypes: const {ModelType.text, ModelType.image});

  @override
  String get apiKeyUrl => 'https://console.x.ai';
  @override
  String get docsUrl => 'https://docs.x.ai';
  @override
  String get modelsDevId => 'xai';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'grok-4', ModelType.image: 'grok-2-image'};

  /// Whether [modelId] takes `reasoning_effort` (Grok 3 Mini).
  static bool takesEffort(String modelId) => modelId.contains('grok-3-mini');

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null || !takesEffort(modelId)) return const {};
    return {
      'reasoning_effort': switch (effort) {
        ReasoningEffort.none || ReasoningEffort.minimal || ReasoningEffort.low => 'low',
        _ => 'high',
      },
    };
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final all = await super.listModels(cancelToken: cancelToken);
    return [
      for (final m in all)
        ModelInfo(
          provider: id,
          modelId: m.modelId,
          name: m.modelId,
          lab: 'xai',
          types: m.modelId.contains('image') ? const {ModelType.image} : const {ModelType.text},
          reasoning: !m.modelId.contains('image') && !m.modelId.contains('non-reasoning'),
          toolCall: !m.modelId.contains('image'),
          structuredOutput: !m.modelId.contains('image'),
        ),
    ];
  }
}
