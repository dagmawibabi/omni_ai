import 'dart:async';

import 'package:http/http.dart' as http;

import '../catalog/model_info.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/media.dart';
import '../core/models.dart';
import 'openai_compatible.dart' show dataUrl, downloadFile;
import 'provider.dart';

/// fal: hundreds of image, video and audio models (FLUX, Recraft, Ideogram,
/// Kling, Veo, Wan, Whisper…) with your fal key.
///
/// ```dart
/// final ai = OmniAI(falKey: '…');
/// final img = await ai.generateImage('A red fox in snow', model: 'fal:fal-ai/flux/schnell');
/// final clip = await ai.generateVideo('Waves at sunset', model: 'fal:fal-ai/kling-video/v2.1/standard/text-to-video');
/// ```
///
/// Model ids are fal endpoint ids. Jobs run on fal's queue and are polled
/// until done. Anything else a model takes goes in `providerOptions`, sent
/// as its input.
class FalProvider extends AiProvider implements HasApiKey {
  FalProvider({this.apiKey, this.queueUrl = 'https://queue.fal.run', this.pollInterval = const Duration(seconds: 1), http.Client? httpClient})
      : net = AiHttp(provider: 'fal', client: httpClient);

  @override
  String? apiKey;
  final String queueUrl;
  final Duration pollInterval;
  final AiHttp net;

  /// Some popular endpoints, for pickers.
  static const popular = {
    'fal-ai/flux/schnell': ModelType.image,
    'fal-ai/flux/dev': ModelType.image,
    'fal-ai/flux-pro/v1.1-ultra': ModelType.image,
    'fal-ai/recraft/v3/text-to-image': ModelType.image,
    'fal-ai/ideogram/v3': ModelType.image,
    'fal-ai/kling-video/v2.1/standard/text-to-video': ModelType.video,
    'fal-ai/veo3/fast': ModelType.video,
    'fal-ai/wan/v2.2-a14b/text-to-video': ModelType.video,
    'fal-ai/whisper': ModelType.transcription,
  };

  @override
  String get id => 'fal';
  @override
  String get name => 'fal';
  @override
  String get apiKeyUrl => 'https://fal.ai/dashboard/keys';
  @override
  String get docsUrl => 'https://docs.fal.ai';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.image, ModelType.video, ModelType.transcription};
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.image: 'fal-ai/flux/schnell', ModelType.transcription: 'fal-ai/whisper'};

  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    return {'Authorization': 'Key $key'};
  }

  @override
  ImageModel imageModel(String modelId) => FalImageModel(this, modelId);
  @override
  VideoModel videoModel(String modelId) => FalVideoModel(this, modelId);
  @override
  TranscriptionModel transcriptionModel(String modelId) => FalTranscriptionModel(this, modelId);

  /// Runs [modelId] with [input] on fal's queue and returns its output.
  Future<Map<String, dynamic>> run(String modelId, Map<String, dynamic> input,
      {CancelToken? cancelToken, Duration timeout = const Duration(minutes: 10), void Function(String status)? onStatus}) async {
    final job = net.json(await net.post(Uri.parse('$queueUrl/$modelId'), headers: headers(), json: input, cancelToken: cancelToken)) as Map;
    final statusUrl = '${job['status_url'] ?? '$queueUrl/$modelId/requests/${job['request_id']}/status'}';
    final responseUrl = '${job['response_url'] ?? '$queueUrl/$modelId/requests/${job['request_id']}'}';
    final deadline = DateTime.now().add(timeout);
    var last = '';
    while (true) {
      final s = net.json(await net.get(Uri.parse(statusUrl), headers: headers(), cancelToken: cancelToken)) as Map;
      final status = '${s['status']}';
      if (status != last) {
        last = status;
        onStatus?.call(switch (status) {
          'IN_QUEUE' => s['queue_position'] == null ? 'Queued' : 'Queued (#${s['queue_position']})',
          'IN_PROGRESS' => 'Generating',
          'COMPLETED' => 'Done',
          _ => status,
        });
      }
      if (status == 'COMPLETED') break;
      if (DateTime.now().isAfter(deadline)) throw AiException('fal took longer than ${timeout.inMinutes} minutes.', provider: id);
      await Future.any([Future<void>.delayed(pollInterval), if (cancelToken != null) cancelToken.whenCancelled]);
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
    }
    final out = net.json(await net.get(Uri.parse(responseUrl), headers: headers(), cancelToken: cancelToken));
    if (out is! Map) throw AiException('fal answered without an output.', provider: id);
    return Map<String, dynamic>.from(out);
  }

  /// Every file URL in an output (images, a video, audio…).
  static List<Map> filesIn(Object? out, String key) {
    if (out is! Map) return const [];
    final v = out[key];
    if (v is List) return v.whereType<Map>().toList();
    if (v is Map) return [v];
    return const [];
  }

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final e in popular.entries) ModelInfo(provider: id, modelId: e.key, name: e.key.split('/').skip(1).join(' '), types: {e.value}),
      ];

  /// fal has no key check; asking for a job that doesn't exist answers
  /// 404 with a good key and 401 with a bad one.
  @override
  Future<String?> verify() async {
    try {
      final r = await net.get(Uri.parse('$queueUrl/fal-ai/flux/requests/00000000-0000-0000-0000-000000000000/status'),
          headers: headers(), timeout: const Duration(seconds: 20));
      if (r.statusCode == 401 || r.statusCode == 403) return net.apiError(r.statusCode, r.body).message;
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}

/// fal's preset image sizes for aspect ratios.
String? falImageSize(String? aspectRatio) => switch (aspectRatio) {
      '1:1' => 'square_hd',
      '16:9' => 'landscape_16_9',
      '9:16' => 'portrait_16_9',
      '4:3' => 'landscape_4_3',
      '3:4' => 'portrait_4_3',
      _ => null,
    };

class FalImageModel implements ImageModel {
  FalImageModel(this.p, this.modelId);
  final FalProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<ImageResult> generate(ImageRequest r, {CancelToken? cancelToken}) async {
    final size = r.size?.split('x');
    final input = <String, dynamic>{
      'prompt': r.prompt,
      'num_images': r.n,
      if (size != null && size.length == 2)
        'image_size': {'width': int.tryParse(size[0]), 'height': int.tryParse(size[1])}
      else if (falImageSize(r.aspectRatio) != null)
        'image_size': falImageSize(r.aspectRatio),
      if (r.seed != null) 'seed': r.seed,
      if (r.referenceImages.length == 1) 'image_url': dataUrl(r.referenceImages.first, sniffMediaType(r.referenceImages.first, fallback: 'image/png')),
      if (r.referenceImages.length > 1)
        'image_urls': [for (final i in r.referenceImages) dataUrl(i, sniffMediaType(i, fallback: 'image/png'))],
      if (r.mask != null) 'mask_url': dataUrl(r.mask!, 'image/png'),
      ...r.providerOptions,
    };
    final out = await p.run(modelId, input, cancelToken: cancelToken, timeout: const Duration(minutes: 5));
    final files = [...FalProvider.filesIn(out, 'images'), ...FalProvider.filesIn(out, 'image')];
    if (files.isEmpty) throw AiException('fal answered without an image.', provider: p.id);
    return ImageResult([
      for (final f in files) await downloadFile(p.net, '${f['url']}', cancelToken: cancelToken, mediaType: f['content_type'] as String?),
    ]);
  }
}

class FalVideoModel implements VideoModel {
  FalVideoModel(this.p, this.modelId);
  final FalProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<GeneratedFile> generate(VideoRequest r, {CancelToken? cancelToken}) async {
    final input = <String, dynamic>{
      'prompt': r.prompt,
      if (r.duration != null) 'duration': '${r.duration}',
      if (r.aspectRatio != null) 'aspect_ratio': r.aspectRatio,
      if (r.resolution != null) 'resolution': r.resolution,
      if (r.audio != null) 'generate_audio': r.audio,
      if (r.negativePrompt != null) 'negative_prompt': r.negativePrompt,
      if (r.image != null) 'image_url': dataUrl(r.image!, sniffMediaType(r.image!, fallback: 'image/png')),
      ...r.providerOptions,
    };
    final out = await p.run(modelId, input, cancelToken: cancelToken, timeout: r.timeout, onStatus: r.onStatus);
    final files = FalProvider.filesIn(out, 'video');
    if (files.isEmpty) throw AiException('fal answered without a video.', provider: p.id);
    return downloadFile(p.net, '${files.first['url']}', cancelToken: cancelToken, mediaType: files.first['content_type'] as String? ?? 'video/mp4');
  }
}

/// Whisper and other transcription endpoints on fal.
class FalTranscriptionModel implements TranscriptionModel {
  FalTranscriptionModel(this.p, this.modelId);
  final FalProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<TranscriptionResult> transcribe(TranscriptionRequest r, {CancelToken? cancelToken}) async {
    final out = await p.run(
      modelId,
      {
        'audio_url': dataUrl(r.audio, r.mediaType ?? sniffMediaType(r.audio, fallback: 'audio/wav')),
        if (r.language != null) 'language': r.language,
        ...r.providerOptions,
      },
      cancelToken: cancelToken,
    );
    Duration at(Object? s) => Duration(milliseconds: (((s as num?) ?? 0) * 1000).round());
    return TranscriptionResult(
      text: '${out['text'] ?? ''}'.trim(),
      language: (out['inferred_languages'] as List?)?.firstOrNull as String? ?? r.language,
      segments: [
        for (final c in (out['chunks'] as List? ?? const []).whereType<Map>())
          TranscriptionSegment(
            text: '${c['text'] ?? ''}'.trim(),
            start: at((c['timestamp'] as List?)?.elementAtOrNull(0)),
            end: at((c['timestamp'] as List?)?.elementAtOrNull(1)),
            speaker: c['speaker'] as String?,
          ),
      ],
    );
  }
}

