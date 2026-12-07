import 'dart:typed_data';

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/media.dart';
import '../core/models.dart';
import '../core/stream_parts.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// Groq: very fast inference of open models (GPT-OSS, Llama, Qwen…),
/// Whisper transcription and Orpheus speech, with your Groq key (`gsk_…`).
///
/// ```dart
/// final ai = OmniAI(groqKey: 'gsk_…');
/// await ai.ask('Hi!', model: 'groq:openai/gpt-oss-120b');
/// ```
///
/// Groq speaks the OpenAI Chat Completions API; this provider adds what
/// differs:
/// - `reasoning:` becomes the `reasoning_effort` each model takes (GPT-OSS:
///   low to high; Qwen: none to high; Muse Spark: low to xhigh), and
///   thinking arrives as [ReasoningDelta]s, not `<think>` tags in the text.
/// - JSON output with a schema (`generateObject`) is asked for without
///   streaming, which Groq requires, and falls back to JSON mode on models
///   without schema support.
/// - Orpheus speech: long text is split into Groq's 200-character pieces
///   and joined into one WAV; `instructions` become a vocal direction
///   (`[cheerful]`).
/// - The model list carries context windows and output limits.
class GroqProvider extends OpenAICompatibleProvider {
  GroqProvider({super.apiKey, super.baseUrl = defaultBaseUrl, super.headers, super.httpClient})
      : super(
          id: 'groq',
          name: 'Groq',
          supportedTypes: const {ModelType.text, ModelType.speech, ModelType.transcription},
        );

  static const defaultBaseUrl = 'https://api.groq.com/openai/v1';

  /// Voices of the Orpheus speech models.
  static const englishVoices = ['autumn', 'diana', 'hannah', 'austin', 'daniel', 'troy'];
  static const arabicVoices = ['abdullah', 'fahad', 'sultan', 'lulwa', 'noura', 'aisha'];

  @override
  String get apiKeyUrl => 'https://console.groq.com/keys';
  @override
  String get docsUrl => 'https://console.groq.com/docs';
  @override
  String get modelsDevId => 'groq';

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'openai/gpt-oss-120b',
        ModelType.transcription: 'whisper-large-v3-turbo',
        ModelType.speech: 'canopylabs/orpheus-v1-english',
      };

  @override
  LanguageModel languageModel(String modelId) => GroqChatModel(this, modelId);
  @override
  SpeechModel speechModel(String modelId) => GroqSpeechModel(this, modelId);

  /// Whether [modelId] thinks before answering.
  static bool isReasoningModel(String modelId) =>
      RegExp(r'gpt-oss|qwen3|qwq|deepseek-r1|minimax|muse-spark|kimi-k2-thinking').hasMatch(modelId.toLowerCase());

  /// The `reasoning_effort` value [modelId] takes for [effort], or null to
  /// leave it out.
  static String? effortFor(String modelId, ReasoningEffort effort) {
    final id = modelId.toLowerCase();
    String clamp(Set<String> allowed, String fallback) => allowed.contains(effort.name) ? effort.name : fallback;
    if (id.contains('gpt-oss')) {
      return switch (effort) {
        ReasoningEffort.none || ReasoningEffort.minimal => 'low',
        ReasoningEffort.xhigh => 'high',
        _ => effort.name,
      };
    }
    if (id.contains('qwen')) return effort == ReasoningEffort.minimal ? 'low' : clamp({'none', 'low', 'medium', 'high'}, 'high');
    if (id.contains('muse-spark')) {
      return effort == ReasoningEffort.none || effort == ReasoningEffort.minimal ? 'low' : effort.name;
    }
    return null;
  }

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) {
    if (!isReasoningModel(modelId)) return const {};
    final value = effort == null ? null : effortFor(modelId, effort);
    return {
      if (value != null) 'reasoning_effort': value,
      // GPT-OSS always returns reasoning in its own field; the others put
      // it in the text as <think> tags unless asked for it parsed.
      if (!modelId.contains('gpt-oss')) 'reasoning_format': effort == ReasoningEffort.none ? 'hidden' : 'parsed',
    };
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/models'), headers: authHeaders(), cancelToken: cancelToken));
    final out = <ModelInfo>[];
    for (final m in ((j is Map ? j['data'] : j) as List? ?? const []).whereType<Map>()) {
      final mid = '${m['id'] ?? ''}';
      if (mid.isEmpty || m['active'] == false) continue;
      final type = modelType(mid);
      if (type == null) continue;
      final owner = m['owned_by'] as String?;
      out.add(ModelInfo(
        provider: id,
        modelId: mid,
        name: mid.contains('/') ? mid.split('/').last : mid,
        lab: mid.contains('/') ? mid.split('/').first : owner?.toLowerCase(),
        types: {type},
        contextWindow: (m['context_window'] as num?)?.toInt(),
        maxOutput: (m['max_completion_tokens'] as num?)?.toInt(),
        reasoning: type == ModelType.text && isReasoningModel(mid),
        toolCall: type == ModelType.text,
        openWeights: true,
        voices: type == ModelType.speech ? (mid.contains('arabic') ? arabicVoices : englishVoices) : const [],
        extra: {if (owner != null) 'owned_by': owner},
      ));
    }
    return out;
  }

  /// What a model id is for, or null for safety classifiers.
  static ModelType? modelType(String modelId) {
    final id = modelId.toLowerCase();
    if (id.contains('prompt-guard') || id.contains('llama-guard')) return null;
    if (id.contains('whisper') || id.contains('transcribe')) return ModelType.transcription;
    if (id.contains('orpheus') || id.contains('tts')) return ModelType.speech;
    return ModelType.text;
  }

  @override
  Future<List<Voice>> listVoices({String? modelId, String? language, CancelToken? cancelToken}) async {
    final arabic = modelId != null ? modelId.contains('arabic') : language?.startsWith('ar') ?? false;
    return [
      for (final v in arabic ? arabicVoices : englishVoices)
        Voice(id: v, name: v[0].toUpperCase() + v.substring(1), provider: id, language: arabic ? 'ar-SA' : 'en'),
    ];
  }
}

/// A chat model on Groq. Requests with a JSON schema go without
/// streaming, which Groq's structured output requires.
class GroqChatModel extends OpenAIChatModel {
  GroqChatModel(GroqProvider super.p, super.modelId);

  @override
  Stream<StreamPart> stream(LanguageModelRequest request, {CancelToken? cancelToken}) async* {
    if (request.responseFormat?.schema == null || request.tools.isNotEmpty) {
      yield* super.stream(request, cancelToken: cancelToken);
      return;
    }
    Map<String, dynamic> j;
    try {
      j = await _once(request, cancelToken, jsonMode: false);
    } on AiException catch (e) {
      // Models without schema support take plain JSON mode; the schema is
      // in the prompt already.
      if (e.statusCode != 400) rethrow;
      j = await _once(request, cancelToken, jsonMode: true);
    }
    final choices = j['choices'];
    final first = choices is List && choices.isNotEmpty ? choices.first as Map : const {};
    final message = (first['message'] as Map?) ?? const {};
    final thinking = message['reasoning'];
    if (thinking is String && thinking.isNotEmpty) yield ReasoningDelta(thinking);
    final content = message['content'];
    if (content is String && content.isNotEmpty) yield TextDelta(content);
    yield StepFinish(finishReason: FinishReason.parse(first['finish_reason'] as String?), usage: Usage.fromJson(j['usage']));
  }

  Future<Map<String, dynamic>> _once(LanguageModelRequest r, CancelToken? token, {required bool jsonMode}) async {
    final body = p.chatBody(modelId, r, stream: false)..remove('stream_options');
    if (jsonMode) body['response_format'] = {'type': 'json_object'};
    // reasoning_format `raw` is refused with JSON output.
    if (body['reasoning_format'] == 'raw') body['reasoning_format'] = 'parsed';
    final res = p.net.json(await p.net.post(
      Uri.parse(p.chatUrl),
      headers: {...p.authHeaders(), ...r.headers},
      json: body,
      timeout: p.connectTimeout,
      cancelToken: token,
    ));
    return res is Map ? Map<String, dynamic>.from(res) : const {};
  }
}

/// Orpheus speech on Groq: WAV only, at most 200 characters a request, so
/// longer text is sent in pieces and joined.
class GroqSpeechModel implements SpeechModel {
  GroqSpeechModel(this.p, this.modelId);
  final GroqProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  /// Groq's limit per request.
  static const maxChars = 200;

  bool get _english => !modelId.contains('arabic');

  @override
  Future<GeneratedFile> speak(SpeechRequest r, {CancelToken? cancelToken}) async {
    final direction = r.instructions == null || !_english ? '' : '[${r.instructions!.replaceAll(RegExp(r'[\[\]]'), '').trim()}] ';
    final pieces = split(r.text, maxChars - direction.length);
    if (pieces.isEmpty) throw AiException('There is nothing to say.', provider: p.id);
    final clips = <Uint8List>[];
    for (final piece in pieces) {
      final res = await p.net.post(
        Uri.parse('${p.baseUrl}/audio/speech'),
        headers: p.authHeaders(),
        json: {
          'model': modelId,
          'input': '$direction$piece',
          'voice': r.voice ?? (_english ? 'autumn' : 'noura'),
          'response_format': r.outputFormat ?? 'wav',
          ...r.providerOptions,
        },
        cancelToken: cancelToken,
      );
      p.net.ensureOk(res);
      clips.add(res.bodyBytes);
    }
    final audio = clips.length == 1 ? clips.single : joinWavs(clips);
    return GeneratedFile(audio, mediaType: sniffMediaType(audio, fallback: 'audio/wav'));
  }

  /// [text] in pieces of at most [max] characters, broken at sentence ends,
  /// then commas, then spaces.
  static List<String> split(String text, int max) {
    final out = <String>[];
    var rest = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    while (rest.length > max) {
      final window = rest.substring(0, max + 1);
      int cut = -1;
      for (final marks in const [r'[.!?…]\s', r'[,;:]\s', r'\s']) {
        final matches = RegExp(marks).allMatches(window).toList();
        if (matches.isNotEmpty && matches.last.start > max ~/ 3) {
          cut = matches.last.start + 1;
          break;
        }
      }
      if (cut <= 0) cut = max;
      out.add(rest.substring(0, cut).trim());
      rest = rest.substring(cut).trim();
    }
    if (rest.isNotEmpty) out.add(rest);
    return out;
  }

  /// Joins WAV clips of the same format into one. Clips it can't read are
  /// left out; if none can be read, the first is returned.
  static Uint8List joinWavs(List<Uint8List> clips) {
    ({int rate, int channels, int bits, Uint8List pcm})? read(Uint8List b) {
      if (b.length < 12 || String.fromCharCodes(b.sublist(0, 4)) != 'RIFF' || String.fromCharCodes(b.sublist(8, 12)) != 'WAVE') {
        return null;
      }
      final d = ByteData.sublistView(b);
      int? rate, channels, bits;
      var i = 12;
      while (i + 8 <= b.length) {
        final tag = String.fromCharCodes(b.sublist(i, i + 4));
        var size = d.getUint32(i + 4, Endian.little);
        final start = i + 8;
        if (tag == 'fmt ' && start + 16 <= b.length) {
          channels = d.getUint16(start + 2, Endian.little);
          rate = d.getUint32(start + 4, Endian.little);
          bits = d.getUint16(start + 14, Endian.little);
        } else if (tag == 'data') {
          // Streamed WAVs may say 0 or 0xFFFFFFFF; take what is there.
          if (size == 0 || start + size > b.length) size = b.length - start;
          if (rate == null || channels == null || bits == null) return null;
          return (rate: rate, channels: channels, bits: bits, pcm: Uint8List.sublistView(b, start, start + size));
        }
        i = start + size + (size.isOdd ? 1 : 0);
      }
      return null;
    }

    final parsed = clips.map(read).whereType<({int rate, int channels, int bits, Uint8List pcm})>().toList();
    if (parsed.isEmpty) return clips.first;
    final f = parsed.first;
    final same = parsed.where((c) => c.rate == f.rate && c.channels == f.channels && c.bits == f.bits);
    final pcm = BytesBuilder(copy: false);
    for (final c in same) {
      pcm.add(c.pcm);
    }
    return pcmToWav(pcm.takeBytes(), sampleRate: f.rate, channels: f.channels, bitsPerSample: f.bits);
  }
}
