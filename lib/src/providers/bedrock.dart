import 'dart:convert';

import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/aws.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/messages.dart';
import '../core/models.dart';
import '../core/stream_parts.dart';
import '../core/tools.dart';
import '../core/usage.dart';
import 'anthropic.dart' show ClaudeModelTraits;
import 'openai_compatible.dart' show parseToolArgs;
import 'provider.dart';

/// Amazon Bedrock: Claude, Amazon Nova, Llama, Mistral, DeepSeek, GPT-OSS
/// and more through one AWS account, with the Converse API.
///
/// ```dart
/// // A Bedrock API key…
/// final ai = OmniAI(bedrockKey: 'ABSK…', bedrockRegion: 'us-east-1');
/// // …or IAM access keys: 'AKIA…:secret' (add ':session-token' for temporary ones).
/// await ai.ask('Hi', model: 'bedrock:amazon.nova-pro-v1:0');
/// await ai.ask('Hi', model: 'bedrock:us.anthropic.claude-sonnet-4-5-20250929-v1:0');
/// ```
///
/// Streams text, thinking and tool calls; images and documents go in as
/// attachments. `reasoning:` turns on Claude's thinking (budget or
/// adaptive, by model) and GPT-OSS's effort. `generateObject` works through
/// a forced tool. Titan and Cohere embeddings are supported.
///
/// Models that are only offered through cross-region inference profiles
/// need the `us.` / `eu.` / `apac.` prefix; [listModels] adds it.
class BedrockProvider extends AiProvider implements HasApiKey, HasEndpoint {
  BedrockProvider({this.apiKey, String region = 'us-east-1', http.Client? httpClient})
      : region = region.trim().isEmpty ? 'us-east-1' : region.trim(),
        net = AiHttp(provider: 'Amazon Bedrock', client: httpClient);

  /// A Bedrock API key, or `ACCESS_KEY_ID:SECRET[:SESSION_TOKEN]`.
  @override
  String? apiKey;

  /// e.g. `us-east-1`, `eu-central-1`.
  String region;
  final AiHttp net;

  @override
  String get endpoint => region;
  @override
  set endpoint(String value) => region = value.trim().isEmpty ? 'us-east-1' : value.trim();
  @override
  String get endpointLabel => 'Region';
  @override
  String get endpointHint => 'us-east-1';

  @override
  String get id => 'bedrock';
  @override
  String get name => 'Amazon Bedrock';
  @override
  String get apiKeyUrl => 'https://console.aws.amazon.com/bedrock/home#/api-keys';
  @override
  String get docsUrl => 'https://docs.aws.amazon.com/bedrock/latest/userguide/conversation-inference.html';
  @override
  String get modelsDevId => 'amazon-bedrock';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.text, ModelType.embedding};

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'amazon.nova-pro-v1:0',
        ModelType.embedding: 'amazon.titan-embed-text-v2:0',
      };

  String get runtimeUrl => 'https://bedrock-runtime.$region.amazonaws.com';
  String get controlUrl => 'https://bedrock.$region.amazonaws.com';

  /// A signed (or bearer) request to Bedrock with a JSON body.
  http.Request request(String method, Uri url, {Object? json, Map<String, String> extra = const {}}) {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    final body = json == null ? <int>[] : utf8.encode(jsonEncode(json));
    final headers = <String, String>{
      if (json != null) 'content-type': 'application/json',
      'accept': extra['accept'] ?? 'application/json',
    };
    final creds = AwsCredentials.tryParse(key);
    final service = url.host.startsWith('bedrock-runtime') ? 'bedrock' : 'bedrock';
    final auth = creds == null
        ? {'Authorization': 'Bearer $key'}
        : sigV4Headers(method: method, url: url, headers: headers, body: body, credentials: creds, region: region, service: service);
    return http.Request(method, url)
      ..headers.addAll({...headers, ...auth})
      ..bodyBytes = body;
  }

  /// The URL of an action on [modelId] (`converse-stream`, `invoke`…).
  Uri modelUrl(String modelId, String action) => Uri.parse('$runtimeUrl/model/${Uri.encodeComponent(modelId)}/$action');

  @override
  LanguageModel languageModel(String modelId) => BedrockChatModel(this, modelId);
  @override
  EmbeddingModel embeddingModel(String modelId) => BedrockEmbeddingModel(this, modelId);

  /// The cross-region prefix for this region: `us`, `eu` or `apac`.
  String get geo => region.startsWith('eu') ? 'eu' : (region.startsWith('ap') ? 'apac' : 'us');

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.sendRequest(request('GET', Uri.parse('$controlUrl/foundation-models')), cancelToken: cancelToken)) as Map;
    final out = <ModelInfo>[];
    for (final m in (j['modelSummaries'] as List? ?? const []).whereType<Map>()) {
      final mid = '${m['modelId'] ?? ''}';
      final outputs = [for (final x in (m['outputModalities'] as List? ?? const [])) '$x'];
      final inputs = [for (final x in (m['inputModalities'] as List? ?? const [])) '$x'.toLowerCase()];
      final kinds = [for (final x in (m['inferenceTypesSupported'] as List? ?? const [])) '$x'];
      final lifecycle = (m['modelLifecycle'] as Map?)?['status'];
      if (mid.isEmpty || lifecycle == 'LEGACY' || kinds.isEmpty) continue;
      final ModelType type;
      if (outputs.contains('EMBEDDING')) {
        type = ModelType.embedding;
      } else if (outputs.contains('TEXT') && m['responseStreamingSupported'] != false) {
        type = ModelType.text;
      } else {
        continue;
      }
      final profileOnly = !kinds.contains('ON_DEMAND');
      out.add(ModelInfo(
        provider: id,
        modelId: profileOnly ? '$geo.$mid' : mid,
        name: '${m['modelName'] ?? mid}',
        lab: '${m['providerName'] ?? ''}'.toLowerCase(),
        types: {type},
        inputModalities: inputs.isEmpty ? const ['text'] : inputs,
        attachment: inputs.contains('image'),
        toolCall: type == ModelType.text,
        reasoning: mid.contains('claude') || mid.contains('deepseek.r1') || mid.contains('gpt-oss'),
      ));
    }
    return out;
  }

  @override
  Future<String?> verify() async {
    try {
      await listModels();
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }

  // ------------------------------------------------------------ converse

  /// The Converse body for [modelId].
  Map<String, dynamic> converseBody(String modelId, LanguageModelRequest r) {
    final system = <Map<String, dynamic>>[
      for (final m in r.messages.where((m) => m.role == Role.system)) {'text': m.text},
    ];
    var tools = [...r.tools];
    var choice = r.toolChoice;
    final rf = r.responseFormat;
    var jsonTool = false;
    if (rf != null) {
      if (rf.schema != null && r.tools.isEmpty) {
        // No schema option in Converse: a forced tool returns the object.
        tools = [Tool(name: jsonToolName, description: rf.description ?? 'Return the answer.', parametersJson: rf.schema)];
        choice = const ToolChoice.tool(jsonToolName);
        jsonTool = true;
      } else {
        system.add({
          'text': rf.schema == null
              ? 'Reply with one JSON object only: no prose, no code fences.'
              : 'Reply with one JSON object only, matching this JSON Schema:\n${jsonEncode(rf.schema)}',
        });
      }
    }

    var maxTokens = r.maxOutputTokens;
    final extra = <String, dynamic>{};
    var sampling = true;
    final e = r.reasoning;
    final lower = modelId.toLowerCase();
    if (lower.contains('claude')) {
      final t = ClaudeModelTraits.of(modelId);
      maxTokens ??= t.defaultMaxTokens;
      if (e != null && e != ReasoningEffort.none && !jsonTool) {
        if (t.budgetThinking) {
          final budget = switch (e) {
            ReasoningEffort.minimal => 1024,
            ReasoningEffort.low => 2048,
            ReasoningEffort.medium => 8192,
            ReasoningEffort.high => 16384,
            _ => 32000,
          };
          if (maxTokens <= budget) maxTokens = budget + 4096;
          extra['thinking'] = {'type': 'enabled', 'budget_tokens': budget};
        } else {
          extra['thinking'] = {'type': 'adaptive'};
          if (t.supportsEffort) {
            extra['output_config'] = {
              'effort': switch (e) {
                ReasoningEffort.minimal || ReasoningEffort.low => 'low',
                ReasoningEffort.medium => 'medium',
                ReasoningEffort.xhigh => t.supportsXhigh ? 'xhigh' : 'high',
                _ => 'high',
              },
            };
          }
        }
        sampling = false;
      } else if (e == ReasoningEffort.none && t.thinksByDefault && !t.alwaysThinks) {
        extra['thinking'] = {'type': t.betweenToolsOnly ? 'between_tools' : 'disabled'};
      }
    } else if (lower.contains('gpt-oss') && e != null) {
      extra['reasoning_effort'] = switch (e) {
        ReasoningEffort.none || ReasoningEffort.minimal || ReasoningEffort.low => 'low',
        ReasoningEffort.medium => 'medium',
        _ => 'high',
      };
    }

    final inference = <String, dynamic>{
      if (maxTokens != null) 'maxTokens': maxTokens,
      if (sampling && r.temperature != null) 'temperature': r.temperature,
      if (sampling && r.topP != null) 'topP': r.topP,
      if (r.stopSequences != null && r.stopSequences!.isNotEmpty) 'stopSequences': r.stopSequences,
    };
    final hasToolHistory = r.messages.any((m) => m.toolCalls.isNotEmpty || m.toolResults.isNotEmpty);
    final body = <String, dynamic>{
      'messages': messagesJson(r.messages),
      if (system.isNotEmpty) 'system': system,
      if (inference.isNotEmpty) 'inferenceConfig': inference,
      if (tools.isNotEmpty || hasToolHistory)
        'toolConfig': {
          'tools': [
            for (final t in tools)
              {
                'toolSpec': {
                  'name': t.name,
                  'description': t.description,
                  'inputSchema': {'json': t.parameters},
                },
              },
            // Converse needs a tool list whenever the history has tool use.
            if (tools.isEmpty)
              {
                'toolSpec': {
                  'name': 'noop',
                  'description': 'Unused.',
                  'inputSchema': {
                    'json': {'type': 'object', 'properties': <String, dynamic>{}},
                  },
                },
              },
          ],
          if (choice != null && tools.isNotEmpty && choice.kind != 'none')
            'toolChoice': switch (choice.kind) {
              'required' => {'any': <String, dynamic>{}},
              'tool' => {
                  'tool': {'name': choice.toolName},
                },
              _ => {'auto': <String, dynamic>{}},
            },
        },
      if (extra.isNotEmpty) 'additionalModelRequestFields': extra,
    };
    final options = r.providerOptions['bedrock'];
    return deepMerge(body, options is Map<String, dynamic> ? options : const {});
  }

  /// The tool name used for JSON output.
  static const jsonToolName = 'json_output';

  /// Messages in Converse form: user and assistant turns alternating, tool
  /// results in user turns, files as image or document blocks.
  List<Map<String, dynamic>> messagesJson(List<Message> messages) {
    final out = <Map<String, dynamic>>[];
    void add(String role, List<Map<String, dynamic>> content) {
      if (content.isEmpty) return;
      if (out.isNotEmpty && out.last['role'] == role) {
        (out.last['content'] as List).addAll(content);
      } else {
        out.add({'role': role, 'content': content});
      }
    }

    for (final m in messages) {
      switch (m.role) {
        case Role.system:
          break;
        case Role.user:
          add('user', [
            for (final p in m.parts)
              if (p is TextPart && p.text.isNotEmpty) {'text': p.text} else if (p is FilePart && p.bytes != null) fileJson(p),
          ]);
        case Role.assistant:
          final raw = (m.providerData?['bedrock'] as Map?)?['content'];
          if (raw is List && raw.isNotEmpty) {
            add('assistant', [for (final b in raw) Map<String, dynamic>.from(b as Map)]);
            continue;
          }
          add('assistant', [
            if (m.text.isNotEmpty) {'text': m.text},
            for (final c in m.toolCalls)
              {
                'toolUse': {'toolUseId': c.id, 'name': c.name, 'input': c.input},
              },
          ]);
        case Role.tool:
          add('user', [
            for (final r in m.toolResults)
              {
                'toolResult': {
                  'toolUseId': r.toolCallId,
                  'content': [
                    {'text': r.outputText},
                  ],
                  if (r.isError) 'status': 'error',
                },
              },
          ]);
      }
    }
    return out;
  }

  /// A file as an image or document block.
  static Map<String, dynamic> fileJson(FilePart p) {
    final ext = p.mediaType.split('/').last.toLowerCase();
    if (p.isImage) {
      return {
        'image': {
          'format': ext == 'jpg' ? 'jpeg' : (const {'png', 'jpeg', 'gif', 'webp'}.contains(ext) ? ext : 'png'),
          'source': {'bytes': p.base64},
        },
      };
    }
    final format = switch (p.mediaType) {
      'application/pdf' => 'pdf',
      'text/csv' => 'csv',
      'text/html' => 'html',
      'text/markdown' => 'md',
      'application/msword' => 'doc',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document' => 'docx',
      'application/vnd.ms-excel' => 'xls',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' => 'xlsx',
      _ => 'txt',
    };
    final base = (p.filename ?? 'document').replaceAll(RegExp(r'\.[^.]+$'), '');
    final name = base.replaceAll(RegExp(r'[^A-Za-z0-9 \-()\[\]]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    return {
      'document': {
        'format': format,
        'name': name.isEmpty ? 'document' : name,
        'source': {'bytes': p.base64},
      },
    };
  }
}

/// A chat model through Bedrock's `converse-stream`.
class BedrockChatModel implements LanguageModel {
  BedrockChatModel(this.p, this.modelId);
  final BedrockProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Stream<StreamPart> stream(LanguageModelRequest r, {CancelToken? cancelToken}) async* {
    final body = p.converseBody(modelId, r);
    final jsonTool = (body['toolConfig'] as Map?)?['toolChoice'] is Map &&
        ((body['toolConfig'] as Map)['toolChoice'] as Map)['tool']?['name'] == BedrockProvider.jsonToolName;
    final req = p.request('POST', p.modelUrl(modelId, 'converse-stream'), json: body, extra: const {'accept': 'application/vnd.amazon.eventstream'});

    final blocks = <int, Map<String, dynamic>>{};
    final args = <int, StringBuffer>{};
    var finish = FinishReason.unknown;
    var usage = const Usage();

    await for (final ev in awsEventStream(p.net.bytes(req, cancelToken: cancelToken))) {
      if (ev.messageType == 'exception' || ev.messageType == 'error') {
        final msg = '${ev.json['message'] ?? ev.json['Message'] ?? ev.exceptionType}';
        throw AiException('Amazon Bedrock: $msg', provider: p.id, statusCode: ev.exceptionType == 'throttlingException' ? 429 : 400);
      }
      final j = ev.json;
      final index = (j['contentBlockIndex'] as num?)?.toInt() ?? 0;
      switch (ev.eventType) {
        case 'contentBlockStart':
          final tool = (j['start'] as Map?)?['toolUse'];
          if (tool is Map) {
            blocks[index] = {
              'toolUse': {'toolUseId': tool['toolUseId'], 'name': tool['name']},
            };
            args[index] = StringBuffer();
            if (!jsonTool) yield ToolCallStart(id: '${tool['toolUseId']}', name: '${tool['name']}');
          }
        case 'contentBlockDelta':
          final d = (j['delta'] as Map?) ?? const {};
          if (d['text'] is String) {
            final b = blocks.putIfAbsent(index, () => {'text': ''});
            b['text'] = '${b['text'] ?? ''}${d['text']}';
            yield TextDelta(d['text'] as String);
          } else if (d['toolUse'] is Map) {
            final piece = '${(d['toolUse'] as Map)['input'] ?? ''}';
            args.putIfAbsent(index, StringBuffer.new).write(piece);
            if (jsonTool) {
              yield TextDelta(piece);
            } else {
              final id = ((blocks[index]?['toolUse'] as Map?)?['toolUseId']) ?? '';
              yield ToolInputDelta(id: '$id', delta: piece);
            }
          } else if (d['reasoningContent'] is Map) {
            final rc = d['reasoningContent'] as Map;
            final b = blocks.putIfAbsent(index, () => {'reasoningContent': <String, dynamic>{'reasoningText': <String, dynamic>{'text': ''}}});
            final text = ((b['reasoningContent'] as Map)['reasoningText'] ??= <String, dynamic>{'text': ''}) as Map;
            if (rc['text'] is String) {
              text['text'] = '${text['text'] ?? ''}${rc['text']}';
              yield ReasoningDelta(rc['text'] as String);
            }
            if (rc['signature'] is String) text['signature'] = '${text['signature'] ?? ''}${rc['signature']}';
            if (rc['redactedContent'] != null) {
              b['reasoningContent'] = {'redactedContent': rc['redactedContent']};
            }
          }
        case 'messageStop':
          finish = switch ('${j['stopReason']}') {
            'end_turn' || 'stop_sequence' => FinishReason.stop,
            'tool_use' => jsonTool ? FinishReason.stop : FinishReason.toolCalls,
            'max_tokens' => FinishReason.length,
            'guardrail_intervened' || 'content_filtered' => FinishReason.contentFilter,
            final s => FinishReason.parse(s),
          };
        case 'metadata':
          final u = (j['usage'] as Map?) ?? const {};
          int n(Object? v) => (v as num?)?.toInt() ?? 0;
          usage = Usage(
            inputTokens: n(u['inputTokens']) + n(u['cacheReadInputTokens']) + n(u['cacheWriteInputTokens']),
            outputTokens: n(u['outputTokens']),
            cachedInputTokens: n(u['cacheReadInputTokens']),
          );
      }
    }

    final ordered = blocks.keys.toList()..sort();
    final content = <Map<String, dynamic>>[];
    for (final i in ordered) {
      final b = blocks[i]!;
      final tool = b['toolUse'];
      if (tool is Map) {
        final input = parseToolArgs(args[i]?.toString() ?? '');
        tool['input'] = input;
        if (!jsonTool) yield ToolCall(ToolCallPart(id: '${tool['toolUseId']}', name: '${tool['name']}', input: input));
      }
      content.add(b);
    }
    yield StepFinish(
      finishReason: finish,
      usage: usage,
      providerData: jsonTool || content.isEmpty
          ? null
          : {
              'bedrock': {'content': content},
            },
    );
  }
}

/// Embeddings through `invoke`: Titan one text at a time, Cohere in batches.
class BedrockEmbeddingModel implements EmbeddingModel {
  BedrockEmbeddingModel(this.p, this.modelId);
  final BedrockProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<EmbeddingResult> embed(List<String> values, {int? dimensions, CancelToken? cancelToken}) async {
    if (modelId.contains('cohere.')) {
      final out = <List<double>>[];
      for (var i = 0; i < values.length; i += 96) {
        final batch = values.sublist(i, i + 96 > values.length ? values.length : i + 96);
        final j = p.net.json(await p.net.sendRequest(
            p.request('POST', p.modelUrl(modelId, 'invoke'), json: {'texts': batch, 'input_type': 'search_document'}),
            cancelToken: cancelToken)) as Map;
        final e = j['embeddings'];
        final list = e is Map ? e['float'] : e;
        for (final v in (list as List)) {
          out.add([for (final x in v as List) (x as num).toDouble()]);
        }
      }
      return EmbeddingResult(out);
    }
    final out = <List<double>>[];
    var tokens = 0;
    for (final v in values) {
      final j = p.net.json(await p.net.sendRequest(
          p.request('POST', p.modelUrl(modelId, 'invoke'), json: {'inputText': v, if (dimensions != null) 'dimensions': dimensions}),
          cancelToken: cancelToken)) as Map;
      out.add([for (final x in j['embedding'] as List) (x as num).toDouble()]);
      tokens += (j['inputTextTokenCount'] as num?)?.toInt() ?? 0;
    }
    return EmbeddingResult(out, usage: Usage(inputTokens: tokens));
  }
}
