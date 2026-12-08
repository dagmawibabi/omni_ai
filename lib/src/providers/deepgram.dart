import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/media.dart';
import '../core/models.dart';
import 'groq.dart' show GroqSpeechModel;
import 'provider.dart';

/// Deepgram with your Deepgram key: Nova transcription (fast, accurate,
/// with speakers and languages) and Aura text to speech.
///
/// ```dart
/// final ai = OmniAI(deepgramKey: '…');
/// final words = await ai.transcribe(audio: bytes, model: 'deepgram:nova-3');
/// await ai.speak('Hello!', model: 'deepgram:aura-2', voice: 'thalia');
/// ```
///
/// Aura voices are part of the model id (`aura-2-thalia-en`); `aura-2`
/// with `voice: 'thalia'` means the same. Text over Deepgram's 2,000
/// characters is sent in pieces and joined.
class DeepgramProvider extends AiProvider implements HasApiKey {
  DeepgramProvider({this.apiKey, this.baseUrl = 'https://api.deepgram.com/v1', http.Client? httpClient})
      : net = AiHttp(provider: 'Deepgram', client: httpClient);

  @override
  String? apiKey;
  final String baseUrl;
  final AiHttp net;

  /// Aura 2 English voices.
  static const voices = [
    'thalia', 'andromeda', 'helena', 'apollo', 'arcas', 'aries', 'asteria', 'athena', 'atlas', 'aurora', //
    'callista', 'cora', 'cordelia', 'delia', 'draco', 'electra', 'harmonia', 'hera', 'hermes', 'hyperion',
    'iris', 'janus', 'juno', 'jupiter', 'luna', 'mars', 'minerva', 'neptune', 'odysseus', 'ophelia',
    'orion', 'orpheus', 'pandora', 'phoebe', 'pluto', 'saturn', 'selene', 'theia', 'vesta', 'zeus',
  ];

  @override
  String get id => 'deepgram';
  @override
  String get name => 'Deepgram';
  @override
  String get apiKeyUrl => 'https://console.deepgram.com';
  @override
  String get docsUrl => 'https://developers.deepgram.com';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.transcription, ModelType.speech};
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.transcription: 'nova-3', ModelType.speech: 'aura-2'};

  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    return {'Authorization': 'Token $key'};
  }

  @override
  TranscriptionModel transcriptionModel(String modelId) => DeepgramTranscriptionModel(this, modelId);
  @override
  SpeechModel speechModel(String modelId) => DeepgramSpeechModel(this, modelId);

  @override
  Future<List<Voice>> listVoices({String? modelId, String? language, CancelToken? cancelToken}) async => [
        for (final v in voices) Voice(id: v, name: v[0].toUpperCase() + v.substring(1), provider: id, language: 'en'),
      ];

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/models'), headers: headers(), cancelToken: cancelToken)) as Map;
    final out = <ModelInfo>[];
    final seen = <String>{};
    for (final m in (j['stt'] as List? ?? const []).whereType<Map>()) {
      final mid = '${m['canonical_name'] ?? m['name']}';
      if (!seen.add(mid)) continue;
      out.add(ModelInfo(provider: id, modelId: mid, name: '${m['name'] ?? mid}', lab: 'deepgram', types: const {ModelType.transcription}));
    }
    for (final m in (j['tts'] as List? ?? const []).whereType<Map>()) {
      final mid = '${m['canonical_name'] ?? m['name']}';
      if (!seen.add(mid)) continue;
      out.add(ModelInfo(provider: id, modelId: mid, name: '${m['name'] ?? mid}', lab: 'deepgram', types: const {ModelType.speech}));
    }
    return out;
  }

  @override
  Future<String?> verify() async {
    try {
      net.json(await net.get(Uri.parse('$baseUrl/projects'), headers: headers(), timeout: const Duration(seconds: 20)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}

/// Deepgram `/listen` (pre-recorded audio).
class DeepgramTranscriptionModel implements TranscriptionModel {
  DeepgramTranscriptionModel(this.p, this.modelId);
  final DeepgramProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<TranscriptionResult> transcribe(TranscriptionRequest r, {CancelToken? cancelToken}) async {
    final query = <String, String>{
      'model': modelId,
      'smart_format': 'true',
      'punctuate': 'true',
      'utterances': 'true',
      if (r.language != null) 'language': r.language! else 'detect_language': 'true',
      if (r.prompt != null) 'keyterm': r.prompt!,
      for (final e in r.providerOptions.entries) e.key: '${e.value}',
    };
    final req = http.Request('POST', Uri.parse('${p.baseUrl}/listen').replace(queryParameters: query))
      ..headers.addAll({...p.headers(), 'Content-Type': r.mediaType ?? sniffMediaType(r.audio, fallback: 'audio/wav')})
      ..bodyBytes = r.audio;
    final j = p.net.json(await p.net.sendRequest(req, cancelToken: cancelToken, timeout: const Duration(minutes: 5))) as Map;
    final results = (j['results'] as Map?) ?? const {};
    final channel = ((results['channels'] as List?)?.firstOrNull as Map?) ?? const {};
    final alt = ((channel['alternatives'] as List?)?.firstOrNull as Map?) ?? const {};
    Duration at(Object? s) => Duration(milliseconds: (((s as num?) ?? 0) * 1000).round());
    final duration = (j['metadata'] as Map?)?['duration'];
    return TranscriptionResult(
      text: '${alt['transcript'] ?? ''}'.trim(),
      language: (channel['detected_language'] ?? r.language) as String?,
      duration: duration is num ? at(duration) : null,
      segments: [
        for (final u in (results['utterances'] as List? ?? const []).whereType<Map>())
          TranscriptionSegment(
            text: '${u['transcript'] ?? ''}'.trim(),
            start: at(u['start']),
            end: at(u['end']),
            speaker: u['speaker'] == null ? null : 'Speaker ${u['speaker']}',
          ),
      ],
    );
  }
}

/// Deepgram Aura `/speak`.
class DeepgramSpeechModel implements SpeechModel {
  DeepgramSpeechModel(this.p, this.modelId);
  final DeepgramProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  /// The full model id for [voice]: `aura-2` + `thalia` → `aura-2-thalia-en`.
  String modelFor(String? voice) {
    if (voice == null || voice.isEmpty) return modelId == 'aura-2' || modelId == 'aura' ? '$modelId-thalia-en' : modelId;
    if (voice.startsWith('aura')) return voice;
    final family = modelId.startsWith('aura-2') ? 'aura-2' : 'aura';
    return voice.contains('-') ? '$family-$voice' : '$family-$voice-en';
  }

  @override
  Future<GeneratedFile> speak(SpeechRequest r, {CancelToken? cancelToken}) async {
    final format = r.outputFormat ?? 'mp3';
    final out = BytesBuilder(copy: false);
    for (final piece in GroqSpeechModel.split(r.text, 2000)) {
      final req = http.Request(
          'POST',
          Uri.parse('${p.baseUrl}/speak').replace(queryParameters: {
            'model': modelFor(r.voice),
            'encoding': format == 'wav' ? 'linear16' : format,
            if (format == 'wav') 'container': 'wav',
          }))
        ..headers.addAll({...p.headers(), 'Content-Type': 'application/json'})
        ..bodyBytes = utf8.encode(jsonEncode({'text': piece}));
      final res = await p.net.sendRequest(req, cancelToken: cancelToken);
      p.net.ensureOk(res);
      out.add(res.bodyBytes);
    }
    final bytes = out.takeBytes();
    if (bytes.isEmpty) throw AiException('Deepgram returned no audio.', provider: p.id);
    return GeneratedFile(bytes, mediaType: sniffMediaType(bytes, fallback: 'audio/mpeg'));
  }
}
