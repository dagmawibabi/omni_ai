/// Tokens (and, when the provider says, dollars) a call used.
class Usage {
  const Usage({
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.reasoningTokens = 0,
    this.cachedInputTokens = 0,
    this.cost,
  });

  /// Reads OpenAI, Gemini and Addis usage objects alike.
  factory Usage.fromJson(Object? j) {
    if (j is! Map) return const Usage();
    int n(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;
    final promptDetails = j['prompt_tokens_details'];
    final completionDetails = j['completion_tokens_details'];
    return Usage(
      inputTokens:
          n(j['prompt_tokens'] ?? j['input_tokens'] ?? j['promptTokenCount'] ?? j['prompt_token_count'] ?? j['total_input_tokens']),
      outputTokens: n(j['completion_tokens'] ??
          j['output_tokens'] ??
          j['candidatesTokenCount'] ??
          j['candidates_token_count'] ??
          j['total_output_tokens']),
      reasoningTokens: n((completionDetails is Map ? completionDetails['reasoning_tokens'] : null) ??
          j['thoughtsTokenCount'] ??
          j['total_thought_tokens']),
      cachedInputTokens: n((promptDetails is Map ? promptDetails['cached_tokens'] : null) ??
          j['cache_read_input_tokens'] ??
          j['cachedContentTokenCount'] ??
          j['total_cached_tokens']),
      cost: j['cost'] is num ? (j['cost'] as num).toDouble() : double.tryParse('${j['cost'] ?? ''}'),
    );
  }

  final int inputTokens;
  final int outputTokens;
  final int reasoningTokens;
  final int cachedInputTokens;

  /// USD, when the provider reports it (OpenRouter, Vercel AI Gateway).
  final double? cost;

  int get totalTokens => inputTokens + outputTokens;

  Usage operator +(Usage o) => Usage(
        inputTokens: inputTokens + o.inputTokens,
        outputTokens: outputTokens + o.outputTokens,
        reasoningTokens: reasoningTokens + o.reasoningTokens,
        cachedInputTokens: cachedInputTokens + o.cachedInputTokens,
        cost: cost == null && o.cost == null ? null : (cost ?? 0) + (o.cost ?? 0),
      );

  Map<String, dynamic> toJson() => {
        'inputTokens': inputTokens,
        'outputTokens': outputTokens,
        'reasoningTokens': reasoningTokens,
        'cachedInputTokens': cachedInputTokens,
        if (cost != null) 'cost': cost,
      };

  @override
  String toString() => 'Usage(in: $inputTokens, out: $outputTokens${cost == null ? '' : ', \$$cost'})';
}

/// Why a model stopped.
enum FinishReason {
  stop,
  length,
  toolCalls,
  contentFilter,
  error,
  other,
  unknown;

  static FinishReason parse(String? s) => switch (s?.toLowerCase()) {
        null => unknown,
        'stop' || 'end_turn' || 'stop_sequence' || 'finish_reason_stop' || 'completed' => stop,
        'length' || 'max_tokens' || 'max_output_tokens' || 'model_context_window_exceeded' || 'incomplete' => length,
        'tool_calls' || 'function_call' || 'tool_use' || 'requires_action' => toolCalls,
        'content_filter' || 'safety' || 'recitation' || 'blocklist' || 'prohibited_content' || 'spii' || 'refusal' => contentFilter,
        'error' || 'failed' => error,
        _ => other,
      };
}

/// How hard a reasoning model should think.
enum ReasoningEffort { none, minimal, low, medium, high, xhigh }

/// Money left on a provider account, from `OmniAI.credits`. Amounts are
/// in US dollars; any may be null when the provider doesn't say.
class ProviderCredits {
  const ProviderCredits(
      {required this.provider, this.balance, this.used, this.total, this.limit, this.source = 'account', this.raw = const {}});

  /// Reads Vercel AI Gateway's `{balance, total_used}` or OpenRouter's
  /// `credits()` map.
  factory ProviderCredits.fromJson(String provider, Map j) {
    double? n(Object? v) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}');
    final total = n(j['total_credits']);
    final used = n(j['total_used'] ?? j['total_usage'] ?? j['usage']);
    final limit = n(j['limit']);
    final balance = n(j['balance']) ?? n(j['limit_remaining']) ?? (total != null && used != null ? total - used : null);
    return ProviderCredits(
      provider: provider,
      balance: balance,
      used: used,
      total: total,
      limit: limit,
      source: '${j['source'] ?? 'account'}',
      raw: Map<String, dynamic>.from(j),
    );
  }

  /// Which provider, e.g. `gateway`, `openrouter`.
  final String provider;

  /// What is left to spend.
  final double? balance;

  /// What has been spent.
  final double? used;

  /// Everything bought (OpenRouter).
  final double? total;

  /// The key's spending limit, when [source] is `key`.
  final double? limit;

  /// `account` (the whole account's credits) or `key` (only this key's
  /// limit, when the key may not read account credits).
  final String source;

  /// The provider's answer as is.
  final Map<String, dynamic> raw;

  Map<String, dynamic> toJson() => {
        'provider': provider,
        if (balance != null) 'balance': balance,
        if (used != null) 'used': used,
        if (total != null) 'total': total,
        if (limit != null) 'limit': limit,
        'source': source,
      };

  @override
  String toString() => balance == null ? '$provider: unknown balance' : '$provider: \$${balance!.toStringAsFixed(2)} left';
}
