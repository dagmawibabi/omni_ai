import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// Perplexity's Sonar models: answers grounded in a live web search, with
/// the pages they used as [SourceOutput]s. Your key is `pplx-…`.
///
/// ```dart
/// final ai = OmniAI(perplexityKey: 'pplx-…');
/// final r = await ai.generateText(model: 'perplexity:sonar-pro', prompt: 'What happened in AI this week?');
/// print(r.text);
/// for (final s in r.sources) print(s.url);
/// ```
///
/// Search options go in `providerOptions`, e.g.
/// `{'search_recency_filter': 'week', 'search_domain_filter': ['arxiv.org']}`.
/// The reasoning models' `<think>` text becomes [ReasoningDelta]s.
class PerplexityProvider extends OpenAICompatibleProvider {
  PerplexityProvider({super.apiKey, super.baseUrl = 'https://api.perplexity.ai', super.headers, super.httpClient})
      : super(id: 'perplexity', name: 'Perplexity', supportedTypes: const {ModelType.text});

  static const models = ['sonar', 'sonar-pro', 'sonar-reasoning', 'sonar-reasoning-pro', 'sonar-deep-research'];

  @override
  String get apiKeyUrl => 'https://www.perplexity.ai/account/api/keys';
  @override
  String get docsUrl => 'https://docs.perplexity.ai';
  @override
  String get modelsDevId => 'perplexity';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'sonar'};

  @override
  bool thinksInTags(String modelId) => modelId.contains('reasoning') || modelId.contains('deep-research');

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (effort == null || !modelId.contains('deep-research')) return const {};
    return {
      'reasoning_effort': switch (effort) {
        ReasoningEffort.none || ReasoningEffort.minimal || ReasoningEffort.low => 'low',
        ReasoningEffort.medium => 'medium',
        _ => 'high',
      },
    };
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final m in models)
          ModelInfo(
            provider: id,
            modelId: m,
            name: m,
            lab: 'perplexity',
            reasoning: thinksInTags(m),
            structuredOutput: true,
            tags: const ['web search'],
          ),
      ];

  /// Perplexity has no model list; a one-token answer checks the key.
  @override
  Future<String?> verify() async {
    try {
      net.json(await net.post(Uri.parse(chatUrl),
          headers: authHeaders(),
          json: {
            'model': 'sonar',
            'messages': [
              {'role': 'user', 'content': 'Hi'},
            ],
            'max_tokens': 1,
          },
          timeout: const Duration(seconds: 30)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}
