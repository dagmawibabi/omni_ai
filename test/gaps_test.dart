import 'dart:async';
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

/// A Chat Completions stream answering [text].
http.Response _answer(String text) => _sse([
      {
        'choices': [
          {
            'index': 0,
            'delta': {'content': text},
          },
        ],
      },
      {
        'choices': [
          {'index': 0, 'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
        ],
        'usage': {'prompt_tokens': 10, 'completion_tokens': 2},
      },
    ]);

OmniAI _ai(http.Client client, {AiProxy? proxy, KeyStore? store, String? xaiKey = 'xai-test'}) =>
    OmniAI(xaiKey: xaiKey, keyStore: store ?? MemoryKeyStore(), loadSavedKeys: store != null, httpClient: client, proxy: proxy);

/// A transport that records what is sent and lets the test answer.
class _FakeTransport implements RealtimeTransport {
  final sent = <Map<String, dynamic>>[];
  final _in = StreamController<String>();
  @override
  Stream<String> get messages => _in.stream;
  @override
  void send(String data) => sent.add(jsonDecode(data) as Map<String, dynamic>);
  void reply(Map<String, dynamic> m) => _in.add(jsonEncode(m));
  @override
  Future<void> close() => _in.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final saved = AiHttp.defaultRetry;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AiHttp.defaultRetry = const RetryPolicy(initialDelay: Duration(milliseconds: 1), maxDelay: Duration(milliseconds: 5));
  });
  tearDown(() => AiHttp.defaultRetry = saved);

  group('retries', () {
    test('a 429 is retried and the answer arrives', () async {
      var n = 0;
      final ai = _ai(MockClient((r) async => ++n == 1 ? http.Response('{"error":{"message":"slow down"}}', 429) : _answer('Hi')));
      expect(await ai.ask('Hello', model: 'xai:grok-4'), 'Hi');
      expect(n, 2);
    });

    test('gives up after maxRetries and reports the error', () async {
      var n = 0;
      final ai = _ai(MockClient((r) async {
        n++;
        return http.Response('{"error":{"message":"down"}}', 503);
      }));
      await expectLater(ai.ask('Hello', model: 'xai:grok-4'), throwsA(isA<AiException>()));
      expect(n, 3);
    });

    test('a 400 is not retried', () async {
      var n = 0;
      final ai = _ai(MockClient((r) async {
        n++;
        return http.Response('{"error":{"message":"bad"}}', 400);
      }));
      await expectLater(ai.ask('Hello', model: 'xai:grok-4'), throwsA(isA<AiException>()));
      expect(n, 1);
    });

    test('RetryPolicy.none fails at once; Retry-After is read', () async {
      AiHttp.defaultRetry = RetryPolicy.none;
      var n = 0;
      final ai = _ai(MockClient((r) async {
        n++;
        return http.Response('{}', 429);
      }));
      await expectLater(ai.ask('Hello', model: 'xai:grok-4'), throwsA(isA<AiException>()));
      expect(n, 1);
      expect(RetryPolicy.retryAfter({'Retry-After': '3'}), const Duration(seconds: 3));
      expect(RetryPolicy.retryAfter({'retry-after-ms': '250'}), const Duration(milliseconds: 250));
      expect(const RetryPolicy(maxDelay: Duration(seconds: 1)).delay(1, headers: {'retry-after': '60'}), const Duration(seconds: 1));
    });
  });

  group('proxy', () {
    test('rewrites the address, removes keys and adds your headers', () async {
      final sent = <http.BaseRequest>[];
      final proxy = AiProxy(Uri.parse('https://api.example.com/ai'), headers: () async => {'Authorization': 'Bearer user-session'});
      final ai = OmniAI(
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        proxy: proxy,
        httpClient: MockClient((r) async {
          sent.add(r);
          return _answer('Hi');
        }),
      );
      expect(ai.xai.isConfigured, isTrue, reason: 'proxy mode counts providers as set up');
      expect(ai.apiKey('xai'), isNull, reason: 'the placeholder is not shown as a key');
      expect(await ai.ask('Hello', model: 'xai:grok-4'), 'Hi');
      final r = sent.single;
      expect(r.url.toString(), 'https://api.example.com/ai/api.x.ai/v1/chat/completions');
      expect(r.headers['Authorization'], 'Bearer user-session');
      expect(r.headers.values, isNot(contains(contains(AiProxy.placeholderKey))));
    });

    test('drops ?key= and leaves keyless and local requests alone', () async {
      final proxy = AiProxy(Uri.parse('https://p.example.com'));
      expect(proxy.rewrite(Uri.parse('https://generativelanguage.googleapis.com/v1beta/models?key=abc&pageSize=5')).toString(),
          'https://p.example.com/generativelanguage.googleapis.com/v1beta/models?pageSize=5');
      final seen = <Uri>[];
      final c = proxy.client(MockClient((r) async {
        seen.add(r.url);
        return http.Response('ok', 200);
      }));
      await c.get(Uri.parse('https://fal.media/files/cat.png'));
      await c.get(Uri.parse('http://localhost:11434/v1/models'), headers: {'Authorization': 'Bearer x'});
      await c.get(Uri.parse('https://api.openai.com/v1/models'), headers: {'Authorization': 'Bearer x'});
      expect(seen.map((u) => u.toString()), [
        'https://fal.media/files/cat.png',
        'http://localhost:11434/v1/models',
        'https://p.example.com/api.openai.com/v1/models',
      ]);
    });

    test('only the listed providers get the placeholder', () {
      final ai = OmniAI(keyStore: MemoryKeyStore(), loadSavedKeys: false, proxy: AiProxy(Uri.parse('https://p.example.com'), providers: {'openai'}));
      expect(ai.openAI.isConfigured, isTrue);
      expect(ai.anthropic.isConfigured, isFalse);
    });
  });

  group('middleware', () {
    test('usage adds up tokens per model and the cache answers repeats', () async {
      var n = 0;
      final ai = _ai(MockClient((r) async {
        n++;
        return _answer('Hi');
      }));
      final cache = CacheMiddleware();
      final lines = <String>[];
      ai.middleware.addAll([ai.usage, LoggingMiddleware(log: lines.add), cache]);
      await ai.ask('Hello', model: 'xai:grok-4');
      await ai.ask('Hello', model: 'xai:grok-4');
      expect(n, 1, reason: 'the second answer came from the cache');
      expect(ai.usage.calls, 2);
      expect(ai.usage.total.inputTokens, 20);
      expect(ai.usage.byModel.keys, ['xai:grok-4']);
      expect(lines, isNotEmpty);
    });

    test('DefaultSettingsMiddleware fills in settings', () async {
      Map<String, dynamic>? body;
      final ai = _ai(MockClient((r) async {
        body = jsonDecode(r.body) as Map<String, dynamic>;
        return _answer('Hi');
      }));
      ai.middleware.add(const DefaultSettingsMiddleware(temperature: 0.2));
      await ai.ask('Hello', model: 'xai:grok-4');
      expect(body!['temperature'], 0.2);
    });
  });

  group('keys and endpoints', () {
    test('new providers save and restore keys and endpoints', () async {
      final store = MemoryKeyStore();
      final ai = OmniAI(keyStore: store, loadSavedKeys: false);
      await ai.setApiKey('deepseek', 'sk-ds');
      await ai.setApiKey('ollama', 'http://192.168.1.5:11434');
      await ai.setEndpoint('azure', 'https://res.openai.azure.com');
      await ai.setApiKey('azure', 'az-key');
      await ai.setEndpoint('bedrock', 'eu-central-1');
      expect(await store.read('key.deepseek'), 'sk-ds');
      expect(await store.read('url.ollama'), 'http://192.168.1.5:11434');
      expect(await store.read('url.azure'), 'https://res.openai.azure.com');

      final again = OmniAI(keyStore: store);
      await again.ready;
      expect(again.deepSeek.apiKey, 'sk-ds');
      expect(again.ollama.serverUrl, 'http://192.168.1.5:11434');
      expect(again.azure.baseUrl, 'https://res.openai.azure.com/openai/v1');
      expect(again.azure.isConfigured, isTrue);
      expect(again.bedrock.region, 'eu-central-1');
      expect(again.apiKey('ollama'), 'http://192.168.1.5:11434');
      expect(again.endpoint('azure'), 'https://res.openai.azure.com');
    });

    test('every built-in provider has a unique id and appears in services', () {
      final ai = OmniAI(keyStore: MemoryKeyStore(), loadSavedKeys: false);
      final ids = [for (final p in ai.builtInProviders) p.id];
      expect(ids.toSet().length, ids.length);
      expect(ids, containsAll(['xai', 'deepseek', 'mistral', 'ollama', 'azure', 'bedrock', 'vertex', 'together', 'fireworks', 'cerebras']));
      expect(ids, containsAll(['perplexity', 'cohere', 'voyage', 'deepgram', 'assemblyai', 'cartesia', 'fal', 'replicate']));
      expect(ai.services.map((s) => s.id), containsAll(ids));
    });
  });

  group('rerank', () {
    test('Cohere reranks with the right request and orders results', () async {
      http.Request? sent;
      final ai = OmniAI(
        cohereKey: 'co-key',
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        httpClient: MockClient((r) async {
          sent = r;
          return http.Response(
              jsonEncode({
                'results': [
                  {'index': 2, 'relevance_score': 0.9},
                  {'index': 0, 'relevance_score': 0.4},
                ],
                'meta': {
                  'billed_units': {'search_units': 1},
                },
              }),
              200);
        }),
      );
      final r = await ai.rerank('reset password', ['a', 'b', 'c'], topN: 2);
      expect(sent!.url.toString(), 'https://api.cohere.com/v2/rerank');
      expect(jsonDecode(sent!.body), {
        'model': 'rerank-v3.5',
        'query': 'reset password',
        'documents': ['a', 'b', 'c'],
        'top_n': 2,
      });
      expect(r.documents, ['c', 'a']);
    });

    test('Voyage rerank goes to its endpoint', () async {
      Uri? url;
      final ai = OmniAI(
        voyageKey: 'pa-key',
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        httpClient: MockClient((r) async {
          url = r.url;
          return http.Response(
              jsonEncode({
                'data': [
                  {'index': 1, 'relevance_score': 0.8},
                ],
                'usage': {'total_tokens': 12},
              }),
              200);
        }),
      );
      final r = await ai.rerank('q', ['x', 'y'], model: 'voyage:rerank-2.5');
      expect(url.toString(), 'https://api.voyageai.com/v1/rerank');
      expect(r.documents, ['y']);
    });
  });

  group('image edits', () {
    test('OpenAI edits send the image and mask', () async {
      http.BaseRequest? sent;
      final ai = OmniAI(
        openAIKey: 'sk-test',
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        httpClient: MockClient((r) async {
          sent = r;
          return http.Response(
              jsonEncode({
                'data': [
                  {'b64_json': base64Encode([1, 2, 3])},
                ],
              }),
              200);
        }),
      );
      final out = await ai.editImage(
          image: Uint8List.fromList([9, 9]), mask: Uint8List.fromList([7]), prompt: 'A sunset sky', model: 'openai:gpt-image-1');
      expect(sent!.url.path, endsWith('/images/edits'));
      final body = utf8.decode((sent! as http.Request).bodyBytes, allowMalformed: true);
      expect(body, contains('name="mask"'));
      expect(body, contains('name="image'));
      expect(out.images.single.bytes, [1, 2, 3]);
    });
  });

  group('realtime', () {
    test('OpenAI session sets up, streams audio and text, and runs tools', () async {
      final t = _FakeTransport();
      final model = OpenAIProvider(apiKey: 'sk').realtimeModel('gpt-realtime');
      final tool = Tool(
        name: 'weather',
        description: 'Weather in a city',
        parametersJson: const {'type': 'object', 'properties': <String, dynamic>{}},
        execute: (input) async => 'sunny',
      );
      final connecting = model.connect(RealtimeConfig(instructions: 'Be brief.', voice: 'marin', tools: [tool]), transport: t);
      await Future<void>.delayed(Duration.zero);
      expect(t.sent.first['type'], 'session.update');
      expect(t.sent.first['session']['instructions'], 'Be brief.');
      expect(t.sent.first['session']['tools'][0]['name'], 'weather');
      t.reply({'type': 'session.updated'});
      final s = await connecting;
      final events = <RealtimeEvent>[];
      s.events.listen(events.add);
      t.reply({'type': 'response.output_audio.delta', 'delta': base64Encode([1, 0, 2, 0])});
      t.reply({'type': 'response.output_audio_transcript.delta', 'delta': 'Hel'});
      t.reply({'type': 'response.function_call_arguments.done', 'call_id': 'c1', 'name': 'weather', 'arguments': '{}'});
      t.reply({
        'type': 'response.done',
        'response': {'status': 'completed'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(events.whereType<RealtimeAudio>().single.pcm16, [1, 0, 2, 0]);
      expect(events.whereType<RealtimeTranscript>().first.text, 'Hel');
      expect(events.whereType<RealtimeTurnDone>(), hasLength(1));
      final output = t.sent.firstWhere((m) => m['type'] == 'conversation.item.create');
      expect(output['item']['call_id'], 'c1');
      expect(output['item']['output'], contains('sunny'));
      expect(t.sent.last['type'], 'response.create');
      s.sendAudio(Uint8List.fromList([5, 6]));
      expect(t.sent.last, {'type': 'input_audio_buffer.append', 'audio': base64Encode([5, 6])});
      await s.close();
    });

    test('realtime models are listed, not filtered out', () {
      expect(OpenAIProvider.modelType('gpt-realtime'), ModelType.realtime);
      expect(OpenAIProvider.modelType('gpt-4o-transcribe'), ModelType.transcription);
      expect(OmniAI(keyStore: MemoryKeyStore(), loadSavedKeys: false).realtimeModel('google:gemini-live-2.5-flash-preview'), isA<GeminiLiveModel>());
    });
  });

  group('files and batches', () {
    test('Anthropic sends an uploaded file by id with the files beta', () async {
      Map<String, dynamic>? body;
      Map<String, String>? headers;
      final p = AnthropicProvider(
        apiKey: 'sk-ant',
        httpClient: MockClient((r) async {
          body = jsonDecode(r.body) as Map<String, dynamic>;
          headers = r.headers;
          return http.Response('event: message_stop\ndata: {"type":"message_stop"}\n\n', 200, headers: {'content-type': 'text/event-stream'});
        }),
      );
      const file = ProviderFile(id: 'file_123', provider: 'anthropic', filename: 'r.pdf', mediaType: 'application/pdf');
      await p.languageModel('claude-sonnet-5-5').stream(LanguageModelRequest(messages: [
        Message.user('Summarize', files: [FilePart.uploaded(file)]),
      ])).drain<void>();
      final content = (body!['messages'] as List).first['content'] as List;
      expect(content.any((c) => c is Map && c['source']?['file_id'] == 'file_123'), isTrue);
      expect(headers!['anthropic-beta'], contains('files-api'));
    });

    test('Anthropic batches post every request with its id', () async {
      Map<String, dynamic>? body;
      final p = AnthropicProvider(
        apiKey: 'sk-ant',
        httpClient: MockClient((r) async {
          body = jsonDecode(r.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({'id': 'msgbatch_1', 'processing_status': 'in_progress', 'request_counts': <String, dynamic>{}}), 200);
        }),
      );
      final job = await p.batches.create([
        BatchRequest.prompt('a', modelId: 'claude-haiku-5-5', prompt: 'One'),
        BatchRequest.prompt('b', modelId: 'claude-haiku-5-5', prompt: 'Two'),
      ]);
      expect(job.id, 'msgbatch_1');
      final reqs = body!['requests'] as List;
      expect([for (final r in reqs) r['custom_id']], ['a', 'b']);
      expect(reqs.first['params']['model'], 'claude-haiku-5-5');
    });
  });
}
