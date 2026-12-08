import '../core/cancel.dart';
import '../core/http.dart';
import '../core/models.dart';
import '../core/usage.dart';

/// A rerank model on any server with Cohere's `/rerank` shape (Cohere,
/// Together, Jina, Voyage…): `{model, query, documents, top_n}` in,
/// `{results: [{index, relevance_score}]}` out.
class HttpRerankModel implements RerankModel {
  HttpRerankModel({required this.provider, required this.modelId, required this.net, required this.url, required this.headers});

  @override
  final String provider;
  @override
  final String modelId;
  final AiHttp net;
  final Uri url;
  final Map<String, String> Function() headers;

  @override
  Future<RerankResult> rerank(String query, List<String> documents, {int? topN, CancelToken? cancelToken}) async {
    if (documents.isEmpty) return const RerankResult([]);
    final j = net.json(await net.post(
      url,
      headers: headers(),
      json: {
        'model': modelId,
        'query': query,
        'documents': documents,
        if (topN != null) 'top_n': topN,
      },
      cancelToken: cancelToken,
    )) as Map;
    final items = [
      for (final r in ((j['results'] ?? j['data']) as List? ?? const []).whereType<Map>())
        RerankItem(
          index: (r['index'] as num).toInt(),
          score: ((r['relevance_score'] ?? r['score']) as num?)?.toDouble() ?? 0,
          document: documents[(r['index'] as num).toInt()],
        ),
    ]..sort((a, b) => b.score.compareTo(a.score));
    final meta = j['meta'];
    final units = meta is Map && meta['billed_units'] is Map ? (meta['billed_units'] as Map)['search_units'] : null;
    return RerankResult(
      topN == null || items.length <= topN ? items : items.sublist(0, topN),
      usage: j['usage'] != null ? Usage.fromJson(j['usage']) : Usage(inputTokens: (units as num?)?.toInt() ?? 0),
    );
  }
}
