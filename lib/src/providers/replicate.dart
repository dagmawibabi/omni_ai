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

/// Replicate: thousands of open models for images and video (FLUX, SDXL,
/// Wan, Seedance…) with your Replicate token (`r8_…`).
///
/// ```dart
/// final ai = OmniAI(replicateKey: 'r8_…');
/// final img = await ai.generateImage('An astronaut cat', model: 'replicate:black-forest-labs/flux-schnell');
/// ```
///
/// Model ids are `owner/name` (the official model's latest version) or
/// `owner/name:version`. Anything else a model takes goes in
/// `providerOptions`, sent as its input.
class ReplicateProvider extends AiProvider implements HasApiKey {
  ReplicateProvider({this.apiKey, this.baseUrl = 'https://api.replicate.com/v1', this.pollInterval = const Duration(seconds: 1), http.Client? httpClient})
      : net = AiHttp(provider: 'Replicate', client: httpClient);

  @override
  String? apiKey;
  final String baseUrl;
  final Duration pollInterval;
  final AiHttp net;

  static const popular = {
    'black-forest-labs/flux-schnell': ModelType.image,
    'black-forest-labs/flux-1.1-pro': ModelType.image,
    'black-forest-labs/flux-kontext-pro': ModelType.image,
    'ideogram-ai/ideogram-v3-turbo': ModelType.image,
    'wan-video/wan-2.2-t2v-fast': ModelType.video,
    'bytedance/seedance-1-lite': ModelType.video,
  };

  @override
  String get id => 'replicate';
  @override
  String get name => 'Replicate';
  @override
  String get apiKeyUrl => 'https://replicate.com/account/api-tokens';
  @override
  String get docsUrl => 'https://replicate.com/docs';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;
  @override
  Set<ModelType> get capabilities => const {ModelType.image, ModelType.video};
  @override
  Map<ModelType, String> get defaultModels => const {ModelType.image: 'black-forest-labs/flux-schnell'};

  Map<String, String> headers() {
    final key = apiKey?.trim() ?? '';
    if (key.isEmpty) throw MissingApiKeyException(id, name);
    return {'Authorization': 'Bearer $key'};
  }

  @override
  ImageModel imageModel(String modelId) => ReplicateImageModel(this, modelId);
  @override
  VideoModel videoModel(String modelId) => ReplicateVideoModel(this, modelId);

  /// Runs [modelId] with [input] and returns the prediction's output.
  Future<Object?> run(String modelId, Map<String, dynamic> input,
      {CancelToken? cancelToken, Duration timeout = const Duration(minutes: 10), void Function(String status)? onStatus}) async {
    final colon = modelId.indexOf(':');
    final url = colon > 0 ? Uri.parse('$baseUrl/predictions') : Uri.parse('$baseUrl/models/$modelId/predictions');
    var j = net.json(await net.post(
      url,
      headers: {...headers(), 'Prefer': 'wait=55'},
      json: {if (colon > 0) 'version': modelId.substring(colon + 1), 'input': input},
      timeout: const Duration(seconds: 90),
      cancelToken: cancelToken,
    )) as Map;
    final deadline = DateTime.now().add(timeout);
    var last = '';
    while (true) {
      final status = '${j['status']}';
      if (status != last) {
        last = status;
        onStatus?.call(switch (status) {
          'starting' => 'Starting',
          'processing' => 'Generating',
          'succeeded' => 'Done',
          _ => status,
        });
      }
      if (status == 'succeeded') return j['output'];
      if (status == 'failed' || status == 'canceled') {
        throw AiException('Replicate: ${j['error'] ?? status}', provider: id);
      }
      if (DateTime.now().isAfter(deadline)) throw AiException('Replicate took longer than ${timeout.inMinutes} minutes.', provider: id);
      await Future.any([Future<void>.delayed(pollInterval), if (cancelToken != null) cancelToken.whenCancelled]);
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
      final get = (j['urls'] as Map?)?['get'] ?? '$baseUrl/predictions/${j['id']}';
      j = net.json(await net.get(Uri.parse('$get'), headers: headers(), cancelToken: cancelToken)) as Map;
    }
  }

  /// File URLs in an output: a URL, a list of them, or a map holding them.
  static List<String> urlsIn(Object? out) => switch (out) {
        final String s when s.startsWith('http') || s.startsWith('data:') => [s],
        final List l => [for (final x in l) ...urlsIn(x)],
        final Map m => [for (final v in m.values) ...urlsIn(v)],
        _ => const [],
      };

  @override
  Future<List<ModelInfo>> listModels({CancelToken? cancelToken}) async => [
        for (final e in popular.entries) ModelInfo(provider: id, modelId: e.key, name: e.key.split('/').last, lab: e.key.split('/').first, types: {e.value}),
      ];

  @override
  Future<String?> verify() async {
    try {
      net.json(await net.get(Uri.parse('$baseUrl/account'), headers: headers(), timeout: const Duration(seconds: 20)));
      return null;
    } on AiException catch (e) {
      return e.message;
    }
  }
}

class ReplicateImageModel implements ImageModel {
  ReplicateImageModel(this.p, this.modelId);
  final ReplicateProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<ImageResult> generate(ImageRequest r, {CancelToken? cancelToken}) async {
    final size = r.size?.split('x');
    final out = await p.run(
      modelId,
      {
        'prompt': r.prompt,
        if (r.n > 1) 'num_outputs': r.n,
        if (r.aspectRatio != null) 'aspect_ratio': r.aspectRatio,
        if (size != null && size.length == 2) ...{'width': int.tryParse(size[0]), 'height': int.tryParse(size[1])},
        if (r.seed != null) 'seed': r.seed,
        if (r.referenceImages.isNotEmpty) 'input_image': dataUrl(r.referenceImages.first, sniffMediaType(r.referenceImages.first, fallback: 'image/png')),
        if (r.mask != null) 'mask': dataUrl(r.mask!, 'image/png'),
        'output_format': 'png',
        ...r.providerOptions,
      },
      cancelToken: cancelToken,
      timeout: const Duration(minutes: 5),
    );
    final urls = ReplicateProvider.urlsIn(out);
    if (urls.isEmpty) throw AiException('Replicate answered without an image.', provider: p.id);
    return ImageResult([for (final u in urls) await downloadFile(p.net, u, cancelToken: cancelToken)]);
  }
}

class ReplicateVideoModel implements VideoModel {
  ReplicateVideoModel(this.p, this.modelId);
  final ReplicateProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  @override
  Future<GeneratedFile> generate(VideoRequest r, {CancelToken? cancelToken}) async {
    final out = await p.run(
      modelId,
      {
        'prompt': r.prompt,
        if (r.duration != null) 'duration': r.duration,
        if (r.aspectRatio != null) 'aspect_ratio': r.aspectRatio,
        if (r.resolution != null) 'resolution': r.resolution,
        if (r.negativePrompt != null) 'negative_prompt': r.negativePrompt,
        if (r.image != null) 'image': dataUrl(r.image!, sniffMediaType(r.image!, fallback: 'image/png')),
        ...r.providerOptions,
      },
      cancelToken: cancelToken,
      timeout: r.timeout,
      onStatus: r.onStatus,
    );
    final urls = ReplicateProvider.urlsIn(out);
    if (urls.isEmpty) throw AiException('Replicate answered without a video.', provider: p.id);
    return downloadFile(p.net, urls.first, cancelToken: cancelToken, mediaType: 'video/mp4');
  }
}
