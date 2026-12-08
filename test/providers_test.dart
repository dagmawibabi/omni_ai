import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omni_ai/omni_ai.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _sse(List<Map<String, dynamic>> events) => http.Response(
      '${events.map((e) => 'data: ${jsonEncode(e)}\n\n').join()}data: [DONE]\n\n',
      200,
      headers: {'content-type': 'text/event-stream'},
    );

http.Response _done() => _sse([
      {
        'choices': [
          {'index': 0, 'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
        ],
      },
    ]);

/// Runs one chat request through [p] and returns what was sent.
Future<http.Request> _chat(AiProvider Function(http.Client c) make, String modelId, {ReasoningEffort? reasoning, List<Message>? messages}) async {
  late http.Request sent;
  final p = make(MockClient((r) async {
    sent = r;
    return _done();
  }));
  await p
      .languageModel(modelId)
      .stream(LanguageModelRequest(messages: messages ?? [Message.user('Hi')], reasoning: reasoning))
      .drain<void>();
  return sent;
}

Map<String, dynamic> _body(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('xAI maps reasoning only for Grok 3 Mini', () async {
    final mini = await _chat((c) => XaiProvider(apiKey: 'xai-k', httpClient: c), 'grok-3-mini', reasoning: ReasoningEffort.medium);
    expect(mini.url.toString(), 'https://api.x.ai/v1/chat/completions');
    expect(mini.headers['Authorization'], 'Bearer xai-k');
    expect(_body(mini)['reasoning_effort'], 'high');
    final four = await _chat((c) => XaiProvider(apiKey: 'xai-k', httpClient: c), 'grok-4', reasoning: ReasoningEffort.low);
    expect(_body(four).containsKey('reasoning_effort'), isFalse);
  });

  test('DeepSeek switches model by reasoning and streams reasoning_content', () async {
    final r = await _chat((c) => DeepSeekProvider(apiKey: 'k', httpClient: c), 'deepseek-chat', reasoning: ReasoningEffort.high);
    expect(_body(r)['model'], 'deepseek-reasoner');
    expect(DeepSeekProvider.modelFor('deepseek-reasoner', ReasoningEffort.none), 'deepseek-chat');

    final p = DeepSeekProvider(
      apiKey: 'k',
      httpClient: MockClient((_) async => _sse([
            {
              'choices': [
                {
                  'index': 0,
                  'delta': {'reasoning_content': 'Think.'},
                },
              ],
            },
            {
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'Answer'},
                  'finish_reason': 'stop',
                },
              ],
            },
          ])),
    );
    final parts = await p.languageModel('deepseek-reasoner').stream(LanguageModelRequest(messages: [Message.user('Hi')])).toList();
    expect(parts.whereType<ReasoningDelta>().map((d) => d.text).join(), 'Think.');
    expect(parts.whereType<TextDelta>().map((d) => d.text).join(), 'Answer');
  });

  test('Mistral OCR sends the document and returns pages in order', () async {
    http.Request? sent;
    final p = MistralProvider(
      apiKey: 'k',
      httpClient: MockClient((r) async {
        sent = r;
        return http.Response(
            jsonEncode({
              'pages': [
                {'index': 1, 'markdown': 'two'},
                {'index': 0, 'markdown': 'one'},
              ],
            }),
            200);
      }),
    );
    final pages = await p.ocr(Uint8List.fromList(utf8.encode('%PDF-1.7')), mediaType: 'application/pdf');
    expect(sent!.url.toString(), 'https://api.mistral.ai/v1/ocr');
    expect(_body(sent!)['document']['type'], 'document_url');
    expect(pages, ['one', 'two']);
  });

  test('Ollama uses its server address and needs no key', () async {
    final r = await _chat((c) => OllamaProvider(serverUrl: 'http://10.0.0.2:11434/', httpClient: c), 'llama3.2');
    expect(r.url.toString(), 'http://10.0.0.2:11434/v1/chat/completions');
    expect(r.headers.containsKey('Authorization'), isFalse);
    expect(OllamaProvider().isConfigured, isTrue);
  });

  test('Azure uses the v1 API on your resource with api-key', () async {
    final r = await _chat(
        (c) => AzureOpenAIProvider(apiKey: 'az', endpoint: 'my-res', useResponsesApi: false, httpClient: c), 'my-deployment');
    expect(r.url.toString(), 'https://my-res.openai.azure.com/openai/v1/chat/completions');
    expect(r.headers['api-key'], 'az');
    expect(_body(r)['model'], 'my-deployment');
    expect(AzureOpenAIProvider(apiKey: 'az').isConfigured, isFalse, reason: 'no endpoint yet');
  });

  test('Bedrock signs with SigV4 for access keys and uses a bearer for API keys', () {
    final signed = BedrockProvider(apiKey: 'AKIAIOSFODNN7EXAMPLE:secret', region: 'eu-west-1')
        .request('POST', Uri.parse('https://bedrock-runtime.eu-west-1.amazonaws.com/model/x/converse'), json: {'a': 1});
    expect(signed.headers['Authorization'], startsWith('AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/'));
    expect(signed.headers['Authorization'], contains('/eu-west-1/bedrock/aws4_request'));
    expect(signed.headers['x-amz-date'], isNotNull);
    final bearer = BedrockProvider(apiKey: 'ABSKbedrockkey').request('GET', Uri.parse('https://bedrock.us-east-1.amazonaws.com/foundation-models'));
    expect(bearer.headers['Authorization'], 'Bearer ABSKbedrockkey');
  });

  test('Vertex builds project and express URLs', () {
    expect(VertexProvider.urlFor(''), 'https://aiplatform.googleapis.com/v1/publishers/google');
    expect(VertexProvider.urlFor('proj/us-central1'),
        'https://us-central1-aiplatform.googleapis.com/v1/projects/proj/locations/us-central1/publishers/google');
    expect(VertexProvider.urlFor('proj'), 'https://aiplatform.googleapis.com/v1/projects/proj/locations/global/publishers/google');
  });

  test('Together, Fireworks, Cerebras and Perplexity talk to their own hosts', () async {
    final hosts = {
      'api.together.xyz': await _chat((c) => TogetherProvider(apiKey: 'k', httpClient: c), 'meta-llama/Llama-3.3-70B-Instruct-Turbo'),
      'api.fireworks.ai': await _chat((c) => FireworksProvider(apiKey: 'k', httpClient: c), 'accounts/fireworks/models/llama-v3p1-8b-instruct'),
      'api.cerebras.ai': await _chat((c) => CerebrasProvider(apiKey: 'k', httpClient: c), 'llama-3.3-70b'),
      'api.perplexity.ai': await _chat((c) => PerplexityProvider(apiKey: 'k', httpClient: c), 'sonar'),
    };
    hosts.forEach((host, r) {
      expect(r.url.host, host);
      expect(r.headers['Authorization'], 'Bearer k');
    });
  });

  test('Deepgram transcribes with its token header and reads speakers', () async {
    http.Request? sent;
    final p = DeepgramProvider(
      apiKey: 'dg',
      httpClient: MockClient((r) async {
        sent = r;
        return http.Response(
            jsonEncode({
              'metadata': {'duration': 2.5},
              'results': {
                'channels': [
                  {
                    'alternatives': [
                      {'transcript': 'hello there'},
                    ],
                  },
                ],
                'utterances': [
                  {'transcript': 'hello there', 'start': 0.1, 'end': 1.2, 'speaker': 0},
                ],
              },
            }),
            200);
      }),
    );
    final t = await p.transcriptionModel('nova-3').transcribe(TranscriptionRequest(audio: Uint8List(4), mediaType: 'audio/wav', language: 'en'));
    expect(sent!.headers['Authorization'], 'Token dg');
    expect(sent!.url.queryParameters['model'], 'nova-3');
    expect(t.text, 'hello there');
    expect(t.segments.single.speaker, 'Speaker 0');
    expect(t.duration, const Duration(milliseconds: 2500));
  });

  test('AssemblyAI uploads, then polls until done', () async {
    final calls = <String>[];
    final p = AssemblyAIProvider(
      apiKey: 'aa',
      pollInterval: Duration.zero,
      httpClient: MockClient((r) async {
        calls.add('${r.method} ${r.url.path}');
        if (r.url.path == '/v2/upload') return http.Response(jsonEncode({'upload_url': 'https://cdn/x'}), 200);
        if (r.method == 'POST') return http.Response(jsonEncode({'id': 't1', 'status': 'queued'}), 200);
        return http.Response(jsonEncode({'id': 't1', 'status': 'completed', 'text': 'done', 'audio_duration': 1}), 200);
      }),
    );
    final t = await p.transcriptionModel('universal').transcribe(TranscriptionRequest(audio: Uint8List(4)));
    expect(calls, ['POST /v2/upload', 'POST /v2/transcript', 'GET /v2/transcript/t1']);
    expect(t.text, 'done');
  });

  test('fal runs a queued job and returns its images', () async {
    final p = FalProvider(
      apiKey: 'fal-k',
      pollInterval: Duration.zero,
      httpClient: MockClient((r) async {
        expect(r.headers['Authorization'], 'Key fal-k');
        if (r.method == 'POST') return http.Response(jsonEncode({'request_id': 'r1'}), 200);
        if (r.url.path.endsWith('/status')) return http.Response(jsonEncode({'status': 'COMPLETED'}), 200);
        return http.Response(
            jsonEncode({
              'images': [
                {'url': 'data:image/png;base64,${base64Encode([1, 2])}', 'content_type': 'image/png'},
              ],
            }),
            200);
      }),
    );
    final out = await p.run('fal-ai/flux/schnell', {'prompt': 'a cat'});
    expect(FalProvider.filesIn(out, 'images'), hasLength(1));
  });
}
