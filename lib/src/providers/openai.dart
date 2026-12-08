import 'dart:convert';
import 'dart:typed_data';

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
import 'openai_compatible.dart';
import 'provider.dart';
import 'realtime_models.dart';
import '../core/realtime.dart';

/// OpenAI with your own OpenAI API key (`sk-…`).
///
/// ```dart
/// final ai = OmniAI(openAIKey: 'sk-…');
/// await ai.ask('Hi!', model: 'openai:gpt-6-luna');
/// ```
///
/// Chat goes through the **Responses API**: reasoning summaries stream as
/// [ReasoningDelta]s, a reasoning model's encrypted reasoning is carried
/// to the next turn (nothing is stored at OpenAI unless you set [store]),
/// and OpenAI's own tools (web search, file search, code interpreter,
/// image generation) are a flag away in [OpenAIOptions]. Messages with
/// audio go through Chat Completions, which can hear it.
///
/// Also: images (`/images/generations` and `/images/edits`), speech,
/// transcription, embeddings, and the model list.
class OpenAIProvider extends OpenAICompatibleProvider {
  OpenAIProvider({
    super.apiKey,
    super.baseUrl = defaultBaseUrl,
    this.organization,
    this.project,
    this.useResponsesApi = true,
    this.store = false,
    super.headers,
    super.httpClient,
    super.id = 'openai',
    super.name = 'OpenAI',
  }) : super(
          supportedTypes: const {ModelType.text, ModelType.image, ModelType.speech, ModelType.transcription, ModelType.embedding, ModelType.realtime},
        );

  static const defaultBaseUrl = 'https://api.openai.com/v1';

  /// Sent as `OpenAI-Organization` when set.
  String? organization;

  /// Sent as `OpenAI-Project` when set.
  String? project;

  /// Chat through the Responses API (default) or Chat Completions.
  bool useResponsesApi;

  /// Keep responses at OpenAI (`store: true`). Off by default: the whole
  /// conversation is sent each turn, with reasoning carried encrypted.
  bool store;

  @override
  RealtimeModel realtimeModel(String modelId) => OpenAIRealtimeModel(this, modelId);

  /// Upload files once and send them by id (`FilePart.uploaded`).
  late final OpenAIFiles files = OpenAIFiles(this);

  /// The Batch API: many Responses requests at half price, within a day.
  late final OpenAIBatches batches = OpenAIBatches(this);

  /// The voices OpenAI's speech models take.
  static const voices = ['alloy', 'ash', 'ballad', 'coral', 'echo', 'fable', 'nova', 'onyx', 'sage', 'shimmer', 'verse', 'marin', 'cedar'];

  @override
  String get apiKeyUrl => 'https://platform.openai.com/api-keys';
  @override
  String get docsUrl => 'https://developers.openai.com/api/docs';
  @override
  String get modelsDevId => 'openai';
  @override
  Duration get connectTimeout => const Duration(seconds: 180);

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'gpt-6-luna',
        ModelType.image: 'gpt-image-2.6-flare',
        ModelType.transcription: 'gpt-transcribe',
        ModelType.embedding: 'text-embedding-3-small',
      };

  @override
  Map<String, String> authHeaders() => {
        ...super.authHeaders(),
        if (organization != null && organization!.isNotEmpty) 'OpenAI-Organization': organization!,
        if (project != null && project!.isNotEmpty) 'OpenAI-Project': project!,
      };

  /// Whether [modelId] is a reasoning model (GPT-5 and later, the o
  /// series, Codex, gpt-oss), which takes `reasoning` and refuses
  /// `temperature`.
  static bool isReasoningModel(String modelId) {
    final id = modelId.toLowerCase();
    if (id.contains('chat-latest') || id.startsWith('chatgpt')) return false;
    return RegExp(r'^(o\d|gpt-([5-9]|\d{2})|gpt-oss|codex)').hasMatch(id) || id.contains('codex');
  }

  @override
  LanguageModel languageModel(String modelId) => useResponsesApi ? OpenAIResponsesModel(this, modelId) : OpenAIChatModel(this, modelId);

  @override
  ImageModel imageModel(String modelId) => OpenAIImagesModel(this, modelId);

  @override
  Future<List<Voice>> listVoices({String? modelId, String? language, CancelToken? cancelToken}) async => [
        for (final v in voices) Voice(id: v, name: v[0].toUpperCase() + v.substring(1), provider: id),
      ];

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/models'), headers: authHeaders(), cancelToken: cancelToken));
    final out = <ModelInfo>[];
    for (final m in ((j is Map ? j['data'] : j) as List? ?? const []).whereType<Map>()) {
      final mid = '${m['id'] ?? ''}';
      if (mid.isEmpty) continue;
      final type = modelType(mid);
      if (type == null) continue;
      final created = m['created'];
      out.add(ModelInfo(
        provider: id,
        modelId: mid,
        name: mid,
        lab: 'openai',
        types: {type},
        reasoning: type == ModelType.text && isReasoningModel(mid),
        toolCall: type == ModelType.text,
        temperature: !isReasoningModel(mid),
        releaseDate: created is num
            ? DateTime.fromMillisecondsSinceEpoch(created.toInt() * 1000, isUtc: true).toIso8601String().substring(0, 10)
            : null,
        extra: {if (m['owned_by'] != null) 'owned_by': m['owned_by']},
      ));
    }
    return out;
  }

  /// What a model id is for, or null for ones this package can't call
  /// (moderation, old completions models).
  static ModelType? modelType(String modelId) {
    final id = modelId.toLowerCase();
    if (id.contains('realtime') && !id.contains('transcribe')) return ModelType.realtime;
    if (RegExp(r'realtime|moderation|babbage|davinci|-live|^gpt-live|translate|search-api|computer-use').hasMatch(id)) return null;
    if (id.contains('embedding')) return ModelType.embedding;
    if (id.startsWith('gpt-image') || id.startsWith('dall-e') || id.startsWith('chatgpt-image')) return ModelType.image;
    if (id.contains('tts')) return ModelType.speech;
    if (id.contains('transcribe') || id.contains('whisper')) return ModelType.transcription;
    if (id.startsWith('sora')) return null;
    return ModelType.text;
  }

  // Chat Completions (audio messages, or useResponsesApi off).

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) =>
      effort == null || !isReasoningModel(modelId) ? const {} : {'reasoning_effort': effort.name};

  @override
  Map<String, dynamic> chatBody(String modelId, LanguageModelRequest r, {required bool stream, bool plain = false}) {
    final body = super.chatBody(modelId, withoutOptions(r), stream: stream, plain: plain);
    final max = body.remove('max_tokens');
    if (max != null) body['max_completion_tokens'] = max;
    if (isReasoningModel(modelId)) {
      body
        ..remove('temperature')
        ..remove('top_p');
    }
    return body;
  }

  /// [r] without the [OpenAIOptions] entry, which isn't for the API.
  static LanguageModelRequest withoutOptions(LanguageModelRequest r) {
    if (!r.providerOptions.containsKey(OpenAIOptions.key)) return r;
    return LanguageModelRequest(
      messages: r.messages,
      tools: r.tools,
      toolChoice: r.toolChoice,
      temperature: r.temperature,
      topP: r.topP,
      topK: r.topK,
      maxOutputTokens: r.maxOutputTokens,
      stopSequences: r.stopSequences,
      seed: r.seed,
      reasoning: r.reasoning,
      responseFormat: r.responseFormat,
      outputImages: r.outputImages,
      providerOptions: Map.of(r.providerOptions)..remove(OpenAIOptions.key),
      headers: r.headers,
    );
  }

  // Responses API.

  /// The `/responses` body for [r]. [plain] drops reasoning summaries and
  /// encrypted reasoning, and softens effort levels a model may not take,
  /// for a retry after a refusal.
  Map<String, dynamic> responsesBody(String modelId, LanguageModelRequest r, {bool plain = false}) {
    final o = OpenAIOptions.from(r.providerOptions);
    final rest = Map<String, dynamic>.of(r.providerOptions)..remove(OpenAIOptions.key);
    final reasoning = isReasoningModel(modelId);
    final keep = o.store ?? store;
    final tc = r.toolChoice;
    final rf = r.responseFormat;
    final tools = [
      for (final t in r.tools)
        {
          'type': 'function',
          'name': t.name,
          'description': t.description,
          'parameters': t.parameters,
          'strict': false,
        },
      ...o.builtInTools(),
      if (r.outputImages && !o.imageGeneration) {'type': 'image_generation'},
    ];
    String? effort = r.reasoning?.name;
    if (plain && effort != null) {
      effort = switch (r.reasoning!) {
        ReasoningEffort.none || ReasoningEffort.minimal => 'low',
        ReasoningEffort.xhigh => 'high',
        _ => effort,
      };
    }
    final summary = plain ? null : o.reasoningSummary ?? 'auto';
    final body = <String, dynamic>{
      'model': modelId,
      'input': inputJson(r.messages, developer: reasoning, keepReasoning: !plain, stored: keep),
      'stream': true,
      'store': keep,
      if (tools.isNotEmpty) 'tools': tools,
      if (tools.isNotEmpty && tc != null) 'tool_choice': tc.kind == 'tool' ? {'type': 'function', 'name': tc.toolName} : tc.kind,
      if (!reasoning && r.temperature != null) 'temperature': r.temperature,
      if (!reasoning && r.topP != null) 'top_p': r.topP,
      if (r.maxOutputTokens != null) 'max_output_tokens': r.maxOutputTokens,
      if (reasoning && (effort != null || summary != null))
        'reasoning': {
          if (effort != null) 'effort': effort,
          if (summary != null) 'summary': summary,
        },
      if (reasoning && !keep && !plain) 'include': ['reasoning.encrypted_content'],
      if (rf != null || o.verbosity != null)
        'text': {
          if (rf != null)
            'format': rf.schema == null
                ? {'type': 'json_object'}
                : {
                    'type': 'json_schema',
                    'name': rf.name,
                    'schema': rf.schema,
                    'strict': false,
                    if (rf.description != null) 'description': rf.description
                  },
          if (o.verbosity != null) 'verbosity': o.verbosity,
        },
      if (o.parallelToolCalls != null) 'parallel_tool_calls': o.parallelToolCalls,
      if (o.previousResponseId != null) 'previous_response_id': o.previousResponseId,
      if (o.serviceTier != null) 'service_tier': o.serviceTier,
      if (o.promptCacheKey != null) 'prompt_cache_key': o.promptCacheKey,
      if (o.safetyIdentifier != null) 'safety_identifier': o.safetyIdentifier,
      if (o.metadata != null) 'metadata': o.metadata,
    };
    return deepMerge(deepMerge(body, o.extra), rest);
  }

  /// [messages] as Responses API input items.
  ///
  /// [developer] sends system messages as `developer` (reasoning models).
  /// A turn this provider made goes back as the items OpenAI returned,
  /// with reasoning only when it can be read back: encrypted, or [stored].
  List<Map<String, dynamic>> inputJson(List<Message> messages, {bool developer = false, bool keepReasoning = true, bool stored = false}) {
    final out = <Map<String, dynamic>>[];
    for (final m in messages) {
      switch (m.role) {
        case Role.system:
          if (m.text.trim().isNotEmpty) out.add({'role': developer ? 'developer' : 'system', 'content': m.text});
        case Role.user:
          final content = [
            for (final p in m.parts)
              if (p is TextPart && p.text.isNotEmpty) {'type': 'input_text', 'text': p.text} else if (p is FilePart) inputFile(p),
          ];
          if (content.isNotEmpty) out.add({'role': 'user', 'content': content});
        case Role.tool:
          for (final r in m.toolResults) {
            out.add({'type': 'function_call_output', 'call_id': r.toolCallId, 'output': r.outputText});
          }
        case Role.assistant:
          out.addAll(assistantItems(m, keepReasoning: keepReasoning, stored: stored));
      }
    }
    return out;
  }

  /// One assistant turn as input items.
  List<Map<String, dynamic>> assistantItems(Message m, {bool keepReasoning = true, bool stored = false}) {
    final raw = (m.providerData?['openai'] as Map?)?['output'];
    final calls = m.toolCalls;
    if (raw is List && raw.isNotEmpty) {
      final items = raw.whereType<Map>().toList();
      final rawIds = {
        for (final i in items)
          if (i['type'] == 'function_call') '${i['call_id']}',
      };
      if (rawIds.length == calls.length && calls.every((c) => rawIds.contains(c.id))) {
        return [
          for (final i in items)
            if (i['type'] == 'message' || i['type'] == 'function_call')
              Map<String, dynamic>.from(i)
            else if (i['type'] == 'reasoning' && keepReasoning && (stored || i['encrypted_content'] is String))
              Map<String, dynamic>.from(i),
          // Server tools (web search, code, images) aren't sent back: the
          // text after them says what they found.
        ];
      }
    }
    return [
      if (m.text.isNotEmpty) {'role': 'assistant', 'content': m.text},
      for (final c in calls) {'type': 'function_call', 'call_id': c.id, 'name': c.name, 'arguments': jsonEncode(c.input)},
    ];
  }

  /// A file as an `input_image` or `input_file` item.
  Map<String, dynamic> inputFile(FilePart p) {
    if (p.fileId != null) return {'type': p.isImage ? 'input_image' : 'input_file', 'file_id': p.fileId};
    if (p.isImage) return {'type': 'input_image', 'image_url': p.dataUrl, 'detail': 'auto'};
    if (p.isAudio) {
      throw UnsupportedFeatureException('The Responses API takes no audio here; it is sent through Chat Completions.', provider: id);
    }
    if (p.bytes == null) return {'type': 'input_file', 'file_url': '${p.url}'};
    return {
      'type': 'input_file',
      'filename': p.filename ?? 'file.${GeneratedFile.extensionFor(p.mediaType)}',
      'file_data': p.dataUrl,
    };
  }
}

/// OpenAI-only options for a call. Pass as `providerOptions:`; other keys
/// in `providerOptions` are merged into the request body as they are.
///
/// ```dart
/// ai.streamText(
///   model: 'openai:gpt-6-luna',
///   prompt: 'What happened in the news today?',
///   providerOptions: const OpenAIOptions(webSearch: true).toJson(),
/// );
/// ```
class OpenAIOptions {
  const OpenAIOptions({
    this.webSearch = false,
    this.webSearchContextSize,
    this.userLocation,
    this.fileSearchStores = const [],
    this.codeInterpreter = false,
    this.imageGeneration = false,
    this.reasoningSummary,
    this.verbosity,
    this.store,
    this.serviceTier,
    this.parallelToolCalls,
    this.previousResponseId,
    this.promptCacheKey,
    this.safetyIdentifier,
    this.metadata,
    this.tools = const [],
    this.extra = const {},
  });

  /// The `providerOptions` key these live under.
  static const key = 'openai';

  /// Reads them back from `providerOptions`.
  factory OpenAIOptions.from(Map<String, dynamic> providerOptions) {
    final j = providerOptions[key];
    if (j is OpenAIOptions) return j;
    if (j is! Map) return const OpenAIOptions();
    Map<String, dynamic>? map(Object? v) => v is Map ? Map<String, dynamic>.from(v) : null;
    return OpenAIOptions(
      webSearch: j['webSearch'] == true,
      webSearchContextSize: j['webSearchContextSize'] as String?,
      userLocation: map(j['userLocation']),
      fileSearchStores: [for (final s in (j['fileSearchStores'] as List? ?? const [])) '$s'],
      codeInterpreter: j['codeInterpreter'] == true,
      imageGeneration: j['imageGeneration'] == true,
      reasoningSummary: j['reasoningSummary'] as String?,
      verbosity: j['verbosity'] as String?,
      store: j['store'] as bool?,
      serviceTier: j['serviceTier'] as String?,
      parallelToolCalls: j['parallelToolCalls'] as bool?,
      previousResponseId: j['previousResponseId'] as String?,
      promptCacheKey: j['promptCacheKey'] as String?,
      safetyIdentifier: j['safetyIdentifier'] as String?,
      metadata: map(j['metadata']),
      tools: [for (final t in (j['tools'] as List? ?? const [])) Map<String, dynamic>.from(t as Map)],
      extra: map(j['extra']) ?? const {},
    );
  }

  /// Let the model search the web. Cited pages stream as [SourceOutput]s.
  final bool webSearch;

  /// `low`, `medium` or `high`.
  final String? webSearchContextSize;

  /// `{'type': 'approximate', 'country': 'ET', 'city': 'Addis Ababa'}`.
  final Map<String, dynamic>? userLocation;

  /// Vector store ids to search with `file_search`.
  final List<String> fileSearchStores;

  /// Let the model run Python in OpenAI's sandbox.
  final bool codeInterpreter;

  /// Let the model make images; they stream as [FileOutput]s.
  final bool imageGeneration;

  /// `auto` (default), `concise`, `detailed`, or `none`.
  final String? reasoningSummary;

  /// `low`, `medium` or `high`: how long the answer is.
  final String? verbosity;

  /// Override [OpenAIProvider.store] for this call.
  final bool? store;

  /// `auto`, `default`, `flex`, `priority`.
  final String? serviceTier;
  final bool? parallelToolCalls;

  /// Continue a stored response instead of sending the history (with
  /// `store: true`).
  final String? previousResponseId;
  final String? promptCacheKey;

  /// A stable, hashed id for your end user.
  final String? safetyIdentifier;
  final Map<String, dynamic>? metadata;

  /// More OpenAI tool definitions, sent as they are (e.g. an MCP server).
  final List<Map<String, dynamic>> tools;

  /// Merged into the request body.
  final Map<String, dynamic> extra;

  /// The built-in tools these options turn on.
  List<Map<String, dynamic>> builtInTools() => [
        if (webSearch)
          {
            'type': 'web_search',
            if (webSearchContextSize != null) 'search_context_size': webSearchContextSize,
            if (userLocation != null) 'user_location': userLocation,
          },
        if (fileSearchStores.isNotEmpty) {'type': 'file_search', 'vector_store_ids': fileSearchStores},
        if (codeInterpreter)
          {
            'type': 'code_interpreter',
            'container': {'type': 'auto'},
          },
        if (imageGeneration) {'type': 'image_generation'},
        ...tools,
      ];

  Map<String, dynamic> toJson() => {
        key: {
          if (webSearch) 'webSearch': true,
          if (webSearchContextSize != null) 'webSearchContextSize': webSearchContextSize,
          if (userLocation != null) 'userLocation': userLocation,
          if (fileSearchStores.isNotEmpty) 'fileSearchStores': fileSearchStores,
          if (codeInterpreter) 'codeInterpreter': true,
          if (imageGeneration) 'imageGeneration': true,
          if (reasoningSummary != null) 'reasoningSummary': reasoningSummary,
          if (verbosity != null) 'verbosity': verbosity,
          if (store != null) 'store': store,
          if (serviceTier != null) 'serviceTier': serviceTier,
          if (parallelToolCalls != null) 'parallelToolCalls': parallelToolCalls,
          if (previousResponseId != null) 'previousResponseId': previousResponseId,
          if (promptCacheKey != null) 'promptCacheKey': promptCacheKey,
          if (safetyIdentifier != null) 'safetyIdentifier': safetyIdentifier,
          if (metadata != null) 'metadata': metadata,
          if (tools.isNotEmpty) 'tools': tools,
          if (extra.isNotEmpty) 'extra': extra,
        },
      };
}

/// A chat model through OpenAI's Responses API.
class OpenAIResponsesModel implements LanguageModel {
  OpenAIResponsesModel(this.p, this.modelId);
  final OpenAIProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Stream<StreamPart> stream(LanguageModelRequest request, {CancelToken? cancelToken}) async* {
    // Audio needs Chat Completions.
    if (request.messages.any((m) => m.role == Role.user && m.files.any((f) => f.isAudio))) {
      await for (final e in OpenAIChatModel(p, modelId).stream(request, cancelToken: cancelToken)) {
        yield e;
      }
      return;
    }
    try {
      await for (final e in _stream(request, cancelToken, plain: false)) {
        yield e;
      }
    } on _RetryPlain {
      await for (final e in _stream(request, cancelToken, plain: true)) {
        yield e;
      }
    }
  }

  Stream<StreamPart> _stream(LanguageModelRequest r, CancelToken? token, {required bool plain}) async* {
    final req = http.Request('POST', Uri.parse('${p.baseUrl}/responses'))
      ..headers.addAll({...p.authHeaders(), 'Content-Type': 'application/json', ...r.headers})
      ..body = jsonEncode(p.responsesBody(modelId, r, plain: plain));

    final calls = <String, ({String callId, String name, StringBuffer args})>{};
    final output = <Map<String, dynamic>>[];
    final seen = <String>{};
    var usage = const Usage();
    var finish = FinishReason.unknown;
    var wrote = false;
    var gotCalls = false;
    String? responseId;

    SourceOutput? source(Object? a) {
      if (a is! Map || a['type'] != 'url_citation') return null;
      final url = a['url'];
      if (url is! String || !seen.add(url)) return null;
      return SourceOutput(url: url, title: a['title'] as String?);
    }

    Usage readUsage(Object? u) {
      if (u is! Map) return usage;
      int n(Object? v) => v is num ? v.toInt() : 0;
      return Usage(
        inputTokens: n(u['input_tokens']),
        outputTokens: n(u['output_tokens']),
        cachedInputTokens: n((u['input_tokens_details'] as Map?)?['cached_tokens']),
        reasoningTokens: n((u['output_tokens_details'] as Map?)?['reasoning_tokens']),
      );
    }

    try {
      await for (final chunk in sseData(p.net.lines(req, cancelToken: token, connectTimeout: p.connectTimeout))) {
        final Map<String, dynamic> j;
        try {
          j = jsonDecode(chunk) as Map<String, dynamic>;
        } catch (_) {
          continue;
        }
        switch (j['type']) {
          case 'response.created':
            responseId = (j['response'] as Map?)?['id'] as String?;
          case 'response.output_text.delta':
            final d = '${j['delta'] ?? ''}';
            if (d.isNotEmpty) {
              wrote = true;
              yield TextDelta(d);
            }
          case 'response.reasoning_summary_text.delta' || 'response.reasoning_text.delta':
            final d = '${j['delta'] ?? ''}';
            if (d.isNotEmpty) {
              wrote = true;
              yield ReasoningDelta(d);
            }
          case 'response.reasoning_summary_part.added':
            if (((j['summary_index'] as num?) ?? 0) > 0) yield const ReasoningDelta('\n\n');
          case 'response.output_text.annotation.added':
            final s = source(j['annotation']);
            if (s != null) yield s;
          case 'response.output_item.added':
            final item = j['item'] as Map? ?? const {};
            if (item['type'] == 'function_call') {
              final callId = '${item['call_id'] ?? item['id']}';
              calls['${item['id'] ?? callId}'] = (callId: callId, name: '${item['name'] ?? ''}', args: StringBuffer());
              wrote = true;
              gotCalls = true;
              yield ToolCallStart(id: callId, name: '${item['name'] ?? ''}');
            }
          case 'response.function_call_arguments.delta':
            final c = calls['${j['item_id']}'];
            final d = '${j['delta'] ?? ''}';
            if (c != null && d.isNotEmpty) {
              c.args.write(d);
              yield ToolInputDelta(id: c.callId, delta: d);
            }
          case 'response.output_item.done':
            final item = Map<String, dynamic>.from(j['item'] as Map? ?? const {});
            output.add(item);
            switch (item['type']) {
              case 'function_call':
                final c = calls['${item['id']}'];
                final callId = '${item['call_id'] ?? c?.callId}';
                final args = item['arguments'] is String ? item['arguments'] as String : c?.args.toString() ?? '';
                gotCalls = true;
                if (c == null) yield ToolCallStart(id: callId, name: '${item['name']}');
                yield ToolCall(ToolCallPart(id: callId, name: '${item['name'] ?? c?.name}', input: parseToolArgs(args)));
              case 'image_generation_call':
                final result = item['result'];
                if (result is String && result.isNotEmpty) {
                  wrote = true;
                  yield FileOutput(GeneratedFile.fromBase64(result, mediaType: 'image/${item['output_format'] ?? 'png'}'));
                  item.remove('result');
                }
              case 'message':
                for (final c in (item['content'] as List? ?? const []).whereType<Map>()) {
                  for (final a in (c['annotations'] as List? ?? const [])) {
                    final s = source(a);
                    if (s != null) yield s;
                  }
                }
            }
          case 'response.completed':
            final res = j['response'] as Map? ?? const {};
            usage = readUsage(res['usage']);
            responseId = res['id'] as String? ?? responseId;
            finish = gotCalls ? FinishReason.toolCalls : FinishReason.stop;
          case 'response.incomplete':
            final res = j['response'] as Map? ?? const {};
            usage = readUsage(res['usage']);
            responseId = res['id'] as String? ?? responseId;
            finish = FinishReason.parse('${(res['incomplete_details'] as Map?)?['reason'] ?? 'incomplete'}');
          case 'response.failed':
            final err = ((j['response'] as Map?)?['error'] as Map?) ?? const {};
            throw AiException('${err['message'] ?? 'OpenAI could not finish the response.'}', provider: p.id, body: chunk);
          case 'error':
            final code = '${j['code'] ?? (j['error'] as Map?)?['code'] ?? ''}';
            final status = code.contains('rate_limit') ? 429 : (code.contains('server') ? 500 : 400);
            throw p.net.apiError(status, chunk.contains('"error"') ? chunk : jsonEncode({'error': j}));
        }
      }
    } on AiException catch (e) {
      if (!plain && !wrote && e.statusCode == 400 && OpenAIProvider.isReasoningModel(modelId)) throw _RetryPlain();
      rethrow;
    }

    yield StepFinish(
      finishReason: finish,
      usage: usage,
      providerData: {
        'openai': {
          'output': output,
          if (responseId != null) 'responseId': responseId,
        },
      },
    );
  }
}

class _RetryPlain implements Exception {}

/// OpenAI's image models through `/images/generations` and
/// `/images/edits`.
class OpenAIImagesModel implements ImageModel {
  OpenAIImagesModel(this.p, this.modelId);
  final OpenAIProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  bool get _gptImage => !modelId.startsWith('dall-e');

  /// An OpenAI size for an aspect ratio like `16:9`.
  String? sizeFor(String? aspectRatio) {
    if (aspectRatio == null) return null;
    final parts = aspectRatio.split(':');
    final w = parts.length == 2 ? double.tryParse(parts[0]) : null;
    final h = parts.length == 2 ? double.tryParse(parts[1]) : null;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    final ratio = w / h;
    final wide = modelId.startsWith('dall-e-3') ? '1792x1024' : '1536x1024';
    final tall = modelId.startsWith('dall-e-3') ? '1024x1792' : '1024x1536';
    if (ratio > 1.15) return wide;
    if (ratio < 0.87) return tall;
    return '1024x1024';
  }

  @override
  Future<ImageResult> generate(ImageRequest r, {CancelToken? cancelToken}) async {
    final size = r.size ?? sizeFor(r.aspectRatio);
    final options = Map<String, dynamic>.of(r.providerOptions)..remove(OpenAIOptions.key);
    final dynamic j;
    if (r.referenceImages.isNotEmpty) {
      j = p.net.json(await p.net.multipart(
        Uri.parse('${p.baseUrl}/images/edits'),
        headers: p.authHeaders(),
        fields: {
          'model': modelId,
          'prompt': r.prompt,
          'n': '${r.n}',
          if (size != null) 'size': size,
          if (!_gptImage) 'response_format': 'b64_json',
          for (final e in options.entries) e.key: e.value is String ? e.value as String : jsonEncode(e.value),
        },
        files: [
          for (var i = 0; i < r.referenceImages.length; i++)
            http.MultipartFile.fromBytes(_gptImage ? 'image[]' : 'image', r.referenceImages[i],
                filename: 'image$i.${GeneratedFile.extensionFor(sniffMediaType(r.referenceImages[i], fallback: 'image/png'))}'),
          if (r.mask != null) http.MultipartFile.fromBytes('mask', r.mask!, filename: 'mask.png'),
        ],
        timeout: const Duration(minutes: 5),
        cancelToken: cancelToken,
      ));
    } else {
      j = p.net.json(await p.net.post(
        Uri.parse('${p.baseUrl}/images/generations'),
        headers: p.authHeaders(),
        json: deepMerge({
          'model': modelId,
          'prompt': r.prompt,
          'n': r.n,
          if (size != null) 'size': size,
          if (!_gptImage) 'response_format': 'b64_json',
        }, options),
        timeout: const Duration(minutes: 5),
        cancelToken: cancelToken,
      ));
    }
    final images = <GeneratedFile>[];
    final format = j is Map ? j['output_format'] as String? : null;
    for (final d in ((j is Map ? j['data'] : null) as List? ?? const []).whereType<Map>()) {
      if (d['b64_json'] is String) {
        images.add(GeneratedFile.fromBase64(d['b64_json'] as String, mediaType: format == null ? null : 'image/$format'));
      } else if (d['url'] is String) {
        images.add(await downloadFile(p.net, d['url'] as String, cancelToken: cancelToken));
      }
    }
    if (images.isEmpty) throw AiException('OpenAI returned no image.', provider: p.id);
    final revised = j is Map ? ((j['data'] as List?)?.whereType<Map>().firstOrNull?['revised_prompt'] as String?) : null;
    return ImageResult(images, text: revised, usage: Usage.fromJson(j is Map ? j['usage'] : null));
  }
}

/// OpenAI's Files API.
class OpenAIFiles implements ProviderFiles {
  OpenAIFiles(this.p);
  final OpenAIProvider p;

  /// Uploads [bytes]. [purpose] is `user_data` for files sent in requests,
  /// `batch` for batch input.
  @override
  Future<ProviderFile> upload(Uint8List bytes,
      {required String filename, String? mediaType, String purpose = 'user_data', CancelToken? cancelToken}) async {
    final type = mediaType ?? sniffMediaType(bytes, fallback: 'application/octet-stream');
    final j = p.net.json(await p.net.multipart(
      Uri.parse('${p.baseUrl}/files'),
      headers: p.authHeaders(),
      fields: {'purpose': purpose},
      files: [http.MultipartFile.fromBytes('file', bytes, filename: filename, contentType: MediaType.parse(type))],
      timeout: const Duration(minutes: 5),
      cancelToken: cancelToken,
    )) as Map;
    return ProviderFile.fromJson(p.id, {'mime_type': type, ...j});
  }

  @override
  Future<List<ProviderFile>> list({CancelToken? cancelToken}) async {
    final j = p.net.json(await p.net.get(Uri.parse('${p.baseUrl}/files?limit=10000'), headers: p.authHeaders(), cancelToken: cancelToken)) as Map;
    return [for (final f in (j['data'] as List? ?? const []).whereType<Map>()) ProviderFile.fromJson(p.id, f)];
  }

  @override
  Future<void> delete(String id, {CancelToken? cancelToken}) async {
    p.net.ensureOk(await p.net.delete(Uri.parse('${p.baseUrl}/files/$id'), headers: p.authHeaders(), cancelToken: cancelToken));
  }

  /// A file's contents.
  Future<Uint8List> content(String id, {CancelToken? cancelToken}) async {
    final r = await p.net.get(Uri.parse('${p.baseUrl}/files/$id/content'),
        headers: p.authHeaders(), timeout: const Duration(minutes: 5), cancelToken: cancelToken);
    p.net.ensureOk(r);
    return r.bodyBytes;
  }
}

/// OpenAI's Batch API over the Responses endpoint.
///
/// ```dart
/// final job = await ai.openAI.batches.create([
///   BatchRequest.prompt('q1', modelId: 'gpt-6-luna', prompt: 'Capital of France?'),
/// ]);
/// final results = await ai.openAI.batches.wait(job.id);
/// ```
class OpenAIBatches extends ProviderBatches {
  OpenAIBatches(this.p);
  final OpenAIProvider p;

  @override
  Future<BatchJob> create(List<BatchRequest> requests, {CancelToken? cancelToken}) async {
    final lines = [
      for (final r in requests)
        jsonEncode({
          'custom_id': r.customId,
          'method': 'POST',
          'url': '/v1/responses',
          'body': Map<String, dynamic>.of(p.responsesBody(r.modelId, r.request))
            ..remove('stream')
            ..remove('stream_options'),
        }),
    ];
    final file = await p.files.upload(Uint8List.fromList(utf8.encode('${lines.join('\n')}\n')),
        filename: 'batch.jsonl', mediaType: 'application/jsonl', purpose: 'batch', cancelToken: cancelToken);
    final j = p.net.json(await p.net.post(Uri.parse('${p.baseUrl}/batches'),
        headers: p.authHeaders(),
        json: {'input_file_id': file.id, 'endpoint': '/v1/responses', 'completion_window': '24h'},
        cancelToken: cancelToken));
    return job(j as Map);
  }

  @override
  Future<BatchJob> get(String id, {CancelToken? cancelToken}) async =>
      job(p.net.json(await p.net.get(Uri.parse('${p.baseUrl}/batches/$id'), headers: p.authHeaders(), cancelToken: cancelToken)) as Map);

  @override
  Future<BatchJob> cancel(String id, {CancelToken? cancelToken}) async =>
      job(p.net.json(await p.net.post(Uri.parse('${p.baseUrl}/batches/$id/cancel'), headers: p.authHeaders(), cancelToken: cancelToken)) as Map);

  @override
  Future<List<BatchResult>> results(String id, {CancelToken? cancelToken}) async {
    final b = await get(id, cancelToken: cancelToken);
    final out = <BatchResult>[];
    for (final key in const ['output_file_id', 'error_file_id']) {
      final fid = b.raw[key];
      if (fid is! String) continue;
      final text = utf8.decode(await p.files.content(fid, cancelToken: cancelToken));
      for (final line in const LineSplitter().convert(text)) {
        if (line.trim().isNotEmpty) out.add(result(jsonDecode(line) as Map));
      }
    }
    return out;
  }

  static BatchResult result(Map j) {
    final res = (j['response'] as Map?) ?? const {};
    final body = (res['body'] as Map?) ?? const {};
    final err = j['error'] ?? body['error'];
    final status = (res['status_code'] as num?)?.toInt() ?? 0;
    if (err != null || status >= 400) {
      return BatchResult(
          customId: '${j['custom_id']}', error: err is Map ? '${err['message'] ?? err}' : '${err ?? 'HTTP $status'}', raw: Map<String, dynamic>.from(j));
    }
    final text = [
      for (final item in (body['output'] as List? ?? const []).whereType<Map>())
        if (item['type'] == 'message')
          for (final c in (item['content'] as List? ?? const []).whereType<Map>())
            if (c['type'] == 'output_text') '${c['text']}',
    ].join();
    return BatchResult(customId: '${j['custom_id']}', text: text, usage: Usage.fromJson(body['usage']), raw: Map<String, dynamic>.from(j));
  }

  BatchJob job(Map j) {
    final c = (j['request_counts'] as Map?) ?? const {};
    int n(Object? v) => (v as num?)?.toInt() ?? 0;
    final status = switch ('${j['status']}') {
      'validating' || 'in_progress' || 'finalizing' => BatchStatus.running,
      'cancelling' => BatchStatus.canceling,
      'completed' => BatchStatus.done,
      'expired' => BatchStatus.expired,
      'cancelled' => BatchStatus.canceled,
      _ => BatchStatus.failed,
    };
    final created = j['created_at'];
    return BatchJob(
      id: '${j['id']}',
      provider: p.id,
      status: status,
      total: n(c['total']),
      succeeded: n(c['completed']),
      failed: n(c['failed']),
      createdAt: created is num ? DateTime.fromMillisecondsSinceEpoch(created.toInt() * 1000, isUtc: true) : null,
      raw: Map<String, dynamic>.from(j),
    );
  }
}
