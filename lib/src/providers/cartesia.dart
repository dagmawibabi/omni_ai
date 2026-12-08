import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/media.dart';
import '../core/models.dart';
import 'provider.dart';

/// Cartesia with your Cartesia key: Sonic text to speech (very low
/// latency, many languages, emotion and speed controls) and Ink
/// transcription.
///
/// ```dart
/// final ai = OmniAI(cartesiaKey: 'sk_car_…');
/// final voices = await ai.listVoices('cartesia');
/// await ai.speak('Hello!', model: 'cartesia:sonic-2', voice: voices.first.id);
/// ```
class CartesiaProvider extends AiProvider implements HasApiKey {
  CartesiaProvider({this.apiKey, this.baseUrl = 'https://api.cartesia.ai', this.apiVersion = '2025-04-16', http.Client? httpClient})
      : net = AiHttp(provider: 'Cartesia', client: httpClient);

  @override
  String? apiKey;
  final String baseUrl;

  /// Sent as `Cartesia-Version`.
  final String apiVersion;
  final AiHttp net;

  /// Used when no voice is given ("Barbershop Man").
  static const defaultVoice = 'a0e99841-438c-4a64-b679-ae501e7d6091';

  @override
  String get id => 'cartesia';
  @override
  String get name => 'Cartesia';
  @override
  String get apiKeyUrl => 'https://play.cartesia.ai/keys';
  @override
  String get docsUrl => 'https://docs.cartesia.ai';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.speech, ModelType.transcription};
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.speech: 'sonic-2', ModelType.transcription: 'ink-whisper'};

  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    return {'X-API-Key': key, 'Cartesia-Version': apiVersion};
  }

  @override
  SpeechModel speechModel(String modelId) => CartesiaSpeechModel(this, modelId);
  @override
  TranscriptionModel transcriptionModel(String modelId) => CartesiaTranscriptionModel(this, modelId);

  @override
  Future<List<Voice>> listVoices({String? modelId, String? language, CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/voices?limit=100'), headers: headers(), cancelToken: cancelToken));
    final list = j is Map ? (j['data'] as List? ?? const []) : (j as List? ?? const []);
    return [
      for (final v in list.whereType<Map>())
        if (language == null || '${v['language']}'.startsWith(language))
          Voice(
            id: '${v['id']}',
            name: '${v['name'] ?? v['id']}',
            provider: id,
            language: v['language'] as String?,
            gender: v['gender'] as String?,
            description: v['description'] as String?,
          ),
    ];
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final m in const ['sonic-2', 'sonic-turbo'])
          ModelInfo(provider: id, modelId: m, name: m, lab: 'cartesia', types: const {ModelType.speech}),
        ModelInfo(provider: id, modelId: 'ink-whisper', name: 'ink-whisper', lab: 'cartesia', types: const {ModelType.transcription}),
      ];

  @override
  Future<String?> verify() async {
    try {
      net.json(await net.get(Uri.parse('$baseUrl/voices?limit=1'), headers: headers(), timeout: const Duration(seconds: 20)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}

/// Cartesia `/tts/bytes`.
class CartesiaSpeechModel implements SpeechModel {
  CartesiaSpeechModel(this.p, this.modelId);
  final CartesiaProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<GeneratedFile> speak(SpeechRequest r, {CancelToken? cancelToken}) async {
    final wav = r.outputFormat == 'wav';
    final res = await p.net.post(
      Uri.parse('${p.baseUrl}/tts/bytes'),
      headers: p.headers(),
      json: {
        'model_id': modelId,
        'transcript': r.text,
        'voice': {'mode': 'id', 'id': r.voice ?? CartesiaProvider.defaultVoice},
        'output_format': wav
            ? {'container': 'wav', 'encoding': 'pcm_s16le', 'sample_rate': 44100}
            : {'container': 'mp3', 'sample_rate': 44100, 'bit_rate': 128000},
        if (r.language != null) 'language': r.language,
        if (r.speed != null) 'generation_config': {'speed': r.speed},
        ...r.providerOptions,
      },
      cancelToken: cancelToken,
    );
    p.net.ensureOk(res);
    if (res.bodyBytes.isEmpty) throw AiException('Cartesia returned no audio.', provider: p.id);
    return GeneratedFile(res.bodyBytes, mediaType: wav ? 'audio/wav' : 'audio/mpeg');
  }
}

/// Cartesia Ink `/stt`.
class CartesiaTranscriptionModel implements TranscriptionModel {
  CartesiaTranscriptionModel(this.p, this.modelId);
  final CartesiaProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<TranscriptionResult> transcribe(TranscriptionRequest r, {CancelToken? cancelToken}) async {
    final type = r.mediaType ?? sniffMediaType(r.audio, fallback: 'audio/wav');
    final j = p.net.json(await p.net.multipart(
      Uri.parse('${p.baseUrl}/stt'),
      headers: p.headers(),
      fields: {'model': modelId, if (r.language != null) 'language': r.language!},
      files: [http.MultipartFile.fromBytes('file', r.audio, filename: 'audio.${GeneratedFile.extensionFor(type)}')],
      timeout: const Duration(minutes: 5),
      cancelToken: cancelToken,
    )) as Map;
    final d = j['duration'];
    return TranscriptionResult(
      text: '${j['text'] ?? ''}'.trim(),
      language: j['language'] as String? ?? r.language,
      duration: d is num ? Duration(milliseconds: (d * 1000).round()) : null,
    );
  }
}
