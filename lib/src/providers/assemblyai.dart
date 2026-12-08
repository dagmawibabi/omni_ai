import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/models.dart';
import 'provider.dart';

/// AssemblyAI transcription with your AssemblyAI key: Universal (99
/// languages, detected for you) and Slam-1, with speaker labels.
///
/// ```dart
/// final ai = OmniAI(assemblyAIKey: '…');
/// final t = await ai.transcribe(audio: bytes, model: 'assemblyai:universal',
///     providerOptions: {'speaker_labels': true});
/// for (final s in t.segments) print('${s.speaker}: ${s.text}');
/// ```
///
/// The audio is uploaded, then the transcript is polled until it's ready
/// (usually seconds, longer for long recordings).
class AssemblyAIProvider extends AiProvider implements HasApiKey {
  AssemblyAIProvider({this.apiKey, this.baseUrl = 'https://api.assemblyai.com', this.pollInterval = const Duration(seconds: 1), http.Client? httpClient})
      : net = AiHttp(provider: 'AssemblyAI', client: httpClient);

  @override
  String? apiKey;
  final String baseUrl;
  final Duration pollInterval;
  final AiHttp net;

  static const models = ['universal', 'slam-1'];

  @override
  String get id => 'assemblyai';
  @override
  String get name => 'AssemblyAI';
  @override
  String get apiKeyUrl => 'https://www.assemblyai.com/app/api-keys';
  @override
  String get docsUrl => 'https://www.assemblyai.com/docs';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.transcription};
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.transcription: 'universal'};

  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    return {'Authorization': key};
  }

  @override
  TranscriptionModel transcriptionModel(String modelId) => AssemblyAITranscriptionModel(this, modelId);

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final m in models) ModelInfo(provider: id, modelId: m, name: m, lab: 'assemblyai', types: const {ModelType.transcription}),
      ];

  @override
  Future<String?> verify() async {
    try {
      net.json(await net.get(Uri.parse('$baseUrl/v2/transcript?limit=1'), headers: headers(), timeout: const Duration(seconds: 20)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}

class AssemblyAITranscriptionModel implements TranscriptionModel {
  AssemblyAITranscriptionModel(this.p, this.modelId);
  final AssemblyAIProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<TranscriptionResult> transcribe(TranscriptionRequest r, {CancelToken? cancelToken}) async {
    final upload = http.Request('POST', Uri.parse('${p.baseUrl}/v2/upload'))
      ..headers.addAll({...p.headers(), 'Content-Type': 'application/octet-stream'})
      ..bodyBytes = r.audio;
    final up = p.net.json(await p.net.sendRequest(upload, cancelToken: cancelToken, timeout: const Duration(minutes: 5))) as Map;
    final created = p.net.json(await p.net.post(
      Uri.parse('${p.baseUrl}/v2/transcript'),
      headers: p.headers(),
      json: {
        'audio_url': up['upload_url'],
        'speech_model': modelId,
        if (r.language != null) 'language_code': r.language else 'language_detection': true,
        if (r.prompt != null) 'keyterms_prompt': [r.prompt],
        ...r.providerOptions,
      },
      cancelToken: cancelToken,
    )) as Map;
    final id = '${created['id']}';
    var j = created;
    while (j['status'] != 'completed') {
      if (j['status'] == 'error') throw AiException('AssemblyAI: ${j['error'] ?? 'transcription failed'}', provider: p.id);
      await Future.any([Future<void>.delayed(p.pollInterval), if (cancelToken != null) cancelToken.whenCancelled]);
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
      j = p.net.json(await p.net.get(Uri.parse('${p.baseUrl}/v2/transcript/$id'), headers: p.headers(), cancelToken: cancelToken)) as Map;
    }
    Duration ms(Object? v) => Duration(milliseconds: ((v as num?) ?? 0).toInt());
    final seconds = j['audio_duration'];
    return TranscriptionResult(
      text: '${j['text'] ?? ''}'.trim(),
      language: j['language_code'] as String?,
      duration: seconds is num ? Duration(milliseconds: (seconds * 1000).round()) : null,
      segments: [
        for (final u in (j['utterances'] as List? ?? const []).whereType<Map>())
          TranscriptionSegment(
            text: '${u['text'] ?? ''}'.trim(),
            start: ms(u['start']),
            end: ms(u['end']),
            speaker: u['speaker'] == null ? null : 'Speaker ${u['speaker']}',
          ),
      ],
    );
  }
}
