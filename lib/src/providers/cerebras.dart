import '../catalog/model_info.dart';
import '../core/usage.dart';
import 'groq.dart';
import 'openai_compatible.dart';

/// Cerebras: very fast inference of open models (GPT-OSS, Llama, Qwen…)
/// with your Cerebras key (`csk-…`).
///
/// ```dart
/// final ai = OmniAI(cerebrasKey: 'csk-…');
/// await ai.ask('Hi', model: 'cerebras:gpt-oss-120b');
/// ```
class CerebrasProvider extends OpenAICompatibleProvider {
  CerebrasProvider({super.apiKey, super.baseUrl = 'https://api.cerebras.ai/v1', super.headers, super.httpClient})
      : super(id: 'cerebras', name: 'Cerebras', supportedTypes: const {ModelType.text});

  @override
  String get apiKeyUrl => 'https://cloud.cerebras.ai';
  @override
  String get docsUrl => 'https://inference-docs.cerebras.ai';
  @override
  String get modelsDevId => 'cerebras';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'gpt-oss-120b'};

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null || !modelId.contains('gpt-oss')) return const {};
    return {'reasoning_effort': GroqProvider.effortFor(modelId, effort)};
  }

  @override
  bool thinksInTags(String modelId) => RegExp(r'qwen-?3|qwq|deepseek-r1').hasMatch(modelId.toLowerCase());
}
