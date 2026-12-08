import '../catalog/model_info.dart';
import 'dart:convert';

import '../core/cancel.dart';
import '../core/messages.dart';
import '../core/models.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// DeepSeek with your DeepSeek key: `deepseek-chat` and the thinking
/// `deepseek-reasoner`.
///
/// ```dart
/// final ai = OmniAI(deepSeekKey: 'sk-…');
/// await ai.ask('Prove it', model: 'deepseek:deepseek-chat', reasoning: ReasoningEffort.high);
/// ```
///
/// - `reasoning:` picks the model: any effort but `none` on
///   `deepseek-chat` uses `deepseek-reasoner`, and `none` on
///   `deepseek-reasoner` uses `deepseek-chat`.
/// - Thinking streams as [ReasoningDelta]s, and is sent back with tool
///   results, which the reasoner needs between tool calls.
/// - DeepSeek has JSON mode but no schemas: `generateObject` gets JSON mode
///   with the schema added to the instructions.
/// - [balance] reads what is left on the account (`ai.credits('deepseek')`).
class DeepSeekProvider extends OpenAICompatibleProvider {
  DeepSeekProvider({super.apiKey, super.baseUrl = 'https://api.deepseek.com', super.headers, super.httpClient})
      : super(id: 'deepseek', name: 'DeepSeek', supportedTypes: const {ModelType.text});

  @override
  String get apiKeyUrl => 'https://platform.deepseek.com/api_keys';
  @override
  String get docsUrl => 'https://api-docs.deepseek.com';
  @override
  String get modelsDevId => 'deepseek';

  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'deepseek-chat'};

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) => const {};

  /// The model to call for [modelId] at [effort].
  static String modelFor(String modelId, ReasoningEffort? effort) {
    if (effort == null) return modelId;
    if (modelId == 'deepseek-chat' && effort != ReasoningEffort.none) return 'deepseek-reasoner';
    if (modelId == 'deepseek-reasoner' && effort == ReasoningEffort.none) return 'deepseek-chat';
    return modelId;
  }

  @override
  List<Map<String, dynamic>> messagesJson(List<Message> messages, {bool withProviderData = true}) {
    final out = super.messagesJson(messages, withProviderData: withProviderData);
    // Put each assistant turn's thinking back as `reasoning_content`.
    var i = 0;
    for (final m in messages) {
      if (m.role == Role.tool) {
        i += m.toolResults.length;
        continue;
      }
      if (m.role == Role.assistant && m.reasoning.isNotEmpty && i < out.length) out[i]['reasoning_content'] = m.reasoning;
      i++;
    }
    return out;
  }

  @override
  Map<String, dynamic> chatBody(String modelId, LanguageModelRequest r, {required bool stream, bool plain = false}) {
    final body = super.chatBody(modelFor(modelId, r.reasoning), r, stream: stream, plain: plain);
    final rf = r.responseFormat;
    if (rf?.schema != null) {
      body['response_format'] = {'type': 'json_object'};
      final msgs = body['messages'] as List;
      msgs.insert(0, {
        'role': 'system',
        'content': 'Reply with JSON only, matching this JSON schema:\n${jsonEncode(rf!.schema)}',
      });
    }
    return body;
  }

  /// The account balance: `{balance, currency, is_available}`.
  Future<Map<String, dynamic>> balance({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/user/balance'), headers: authHeaders(), cancelToken: cancelToken)) as Map;
    final infos = (j['balance_infos'] as List? ?? const []).whereType<Map>().toList();
    final usd = infos.where((b) => b['currency'] == 'USD').firstOrNull ?? infos.firstOrNull;
    return {
      'balance': usd?['total_balance'],
      'currency': usd?['currency'],
      'is_available': j['is_available'],
      'source': 'account',
    };
  }
}
