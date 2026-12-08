import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/media.dart';
import '../core/models.dart';
import '../core/usage.dart';
import 'openai_compatible.dart';

/// Mistral AI with your Mistral key: chat (Mistral Large/Medium/Small,
/// Magistral reasoning, Codestral, Pixtral vision), embeddings, Voxtral
/// transcription and document OCR.
///
/// ```dart
/// final ai = OmniAI(mistralKey: '…');
/// await ai.ask('Bonjour !', model: 'mistral:mistral-medium-latest');
/// final pages = await ai.mistral.ocr(pdfBytes);          // Markdown per page
/// ```
///
/// Magistral's thinking streams as [ReasoningDelta]s.
class MistralProvider extends OpenAICompatibleProvider {
  MistralProvider({super.apiKey, super.baseUrl = 'https://api.mistral.ai/v1', super.headers, super.httpClient})
      : super(
          id: 'mistral',
          name: 'Mistral AI',
          supportedTypes: const {ModelType.text, ModelType.embedding, ModelType.transcription},
        );

  @override
  String get apiKeyUrl => 'https://console.mistral.ai/api-keys';
  @override
  String get docsUrl => 'https://docs.mistral.ai';
  @override
  String get modelsDevId => 'mistral';

  @override
  Map<ModelType, String> get defaultModels => const {
        ModelType.text: 'mistral-medium-latest',
        ModelType.embedding: 'mistral-embed',
        ModelType.transcription: 'voxtral-mini-latest',
      };

  @override
  bool get sendsStreamOptions => false;

  @override
  Map<String, dynamic> reasoningBody(String modelId, ReasoningEffort? effort) => const {};

  @override
  Map<String, dynamic> chatBody(String modelId, LanguageModelRequest r, {required bool stream, bool plain = false}) {
    final body = super.chatBody(modelId, r, stream: stream, plain: plain);
    // Mistral names these differently.
    if (body.containsKey('seed')) body['random_seed'] = body.remove('seed');
    if (body['tool_choice'] == 'required') body['tool_choice'] = 'any';
    return body;
  }

  @override
  TranscriptionModel transcriptionModel(String modelId) => MistralTranscriptionModel(this, modelId);

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async {
    final j = net.json(await net.get(Uri.parse('$baseUrl/models'), headers: authHeaders(), cancelToken: cancelToken));
    final seen = <String>{};
    final out = <ModelInfo>[];
    for (final m in ((j is Map ? j['data'] : j) as List? ?? const []).whereType<Map>()) {
      final mid = '${m['id'] ?? ''}';
      if (mid.isEmpty || m['deprecation'] != null || !seen.add(mid)) continue;
      final caps = (m['capabilities'] as Map?) ?? const {};
      final embed = mid.contains('embed');
      final voice = mid.contains('voxtral');
      final ocr = mid.contains('ocr');
      if (ocr || mid.contains('moderation')) continue;
      out.add(ModelInfo(
        provider: id,
        modelId: mid,
        name: '${m['name'] ?? mid}',
        lab: 'mistral',
        description: '${m['description'] ?? ''}',
        types: embed
            ? const {ModelType.embedding}
            : voice
                ? const {ModelType.transcription, ModelType.text}
                : const {ModelType.text},
        contextWindow: (m['max_context_length'] as num?)?.toInt(),
        toolCall: caps['function_calling'] == true,
        attachment: caps['vision'] == true,
        inputModalities: [
          'text',
          if (caps['vision'] == true) 'image',
          if (voice) 'audio',
        ],
        reasoning: mid.contains('magistral'),
        structuredOutput: caps['completion_chat'] == true,
        openWeights: m['owned_by'] == 'mistralai' && !mid.contains('large') && !mid.contains('medium'),
      ));
    }
    return out;
  }

  /// Reads a PDF or image with Mistral OCR: Markdown for each page.
  Future<List<String>> ocr(Uint8List document, {String? mediaType, String model = 'mistral-ocr-latest', CancelToken? cancelToken}) async {
    final type = mediaType ?? sniffMediaType(document, fallback: 'application/pdf');
    final url = dataUrl(document, type);
    final j = net.json(await net.post(
      Uri.parse('$baseUrl/ocr'),
      headers: authHeaders(),
      json: {
        'model': model,
        'document': type.startsWith('image/') ? {'type': 'image_url', 'image_url': url} : {'type': 'document_url', 'document_url': url},
      },
      timeout: const Duration(minutes: 5),
      cancelToken: cancelToken,
    )) as Map;
    final pages = [for (final p in (j['pages'] as List? ?? const []).whereType<Map>()) p]
      ..sort((a, b) => ((a['index'] as num?) ?? 0).compareTo((b['index'] as num?) ?? 0));
    return [for (final p in pages) '${p['markdown'] ?? ''}'];
  }
}

/// Voxtral transcription (`/audio/transcriptions`).
class MistralTranscriptionModel implements TranscriptionModel {
  MistralTranscriptionModel(this.p, this.modelId);
  final MistralProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<TranscriptionResult> transcribe(TranscriptionRequest r, {CancelToken? cancelToken}) async {
    final type = r.mediaType ?? sniffMediaType(r.audio, fallback: 'audio/wav');
    final j = p.net.json(await p.net.multipart(
      Uri.parse('${p.baseUrl}/audio/transcriptions'),
      headers: p.authHeaders(),
      fields: {
        'model': modelId,
        if (r.language != null) 'language': r.language!,
        'timestamp_granularities': 'segment',
        for (final e in r.providerOptions.entries) e.key: '${e.value}',
      },
      files: [http.MultipartFile.fromBytes('file', r.audio, filename: 'audio.${GeneratedFile.extensionFor(type)}')],
      timeout: const Duration(minutes: 5),
      cancelToken: cancelToken,
    ));
    if (j is! Map) return const TranscriptionResult(text: '');
    Duration at(Object? s) => Duration(milliseconds: (((s as num?) ?? 0) * 1000).round());
    return TranscriptionResult(
      text: '${j['text'] ?? ''}'.trim(),
      language: j['language'] as String?,
      segments: [
        for (final s in (j['segments'] as List? ?? const []).whereType<Map>())
          TranscriptionSegment(text: '${s['text'] ?? ''}'.trim(), start: at(s['start']), end: at(s['end'])),
      ],
    );
  }
}
