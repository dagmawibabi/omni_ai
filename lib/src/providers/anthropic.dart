import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show MediaType;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/jobs.dart';
import '../core/media.dart';
import '../core/messages.dart';
import '../core/models.dart';
import '../core/stream_parts.dart';
import '../core/tools.dart';
import '../core/usage.dart';
import 'openai_compatible.dart' show parseToolArgs;
import 'provider.dart';

/// Anthropic's Claude models through their own Messages API, with your
/// Anthropic API key (`sk-ant-…`).
///
/// ```dart
/// final ai = OmniAI(anthropicKey: 'sk-ant-…');
/// await ai.ask('Hi!', model: 'anthropic:claude-opus-5-5');
/// ```
///
/// What it does beyond plain chat:
/// - **Thinking**: `reasoning:` turns into adaptive thinking and an effort
///   level on current models, or a thinking budget on older ones, with
///   readable thinking summaries streamed as [ReasoningDelta]s. Each
///   model's rules (thinking that can't be turned off, forced tool use
///   that isn't allowed) are handled for you.
/// - **Prompt caching** on by default: repeated history is billed at the
///   cache price ([promptCaching]).
/// - **Images, PDFs and text files** in messages.
/// - **Built-in tools** run by Anthropic: web search, web fetch and code
///   execution (see [AnthropicOptions]). Web sources stream as
///   [SourceOutput]s.
/// - **Structured output** for `generateObject`.
/// - **Refusal fallbacks** on the models that may decline a request
///   ([refusalFallback]).
/// - Thinking blocks and server-tool results go back to the model exactly
///   as it wrote them, as the API requires.
/// - [countTokens] and a model list with context and output limits.
class AnthropicProvider extends AiProvider implements HasApiKey {
  AnthropicProvider({
    this.apiKey,
    this.baseUrl = defaultBaseUrl,
    this.apiVersion = defaultApiVersion,
    this.headers = const {},
    this.betas = const [],
    this.promptCaching = true,
    this.refusalFallback = true,
    this.thinkingDisplay = 'summarized',
    http.Client? httpClient,
  }) : net = AiHttp(provider: 'Anthropic', client: httpClient);

  static const defaultBaseUrl = 'https://api.anthropic.com/v1';

  /// The `anthropic-version` header. From `2026-10-21` on, the API refuses
  /// `temperature`, `top_p` and `top_k`, so they are only sent with an
  /// older version.
  static const defaultApiVersion = '2026-10-21';

  @override
  String? apiKey;

  /// e.g. `https://api.anthropic.com/v1` (no trailing slash).
  String baseUrl;
  String apiVersion;

  /// Sent with every request.
  final Map<String, String> headers;

  /// `anthropic-beta` features to turn on for every request.
  final List<String> betas;

  /// Marks the conversation for caching, so the next turn reads the
  /// repeated part at the cache price. Override per call with
  /// `AnthropicOptions(cache: false)`.
  bool promptCaching;

  /// On models whose safety classifiers may decline a request (Claude
  /// Fable 5.1+, Opus 5+, Sonnet 5.5+), asks the API to answer with a
  /// fallback model instead of stopping (`fallbacks: "default"`).
  bool refusalFallback;

  /// How thinking shows: `summarized` (readable summaries, the default
  /// here), `omitted` (nothing; a pause before the answer) or null to leave
  /// the model's default.
  String? thinkingDisplay;

  final AiHttp net;

  @override
  String get id => 'anthropic';
  @override
  String get name => 'Anthropic';
  @override
  Set<ModelType> get capabilities => const {ModelType.text};
  @override
  String get apiKeyUrl => 'https://platform.claude.com/settings/keys';
  @override
  String get docsUrl => 'https://platform.claude.com/docs';
  @override
  String get modelsDevId => 'anthropic';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.text: 'claude-opus-5-5'};

  @override
  LanguageModel languageModel(String modelId) => AnthropicChatModel(this, modelId);

  /// The `anthropic-beta` flag for the Files API.
  static const filesBeta = 'files-api-2025-04-14';

  /// Upload files once and send them by id (`FilePart.uploaded`).
  late final AnthropicFiles files = AnthropicFiles(this);

  /// Message Batches: many requests at half price, answered within a day.
  late final AnthropicBatches batches = AnthropicBatches(this);

  /// Headers for a request, with [extraBetas] added to [betas].
  Map<String, String> authHeaders({Iterable<String> extraBetas = const []}) {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    final beta = {...betas, ...extraBetas};
    return {
      'x-api-key': key,
      'anthropic-version': apiVersion,
      if (beta.isNotEmpty) 'anthropic-beta': beta.join(','),
      // Browsers need this for the API to answer a page directly.
      if (kIsWeb) 'anthropic-dangerous-direct-browser-access': 'true',
      ...headers,
    };
  }

  /// Whether this API version still takes `temperature`, `top_p`, `top_k`.
  bool get acceptsSampling => apiVersion.compareTo('2026-10-21') < 0;

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final out = <ModelInfo>[];
    String? after;
    for (var page = 0; page < 20; page++) {
      final url = Uri.parse('$baseUrl/models').replace(queryParameters: {'limit': '1000', if (after != null) 'after_id': after});
      final j = net.json(await net.get(url, headers: authHeaders(), cancelToken: cancelToken));
      if (j is! Map) break;
      for (final m in (j['data'] as List? ?? const []).whereType<Map>()) {
        if (m['id'] == null) continue;
        out.add(modelInfo(m));
      }
      if (j['has_more'] != true || j['last_id'] == null) break;
      after = '${j['last_id']}';
    }
    return out;
  }

  /// A [ModelInfo] from one entry of `GET /v1/models`.
  ModelInfo modelInfo(Map m) {
    final id = '${m['id']}';
    final caps = (m['capabilities'] as Map?) ?? const {};
    bool on(List<String> path, {bool fallback = false}) {
      Object? node = caps;
      for (final k in path) {
        if (node is! Map) return fallback;
        node = node[k];
      }
      return node is Map ? node['supported'] == true : fallback;
    }

    final traits = ClaudeModelTraits.of(id);
    final images = on(['image_input'], fallback: true);
    final created = m['created_at'] as String?;
    return ModelInfo(
      provider: this.id,
      modelId: id,
      name: '${m['display_name'] ?? id}',
      lab: 'anthropic',
      family: traits.family.isEmpty ? null : traits.family,
      contextWindow: (m['max_input_tokens'] as num?)?.toInt(),
      maxOutput: (m['max_tokens'] as num?)?.toInt(),
      inputModalities: [
        'text',
        if (images) 'image',
        if (on(['pdf_input'], fallback: images)) 'pdf',
      ],
      attachment: images,
      reasoning: on(['thinking'], fallback: true),
      toolCall: true,
      structuredOutput: on(['structured_outputs']),
      temperature: acceptsSampling,
      releaseDate: created != null && created.length >= 10 ? created.substring(0, 10) : created,
      extra: {if (caps.isNotEmpty) 'capabilities': caps},
    );
  }

  @override
  Future<String?> verify() async {
    try {
      final url = Uri.parse('$baseUrl/models').replace(queryParameters: {'limit': '1'});
      net.json(await net.get(url, headers: authHeaders()));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }

  /// How many input tokens [request] would use on [modelId], from
  /// `/v1/messages/count_tokens` (free, and not billed as a request).
  Future<int> countTokens(String modelId, LanguageModelRequest request, {CancelToken? cancelToken}) async {
    final built = buildBody(modelId, request, stream: false);
    final body = Map<String, dynamic>.of(built.body)
      ..remove('max_tokens')
      ..remove('stream')
      ..remove('cache_control')
      ..remove('fallbacks')
      ..remove('stop_sequences')
      ..remove('temperature')
      ..remove('top_p')
      ..remove('top_k');
    final j = net.json(await net.post(
      Uri.parse('$baseUrl/messages/count_tokens'),
      headers: authHeaders(extraBetas: built.betas.where((b) => !b.startsWith('server-side-fallback'))),
      json: body,
      cancelToken: cancelToken,
    ));
    return ((j is Map ? j['input_tokens'] : null) as num?)?.toInt() ?? 0;
  }

  // ------------------------------------------------------------ requests

  /// The Messages API body for [request], and the betas it needs. [plain]
  /// leaves out the optional extras (fallbacks, thinking display, the
  /// output schema, the cache mark), for a retry after the API refused one.
  ({Map<String, dynamic> body, Set<String> betas}) buildBody(
    String modelId,
    LanguageModelRequest r, {
    required bool stream,
    bool plain = false,
    List<Map<String, dynamic>> continuation = const [],
  }) {
    final t = ClaudeModelTraits.of(modelId);
    final options = AnthropicOptions.from(r.providerOptions);
    final rest = Map<String, dynamic>.of(r.providerOptions)..remove(AnthropicOptions.key);
    final usedBetas = <String>{...options.betas};
    if (r.messages.any((m) => m.files.any((f) => f.fileId != null))) usedBetas.add(filesBeta);
    final system = <String>[];
    final messages = messagesJson(r.messages, t, system);
    if (continuation.isNotEmpty) messages.add({'role': 'assistant', 'content': continuation});

    // Tool choice: some models take only `auto` and `none`, and forced
    // tool use doesn't mix with thinking.
    var choice = r.toolChoice;
    final forced = choice != null && (choice.kind == 'required' || choice.kind == 'tool');
    var dropThinking = false;
    if (forced && r.tools.isNotEmpty) {
      if (t.forbidsForcedTools || t.alwaysThinks || t.betweenToolsOnly) {
        system.add(choice.kind == 'tool'
            ? 'Call the `${choice.toolName}` tool in this reply.'
            : 'Call one of your tools in this reply; do not answer without one.');
        choice = ToolChoice.auto;
      } else {
        dropThinking = true;
      }
    }

    // Thinking and effort.
    Map<String, dynamic>? thinking;
    String? effort = options.effort;
    final e = r.reasoning;
    var maxTokens = r.maxOutputTokens ?? t.defaultMaxTokens;
    final display = plain ? null : (options.thinkingDisplay ?? thinkingDisplay);
    if (dropThinking) {
      thinking = t.thinksByDefault ? const {'type': 'disabled'} : null;
      effort = null;
    } else if (t.budgetThinking) {
      if (e != null && e != ReasoningEffort.none) {
        final budget = switch (e) {
          ReasoningEffort.minimal => 1024,
          ReasoningEffort.low => 2048,
          ReasoningEffort.medium => 8192,
          ReasoningEffort.high => 16384,
          _ => 32000,
        };
        if (maxTokens <= budget) maxTokens = budget + 4096;
        thinking = {'type': 'enabled', 'budget_tokens': budget};
      }
      effort = t.family == 'opus' && t.version >= 4.5 ? effort : null;
    } else if (e == ReasoningEffort.none) {
      if (t.alwaysThinks) {
        effort ??= 'low';
      } else if (t.betweenToolsOnly) {
        thinking = const {'type': 'between_tools'};
        if (effort == 'xhigh' || effort == 'max') effort = 'high';
      } else {
        thinking = const {'type': 'disabled'};
        if (effort == 'xhigh' || effort == 'max') effort = 'high';
      }
    } else {
      if (e != null || t.thinksByDefault) {
        thinking = {
          'type': 'adaptive',
          if (display != null && (t.thinksByDefault || t.version >= 4.7)) 'display': display,
        };
      }
      if (e != null && t.supportsEffort) {
        effort ??= switch (e) {
          ReasoningEffort.minimal || ReasoningEffort.low => 'low',
          ReasoningEffort.medium => 'medium',
          ReasoningEffort.high => 'high',
          ReasoningEffort.xhigh => t.supportsXhigh ? 'xhigh' : 'high',
          ReasoningEffort.none => 'low',
        };
      }
    }
    if (!t.supportsEffort) effort = null;

    // JSON output.
    final rf = r.responseFormat;
    Map<String, dynamic>? format;
    if (rf != null) {
      if (rf.schema != null && !plain) {
        format = {'type': 'json_schema', 'schema': rf.schema};
      } else {
        system.add(rf.schema == null
            ? 'Reply with one JSON object only: no prose, no code fences.'
            : 'Reply with one JSON object only, no prose or code fences, matching this JSON Schema:\n${jsonEncode(rf.schema)}');
      }
    }

    // Tools: yours, then Anthropic's own.
    final tools = <Map<String, dynamic>>[
      for (final tool in r.tools)
        {
          'name': tool.name,
          'description': tool.description,
          'input_schema': tool.parameters,
        },
      ...options.serverTools(t),
    ];

    final fallbacks = !plain && (options.fallbacks ?? (refusalFallback && t.serverFallbacks));
    if (fallbacks) usedBetas.add('server-side-fallback-2026-07-01');
    final cache = !plain && (options.cache ?? promptCaching);
    final thinkingOn = thinking != null && thinking['type'] != 'disabled';
    final sampling = acceptsSampling && !thinkingOn;

    final body = <String, dynamic>{
      'model': modelId,
      'max_tokens': maxTokens,
      if (system.isNotEmpty) 'system': system.join('\n\n'),
      'messages': messages,
      if (tools.isNotEmpty) 'tools': tools,
      if (tools.isNotEmpty && choice != null)
        'tool_choice': switch (choice.kind) {
          'required' => {'type': 'any'},
          'tool' => {'type': 'tool', 'name': choice.toolName},
          'none' => {'type': 'none'},
          _ => {'type': 'auto'},
        },
      if (thinking != null) 'thinking': thinking,
      if (effort != null || format != null)
        'output_config': {
          if (effort != null) 'effort': effort,
          if (format != null) 'format': format,
        },
      if (r.stopSequences != null && r.stopSequences!.isNotEmpty) 'stop_sequences': r.stopSequences,
      if (sampling && r.temperature != null) 'temperature': r.temperature,
      if (sampling && r.topP != null) 'top_p': r.topP,
      if (sampling && r.topK != null) 'top_k': r.topK,
      if (cache) 'cache_control': {'type': 'ephemeral', if (options.cacheTtl != null) 'ttl': options.cacheTtl},
      if (fallbacks) 'fallbacks': 'default',
      if (options.container != null) 'container': options.container,
      if (stream) 'stream': true,
    };
    return (body: deepMerge(deepMerge(body, options.extra), rest), betas: usedBetas);
  }

  /// [messages] as Messages API turns. Leading system messages (and any the
  /// model can't take mid-conversation) are added to [system].
  List<Map<String, dynamic>> messagesJson(List<Message> messages, ClaudeModelTraits t, List<String> system) {
    final out = <Map<String, dynamic>>[];
    void add(String role, List<Map<String, dynamic>> blocks) {
      if (blocks.isEmpty) return;
      if (out.isNotEmpty && out.last['role'] == role && role != 'system') {
        (out.last['content'] as List).addAll(blocks);
      } else {
        out.add({'role': role, 'content': blocks});
      }
    }

    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      switch (m.role) {
        case Role.system:
          final text = m.text.trim();
          if (text.isEmpty) continue;
          final next = i + 1 < messages.length ? messages[i + 1].role : null;
          final placeable = out.isNotEmpty && out.last['role'] == 'user' && (next == null || next == Role.assistant);
          if (t.midConversationSystem && placeable) {
            out.add({'role': 'system', 'content': text});
          } else {
            system.add(text);
          }
        case Role.user:
          add('user', [
            for (final p in m.parts)
              if (p is TextPart && p.text.isNotEmpty) {'type': 'text', 'text': p.text} else if (p is FilePart) fileJson(p),
          ]);
        case Role.tool:
          add('user', [
            for (final r in m.toolResults)
              {
                'type': 'tool_result',
                'tool_use_id': r.toolCallId,
                'content': r.outputText.isEmpty ? '(no output)' : r.outputText,
                if (r.isError) 'is_error': true,
              },
          ]);
        case Role.assistant:
          add('assistant', assistantBlocks(m));
      }
    }
    return out;
  }

  /// An assistant turn's blocks: exactly as the model wrote them when this
  /// provider made the turn (thinking signatures, server-tool results and
  /// fallback markers must go back unchanged), rebuilt from its parts
  /// otherwise.
  List<Map<String, dynamic>> assistantBlocks(Message m) {
    final raw = (m.providerData?['anthropic'] as Map?)?['content'];
    final calls = m.toolCalls;
    if (raw is List && raw.isNotEmpty) {
      final rawIds = {
        for (final b in raw.whereType<Map>())
          if (b['type'] == 'tool_use') '${b['id']}',
      };
      if (rawIds.length == calls.length && calls.every((c) => rawIds.contains(c.id))) {
        return [for (final b in raw.whereType<Map>()) Map<String, dynamic>.from(b)];
      }
    }
    return [
      for (final p in m.parts.whereType<ReasoningPart>())
        if (p.providerData?['signature'] is String) {'type': 'thinking', 'thinking': p.text, 'signature': p.providerData!['signature']},
      if (m.text.isNotEmpty) {'type': 'text', 'text': m.text},
      for (final c in calls) {'type': 'tool_use', 'id': c.id, 'name': c.name, 'input': c.input},
    ];
  }

  /// A file as an image or document block.
  Map<String, dynamic> fileJson(FilePart p) {
    if (p.fileId != null) {
      return {
        'type': p.isImage ? 'image' : 'document',
        'source': {'type': 'file', 'file_id': p.fileId},
      };
    }
    if (p.isImage) {
      if (p.bytes != null) {
        final type = p.mediaType == 'image/*' ? sniffMediaType(p.bytes!, fallback: 'image/png') : p.mediaType;
        return {
          'type': 'image',
          'source': {'type': 'base64', 'media_type': type, 'data': p.base64},
        };
      }
      return {
        'type': 'image',
        'source': {'type': 'url', 'url': '${p.url}'},
      };
    }
    if (p.isPdf) {
      return {
        'type': 'document',
        'source':
            p.bytes != null ? {'type': 'base64', 'media_type': 'application/pdf', 'data': p.base64} : {'type': 'url', 'url': '${p.url}'},
        if (p.filename != null) 'title': p.filename,
      };
    }
    final textual = p.mediaType.startsWith('text/') ||
        const {'application/json', 'application/xml', 'application/x-yaml', 'application/yaml', 'application/csv'}.contains(p.mediaType);
    if (textual && p.bytes != null) {
      return {
        'type': 'document',
        'source': {'type': 'text', 'media_type': 'text/plain', 'data': utf8.decode(p.bytes!, allowMalformed: true)},
        if (p.filename != null) 'title': p.filename,
      };
    }
    throw UnsupportedFeatureException(
      p.isAudio
          ? 'Claude can\'t listen to audio. Transcribe it first (ai.transcribe) and send the text.'
          : 'Claude can\'t read ${p.mediaType} files. Send images, PDFs or text.',
      provider: id,
    );
  }
}

/// What a Claude model id says about the API rules for it: how thinking
/// is set, whether forced tool use is allowed, which built-in tool
/// versions it takes, its usual output limit.
class ClaudeModelTraits {
  const ClaudeModelTraits(this.family, this.version);

  /// Reads `claude-opus-5-5`, `claude-sonnet-4-20250514`,
  /// `claude-3-7-sonnet-latest`, `claude-fable-5-2`. Ids it can't read are
  /// taken as a model newer than any here.
  factory ClaudeModelTraits.of(String modelId) {
    final id = modelId.toLowerCase().split('/').last.replaceFirst(RegExp(r'^(anthropic\.|us\.anthropic\.|eu\.anthropic\.)'), '');
    final modern = RegExp(r'claude-(opus|sonnet|haiku|fable|mythos)-(\d+)(?:[-.](\d{1,2}))?(?=$|[-@:])').firstMatch(id);
    if (modern != null) {
      return ClaudeModelTraits(modern[1]!, double.parse('${modern[2]}.${modern[3] ?? 0}'));
    }
    final legacy = RegExp(r'claude-(\d+)(?:[-.](\d))?-(opus|sonnet|haiku)').firstMatch(id);
    if (legacy != null) {
      return ClaudeModelTraits(legacy[3]!, double.parse('${legacy[1]}.${legacy[2] ?? 0}'));
    }
    final family = RegExp(r'(opus|sonnet|haiku|fable|mythos)').firstMatch(id)?[1] ?? '';
    return ClaudeModelTraits(family, 99);
  }

  /// `opus`, `sonnet`, `haiku`, `fable`, `mythos`, or empty.
  final String family;

  /// e.g. 5.5 for `claude-opus-5-5`; 99 when unknown.
  final double version;

  bool get isFableTier => family == 'fable' || family == 'mythos';

  /// Thinking is set with `budget_tokens` (models before 4.6).
  bool get budgetThinking => !isFableTier && version < 4.6;

  /// Leaving `thinking` out still thinks (adaptive).
  bool get thinksByDefault => isFableTier || version >= 5;

  /// Thinking can't be turned off; effort is the only control.
  bool get alwaysThinks => isFableTier || (family == 'opus' && version >= 5.5);

  /// Thinking is turned off with `between_tools`, not `disabled`.
  bool get betweenToolsOnly => family == 'sonnet' && version >= 5.5;

  /// Takes `output_config.effort`.
  bool get supportsEffort => isFableTier || version >= 4.6 || (family == 'opus' && version >= 4.5);

  /// Takes the `xhigh` effort level.
  bool get supportsXhigh => isFableTier || version >= 4.7;

  /// `tool_choice` `any` / `tool` is refused.
  bool get forbidsForcedTools =>
      (isFableTier && version >= 5.1) || (family == 'opus' && version >= 5.5) || (family == 'sonnet' && version >= 5.5);

  /// Safety classifiers may decline, and server-side fallbacks are offered.
  bool get serverFallbacks =>
      (isFableTier && version >= 5.1) || (family == 'opus' && version >= 5) || (family == 'sonnet' && version >= 5.5);

  /// Takes the `_20260209` web search and fetch tools.
  bool get dynamicWebTools => isFableTier || version >= 4.6;

  /// Takes `role: system` messages inside the conversation.
  bool get midConversationSystem =>
      isFableTier || (family == 'opus' && version >= 4.8) || ((family == 'sonnet' || family == 'haiku') && version >= 5.5);

  /// A `max_tokens` that fits the model when the call gives none.
  int get defaultMaxTokens {
    if (version < 3.5) return 4096;
    if (version < 4) return 8192;
    if (version < 4.6 && family == 'opus' && version < 4.5) return 32000;
    return 64000;
  }

  @override
  String toString() => 'ClaudeModelTraits($family $version)';
}

/// Claude-only options for a call. Pass as `providerOptions:`; other keys
/// in `providerOptions` are merged into the request body as they are.
///
/// ```dart
/// ai.streamText(
///   model: 'anthropic:claude-opus-5-5',
///   prompt: 'What changed in Flutter this week?',
///   providerOptions: const AnthropicOptions(webSearch: true).toJson(),
/// );
/// ```
class AnthropicOptions {
  const AnthropicOptions({
    this.webSearch = false,
    this.webSearchMaxUses,
    this.allowedDomains,
    this.blockedDomains,
    this.userLocation,
    this.webFetch = false,
    this.codeExecution = false,
    this.cache,
    this.cacheTtl,
    this.fallbacks,
    this.thinkingDisplay,
    this.effort,
    this.container,
    this.tools = const [],
    this.betas = const [],
    this.extra = const {},
  });

  /// The `providerOptions` key these live under.
  static const key = 'anthropic';

  /// Reads them back from `providerOptions`.
  factory AnthropicOptions.from(Map<String, dynamic> providerOptions) {
    final j = providerOptions[key];
    if (j is AnthropicOptions) return j;
    if (j is! Map) return const AnthropicOptions();
    List<String>? strings(Object? v) => v is List ? [for (final s in v) '$s'] : null;
    return AnthropicOptions(
      webSearch: j['webSearch'] == true,
      webSearchMaxUses: (j['webSearchMaxUses'] as num?)?.toInt(),
      allowedDomains: strings(j['allowedDomains']),
      blockedDomains: strings(j['blockedDomains']),
      userLocation: j['userLocation'] is Map ? Map<String, dynamic>.from(j['userLocation'] as Map) : null,
      webFetch: j['webFetch'] == true,
      codeExecution: j['codeExecution'] == true,
      cache: j['cache'] as bool?,
      cacheTtl: j['cacheTtl'] as String?,
      fallbacks: j['fallbacks'] as bool?,
      thinkingDisplay: j['thinkingDisplay'] as String?,
      effort: j['effort'] as String?,
      container: j['container'],
      tools: [for (final t in (j['tools'] as List? ?? const [])) Map<String, dynamic>.from(t as Map)],
      betas: strings(j['betas']) ?? const [],
      extra: j['extra'] is Map ? Map<String, dynamic>.from(j['extra'] as Map) : const {},
    );
  }

  /// Let Claude search the web (Anthropic's `web_search` tool, billed per
  /// search). Results stream as [SourceOutput]s.
  final bool webSearch;
  final int? webSearchMaxUses;

  /// Only search these sites (or never these). Not both.
  final List<String>? allowedDomains;
  final List<String>? blockedDomains;

  /// `{'type': 'approximate', 'city': 'Addis Ababa', 'country': 'ET'}`.
  final Map<String, dynamic>? userLocation;

  /// Let Claude read web pages whose addresses are in the conversation.
  final bool webFetch;

  /// Let Claude run code in Anthropic's sandbox.
  final bool codeExecution;

  /// Override [AnthropicProvider.promptCaching] for this call.
  final bool? cache;

  /// `5m` (default) or `1h`.
  final String? cacheTtl;

  /// Override [AnthropicProvider.refusalFallback] for this call.
  final bool? fallbacks;

  /// Override [AnthropicProvider.thinkingDisplay]: `summarized`, `omitted`
  /// or `updates`.
  final String? thinkingDisplay;

  /// An effort level as the API names it (`low`, `medium`, `high`,
  /// `xhigh`, `max`), instead of the one `reasoning:` maps to.
  final String? effort;

  /// A code execution container id to reuse, or a skills container map.
  final Object? container;

  /// More Anthropic tool definitions, sent as they are (e.g. the memory
  /// tool, an MCP toolset).
  final List<Map<String, dynamic>> tools;

  /// `anthropic-beta` features for this call.
  final List<String> betas;

  /// Merged into the request body.
  final Map<String, dynamic> extra;

  /// The built-in tools these options turn on, in the versions [t] takes.
  List<Map<String, dynamic>> serverTools(ClaudeModelTraits t) {
    final domains = {
      if (allowedDomains != null) 'allowed_domains': allowedDomains,
      if (blockedDomains != null) 'blocked_domains': blockedDomains,
    };
    return [
      if (webSearch)
        {
          'type': t.dynamicWebTools ? 'web_search_20260209' : 'web_search_20250305',
          'name': 'web_search',
          if (webSearchMaxUses != null) 'max_uses': webSearchMaxUses,
          ...domains,
          if (userLocation != null) 'user_location': userLocation,
        },
      if (webFetch) {'type': t.dynamicWebTools ? 'web_fetch_20260209' : 'web_fetch_20250910', 'name': 'web_fetch', ...domains},
      // The dynamic web tools run code themselves; a second sandbox
      // confuses the model.
      if (codeExecution && !(t.dynamicWebTools && (webSearch || webFetch))) {'type': 'code_execution_20260521', 'name': 'code_execution'},
      ...tools,
    ];
  }

  Map<String, dynamic> toJson() => {
        key: {
          if (webSearch) 'webSearch': true,
          if (webSearchMaxUses != null) 'webSearchMaxUses': webSearchMaxUses,
          if (allowedDomains != null) 'allowedDomains': allowedDomains,
          if (blockedDomains != null) 'blockedDomains': blockedDomains,
          if (userLocation != null) 'userLocation': userLocation,
          if (webFetch) 'webFetch': true,
          if (codeExecution) 'codeExecution': true,
          if (cache != null) 'cache': cache,
          if (cacheTtl != null) 'cacheTtl': cacheTtl,
          if (fallbacks != null) 'fallbacks': fallbacks,
          if (thinkingDisplay != null) 'thinkingDisplay': thinkingDisplay,
          if (effort != null) 'effort': effort,
          if (container != null) 'container': container,
          if (tools.isNotEmpty) 'tools': tools,
          if (betas.isNotEmpty) 'betas': betas,
          if (extra.isNotEmpty) 'extra': extra,
        },
      };
}

/// A Claude model on an [AnthropicProvider].
class AnthropicChatModel implements LanguageModel {
  AnthropicChatModel(this.p, this.modelId);
  final AnthropicProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  /// How many times a `pause_turn` (a long server-tool turn) is continued.
  static const maxContinuations = 5;

  @override
  Stream<StreamPart> stream(LanguageModelRequest request, {CancelToken? cancelToken}) async* {
    final content = <Map<String, dynamic>>[];
    final seen = <String>{};
    var usage = const Usage();
    var finish = FinishReason.unknown;
    var plain = false;
    var calls = 0;
    for (var turn = 0; turn <= maxContinuations; turn++) {
      final segment = _Segment();
      try {
        await for (final e in _stream(request, cancelToken, segment, seen, plain: plain, continuation: content)) {
          yield e;
        }
      } on _RetryPlain {
        // The API refused an optional extra; ask again without them.
        plain = true;
        turn--;
        continue;
      }
      content.addAll(segment.content);
      usage = usage + segment.usage;
      calls += segment.calls;
      finish = FinishReason.parse(segment.stopReason);
      if (segment.stopReason != 'pause_turn') break;
    }
    if (calls > 0 && (finish == FinishReason.stop || finish == FinishReason.other || finish == FinishReason.unknown)) {
      finish = FinishReason.toolCalls;
    }
    final signature =
        content.where((b) => b['type'] == 'thinking' && b['signature'] is String).map((b) => b['signature'] as String).lastOrNull;
    yield StepFinish(
      finishReason: finish,
      usage: usage,
      providerData: {
        'anthropic': {'content': content},
        if (signature != null) 'reasoning': {'signature': signature},
      },
    );
  }

  Stream<StreamPart> _stream(
    LanguageModelRequest r,
    CancelToken? token,
    _Segment seg,
    Set<String> seenSources, {
    required bool plain,
    required List<Map<String, dynamic>> continuation,
  }) async* {
    final built = p.buildBody(modelId, r, stream: true, plain: plain, continuation: continuation);
    final req = http.Request('POST', Uri.parse('${p.baseUrl}/messages'))
      ..headers.addAll({...p.authHeaders(extraBetas: built.betas), 'Content-Type': 'application/json', ...r.headers})
      ..body = jsonEncode(built.body);

    final blocks = <int, Map<String, dynamic>>{};
    final json = <int, StringBuffer>{};
    var wrote = false;
    var inputTokens = 0, cacheRead = 0, cacheWrite = 0, outputTokens = 0;

    SourceOutput? source(Object? url, Object? title) {
      if (url is! String || url.isEmpty || !seenSources.add(url)) return null;
      return SourceOutput(url: url, title: title is String && title.isNotEmpty ? title : null);
    }

    void readUsage(Object? u) {
      if (u is! Map) return;
      int? n(Object? v) => v is num ? v.toInt() : null;
      inputTokens = n(u['input_tokens']) ?? inputTokens;
      cacheRead = n(u['cache_read_input_tokens']) ?? cacheRead;
      cacheWrite = n(u['cache_creation_input_tokens']) ?? cacheWrite;
      outputTokens = n(u['output_tokens']) ?? outputTokens;
    }

    try {
      await for (final chunk in sseData(p.net.lines(req, cancelToken: token))) {
        final Map<String, dynamic> j;
        try {
          j = jsonDecode(chunk) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }
        switch (j['type']) {
          case 'message_start':
            readUsage((j['message'] as Map?)?['usage']);
          case 'content_block_start':
            final i = (j['index'] as num).toInt();
            final b = Map<String, dynamic>.from(j['content_block'] as Map);
            blocks[i] = b;
            switch (b['type']) {
              case 'tool_use':
                json[i] = StringBuffer();
                wrote = true;
                seg.calls++;
                yield ToolCallStart(id: '${b['id']}', name: '${b['name']}');
              case 'server_tool_use':
                json[i] = StringBuffer();
              case 'text':
                final text = b['text'];
                if (text is String && text.isNotEmpty) {
                  wrote = true;
                  yield TextDelta(text);
                }
              case 'web_search_tool_result':
                final results = b['content'];
                if (results is List) {
                  for (final res in results.whereType<Map>()) {
                    final s = source(res['url'], res['title']);
                    if (s != null) yield s;
                  }
                }
              case 'web_fetch_tool_result':
                final res = b['content'];
                if (res is Map && res['url'] != null) {
                  final s = source(res['url'], (res['content'] as Map?)?['title']);
                  if (s != null) yield s;
                }
            }
          case 'content_block_delta':
            final i = (j['index'] as num).toInt();
            final b = blocks[i];
            final d = j['delta'] as Map? ?? const {};
            if (b == null) continue;
            switch (d['type']) {
              case 'text_delta':
                final text = '${d['text'] ?? ''}';
                b['text'] = '${b['text'] ?? ''}$text';
                if (text.isNotEmpty) {
                  wrote = true;
                  yield TextDelta(text);
                }
              case 'thinking_delta':
                final text = '${d['thinking'] ?? ''}';
                b['thinking'] = '${b['thinking'] ?? ''}$text';
                if (text.isNotEmpty) {
                  wrote = true;
                  yield ReasoningDelta(text);
                }
              case 'signature_delta':
                b['signature'] = '${b['signature'] ?? ''}${d['signature'] ?? ''}';
              case 'input_json_delta':
                final piece = '${d['partial_json'] ?? ''}';
                json[i]?.write(piece);
                if (b['type'] == 'tool_use' && piece.isNotEmpty) yield ToolInputDelta(id: '${b['id']}', delta: piece);
              case 'citations_delta':
                final c = d['citation'];
                if (c is Map) {
                  ((b['citations'] ??= <Object?>[]) as List).add(c);
                  final s = source(c['url'], c['title'] ?? c['document_title']);
                  if (s != null) yield s;
                }
            }
          case 'content_block_stop':
            final i = (j['index'] as num).toInt();
            final b = blocks[i];
            if (b == null) continue;
            final raw = json.remove(i);
            if (raw != null) b['input'] = parseToolArgs(raw.toString());
            if (b['type'] == 'tool_use') {
              yield ToolCall(ToolCallPart(id: '${b['id']}', name: '${b['name']}', input: Map<String, dynamic>.from(b['input'] as Map)));
            }
          case 'message_delta':
            final d = j['delta'] as Map? ?? const {};
            if (d['stop_reason'] != null) seg.stopReason = '${d['stop_reason']}';
            readUsage(j['usage']);
          case 'error':
            final err = j['error'] as Map? ?? const {};
            final status = switch (err['type']) {
              'overloaded_error' => 529,
              'rate_limit_error' => 429,
              'api_error' => 500,
              'invalid_request_error' => 400,
              _ => 500,
            };
            throw p.net.apiError(status, chunk);
        }
      }
    } on AiException catch (e) {
      final hadExtras = built.body.containsKey('fallbacks') ||
          built.body.containsKey('cache_control') ||
          (built.body['thinking'] as Map?)?.containsKey('display') == true ||
          (built.body['output_config'] as Map?)?.containsKey('format') == true;
      if (!plain && !wrote && e.statusCode == 400 && hadExtras) throw _RetryPlain();
      rethrow;
    }

    final ordered = blocks.keys.toList()..sort();
    for (final i in ordered) {
      final b = blocks[i]!;
      // The API refuses empty text blocks when they come back.
      if (b['type'] == 'text' && '${b['text'] ?? ''}'.isEmpty) continue;
      seg.content.add(b);
    }
    seg.usage = Usage(
      inputTokens: inputTokens + cacheRead + cacheWrite,
      outputTokens: outputTokens,
      cachedInputTokens: cacheRead,
    );
  }
}

class _Segment {
  final content = <Map<String, dynamic>>[];
  var usage = const Usage();
  String? stopReason;
  var calls = 0;
}

class _RetryPlain implements Exception {}

/// Anthropic's Files API (beta): upload once, send by id.
class AnthropicFiles implements ProviderFiles {
  AnthropicFiles(this.p);
  final AnthropicProvider p;

  Map<String, String> get _headers => p.authHeaders(extraBetas: const [AnthropicProvider.filesBeta]);

  @override
  Future<ProviderFile> upload(Uint8List bytes, {required String filename, String? mediaType, CancelToken? cancelToken}) async {
    final type = mediaType ?? sniffMediaType(bytes, fallback: 'application/octet-stream');
    final j = p.net.json(await p.net.multipart(
      Uri.parse('${p.baseUrl}/files'),
      headers: _headers,
      files: [http.MultipartFile.fromBytes('file', bytes, filename: filename, contentType: MediaType.parse(type))],
      timeout: const Duration(minutes: 5),
      cancelToken: cancelToken,
    )) as Map;
    return ProviderFile.fromJson(p.id, {'mime_type': type, ...j});
  }

  @override
  Future<List<ProviderFile>> list({CancelToken? cancelToken}) async {
    final j = p.net.json(await p.net.get(Uri.parse('${p.baseUrl}/files?limit=1000'), headers: _headers, cancelToken: cancelToken)) as Map;
    return [for (final f in (j['data'] as List? ?? const []).whereType<Map>()) ProviderFile.fromJson(p.id, f)];
  }

  @override
  Future<void> delete(String id, {CancelToken? cancelToken}) async {
    p.net.ensureOk(await p.net.delete(Uri.parse('${p.baseUrl}/files/$id'), headers: _headers, cancelToken: cancelToken));
  }
}

/// Anthropic's Message Batches API.
///
/// ```dart
/// final job = await ai.anthropic.batches.create([
///   BatchRequest.prompt('q1', modelId: 'claude-haiku-5-5', prompt: 'Capital of France?'),
///   BatchRequest.prompt('q2', modelId: 'claude-haiku-5-5', prompt: 'Capital of Kenya?'),
/// ]);
/// final results = await ai.anthropic.batches.wait(job.id);
/// ```
class AnthropicBatches extends ProviderBatches {
  AnthropicBatches(this.p);
  final AnthropicProvider p;

  @override
  Future<BatchJob> create(List<BatchRequest> requests, {CancelToken? cancelToken}) async {
    final betas = <String>{};
    final items = <Map<String, dynamic>>[];
    for (final r in requests) {
      final built = p.buildBody(r.modelId, r.request, stream: false);
      betas.addAll(built.betas.where((b) => !b.startsWith('server-side-fallback')));
      final params = Map<String, dynamic>.of(built.body)..remove('fallbacks');
      items.add({'custom_id': r.customId, 'params': params});
    }
    final j = p.net.json(await p.net.post(Uri.parse('${p.baseUrl}/messages/batches'),
        headers: p.authHeaders(extraBetas: betas), json: {'requests': items}, timeout: const Duration(minutes: 5), cancelToken: cancelToken));
    return job(j as Map);
  }

  @override
  Future<BatchJob> get(String id, {CancelToken? cancelToken}) async =>
      job(p.net.json(await p.net.get(Uri.parse('${p.baseUrl}/messages/batches/$id'), headers: p.authHeaders(), cancelToken: cancelToken))
          as Map);

  @override
  Future<BatchJob> cancel(String id, {CancelToken? cancelToken}) async => job(p.net.json(await p.net
      .post(Uri.parse('${p.baseUrl}/messages/batches/$id/cancel'), headers: p.authHeaders(), cancelToken: cancelToken)) as Map);

  @override
  Future<List<BatchResult>> results(String id, {CancelToken? cancelToken}) async {
    final b = await get(id, cancelToken: cancelToken);
    final url = b.raw['results_url'] as String? ?? '${p.baseUrl}/messages/batches/$id/results';
    final res = await p.net.get(Uri.parse(url), headers: p.authHeaders(), timeout: const Duration(minutes: 5), cancelToken: cancelToken);
    p.net.ensureOk(res);
    return [
      for (final line in const LineSplitter().convert(utf8.decode(res.bodyBytes)))
        if (line.trim().isNotEmpty) result(jsonDecode(line) as Map),
    ];
  }

  static BatchResult result(Map j) {
    final r = (j['result'] as Map?) ?? const {};
    final type = '${r['type']}';
    if (type != 'succeeded') {
      final e = r['error'];
      final msg = e is Map ? '${(e['error'] as Map?)?['message'] ?? e['message'] ?? e['type']}' : type;
      return BatchResult(customId: '${j['custom_id']}', error: msg, raw: Map<String, dynamic>.from(j));
    }
    final m = (r['message'] as Map?) ?? const {};
    final text = [
      for (final b in (m['content'] as List? ?? const []).whereType<Map>())
        if (b['type'] == 'text') '${b['text']}',
    ].join();
    final u = (m['usage'] as Map?) ?? const {};
    int n(Object? v) => (v as num?)?.toInt() ?? 0;
    return BatchResult(
      customId: '${j['custom_id']}',
      text: text,
      usage: Usage(
        inputTokens: n(u['input_tokens']) + n(u['cache_read_input_tokens']) + n(u['cache_creation_input_tokens']),
        outputTokens: n(u['output_tokens']),
        cachedInputTokens: n(u['cache_read_input_tokens']),
      ),
      raw: Map<String, dynamic>.from(j),
    );
  }

  BatchJob job(Map j) {
    final c = (j['request_counts'] as Map?) ?? const {};
    int n(Object? v) => (v as num?)?.toInt() ?? 0;
    final status = switch ('${j['processing_status']}') {
      'in_progress' => BatchStatus.running,
      'canceling' => BatchStatus.canceling,
      _ => BatchStatus.done,
    };
    return BatchJob(
      id: '${j['id']}',
      provider: p.id,
      status: status,
      total: n(c['processing']) + n(c['succeeded']) + n(c['errored']) + n(c['canceled']) + n(c['expired']),
      succeeded: n(c['succeeded']),
      failed: n(c['errored']) + n(c['expired']),
      createdAt: DateTime.tryParse('${j['created_at']}'),
      raw: Map<String, dynamic>.from(j),
    );
  }
}
