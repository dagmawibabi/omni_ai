import '../catalog/model_info.dart';
import '../core/models.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// Fireworks AI: open models (DeepSeek, Qwen, Llama, GPT-OSS, Kimi…) and
/// embeddings with your Fireworks key (`fw_…`).
///
/// ```dart
/// final ai = OmniAI(fireworksKey: 'fw_…');
/// await ai.ask('Hi', model: 'fireworks:accounts/fireworks/models/gpt-oss-120b');
/// ```
///
/// Short ids work too: `fireworks:gpt-oss-120b` becomes
/// `accounts/fireworks/models/gpt-oss-120b`.
class FireworksProvider extends OpenAICompatibleProvider {
  FireworksProvider({super.apiKey, super.baseUrl = 'https://api.fireworks.ai/inference/v1', super.headers, super.httpClient})
      : super(id: 'fireworks', name: 'Fireworks AI', supportedTypes: const {ModelType.text, ModelType.embedding});

  @override
  String get apiKeyUrl => 'https://app.fireworks.ai/settings/users/api-keys';
  @override
  String get docsUrl => 'https://docs.fireworks.ai';
  @override
  String get modelsDevId => 'fireworks-ai';

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'accounts/fireworks/models/gpt-oss-120b',
        ModelType.embedding: 'nomic-ai/nomic-embed-text-v1.5',
      };

  /// The full id Fireworks wants for [modelId].
  static String fullId(String modelId) => modelId.contains('/') ? modelId : 'accounts/fireworks/models/$modelId';

  @override
  LanguageModel languageModel(String modelId) => OpenAIChatModel(this, fullId(modelId));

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

  @override
  bool thinksInTags(String modelId) => RegExp(r'deepseek-r1|qwq|qwen3').hasMatch(modelId.toLowerCase());
}
