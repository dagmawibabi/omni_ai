import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omni_ai/omni_ai.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _sse(List<Map<String, dynamic>> events) => http.Response(
      events.map((e) => 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n').join(),
      200,
      headers: {'content-type': 'text/event-stream'},
    );

Map<String, dynamic> _completed({Map<String, dynamic>? usage}) => {
      'type': 'response.completed',
      'response': {
        'id': 'resp_1',
        'status': 'completed',
        'usage': usage ??
            {
              'input_tokens': 50,
              'output_tokens': 20,
              'input_tokens_details': {'cached_tokens': 10},
              'output_tokens_details': {'reasoning_tokens': 8},
            },
      },
    };

List<Map<String, dynamic>> _text(String text) => [
      {
        'type': 'response.created',
        'response': {'id': 'resp_t'},
      },
      {'type': 'response.output_text.delta', 'item_id': 'msg_1', 'output_index': 0, 'delta': text},
      {
        'type': 'response.output_item.done',
        'item': {
          'type': 'message',
          'id': 'msg_1',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': text, 'annotations': []},
          ],
        },
      },
      _completed(),
    ];

final _reasonThenCall = <Map<String, dynamic>>[
  {
    'type': 'response.created',
    'response': {'id': 'resp_a'},
  },
  {
    'type': 'response.output_item.added',
    'item': {'type': 'reasoning', 'id': 'rs_1', 'summary': []},
  },
  {'type': 'response.reasoning_summary_part.added', 'item_id': 'rs_1', 'summary_index': 0},
  {'type': 'response.reasoning_summary_text.delta', 'item_id': 'rs_1', 'summary_index': 0, 'delta': 'Checking weather.'},
  {
    'type': 'response.output_item.done',
    'item': {
      'type': 'reasoning',
      'id': 'rs_1',
      'encrypted_content': 'ENC',
      'summary': [
        {'type': 'summary_text', 'text': 'Checking weather.'},
      ],
    },
  },
  {
    'type': 'response.output_item.added',
    'item': {'type': 'function_call', 'id': 'fc_1', 'call_id': 'call_1', 'name': 'weather', 'arguments': ''},
  },
  {'type': 'response.function_call_arguments.delta', 'item_id': 'fc_1', 'delta': '{"city":"Rome"}'},
  {
    'type': 'response.output_item.done',
    'item': {'type': 'function_call', 'id': 'fc_1', 'call_id': 'call_1', 'name': 'weather', 'arguments': '{"city":"Rome"}'},
  },
  _completed(),
];

Map<String, dynamic> _body(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('OpenAIProvider', () {
    test('tells reasoning models apart and sorts model ids by job', () {
      expect(OpenAIProvider.isReasoningModel('gpt-6-luna'), isTrue);
      expect(OpenAIProvider.isReasoningModel('gpt-5.4-mini'), isTrue);
      expect(OpenAIProvider.isReasoningModel('o4-mini'), isTrue);
      expect(OpenAIProvider.isReasoningModel('gpt-4.1'), isFalse);
      expect(OpenAIProvider.isReasoningModel('chat-latest'), isFalse);
      expect(OpenAIProvider.modelType('text-embedding-3-small'), ModelType.embedding);
      expect(OpenAIProvider.modelType('gpt-image-2.6-flare'), ModelType.image);
      expect(OpenAIProvider.modelType('gpt-transcribe'), ModelType.transcription);
      expect(OpenAIProvider.modelType('gpt-4o-mini-tts'), ModelType.speech);
      expect(OpenAIProvider.modelType('gpt-realtime-2'), ModelType.realtime);
      expect(OpenAIProvider.modelType('omni-moderation-latest'), isNull);
      expect(OpenAIProvider.modelType('gpt-6.2-astra'), ModelType.text);
    });

    test('Responses API: streams a reasoning summary and a tool call, then replays the turn with encrypted reasoning', () async {
      final sent = <http.Request>[];
      final p = OpenAIProvider(
        apiKey: 'sk-test',
        organization: 'org_1',
        httpClient: MockClient((r) async {
          sent.add(r);
          return _sse(sent.length == 1 ? _reasonThenCall : _text('Warm in Rome.'));
        }),
      );
      final r = await generateText(
        model: p.languageModel('gpt-6-luna'),
        system: 'Be brief.',
        prompt: 'Weather in Rome?',
        tools: [Tool(name: 'weather', description: 'Weather', execute: (i) => 'warm')],
        maxSteps: 3,
        reasoning: ReasoningEffort.low,
        temperature: 0.5,
        maxOutputTokens: 500,
      );

      expect(r.text, 'Warm in Rome.');
      expect(r.reasoning, 'Checking weather.');
      expect(r.toolCalls.single.id, 'call_1');
      expect(r.toolCalls.single.input, {'city': 'Rome'});
      expect(r.steps.first.finishReason, FinishReason.toolCalls);
      expect(r.steps.first.usage.inputTokens, 50);
      expect(r.steps.first.usage.cachedInputTokens, 10);
      expect(r.steps.first.usage.reasoningTokens, 8);

      final first = sent.first;
      expect(first.url.toString(), 'https://api.openai.com/v1/responses');
      expect(first.headers['Authorization'], 'Bearer sk-test');
      expect(first.headers['OpenAI-Organization'], 'org_1');
      final b1 = _body(first);
      expect(b1['model'], 'gpt-6-luna');
      expect(b1['store'], isFalse);
      expect(b1['stream'], isTrue);
      expect(b1['include'], ['reasoning.encrypted_content']);
      expect(b1['reasoning'], {'effort': 'low', 'summary': 'auto'});
      expect(b1['max_output_tokens'], 500);
      expect(b1.containsKey('temperature'), isFalse, reason: 'reasoning models refuse temperature');
      expect((b1['input'] as List).first, {'role': 'developer', 'content': 'Be brief.'});
      expect((b1['tools'] as List).single['type'], 'function');
      expect((b1['tools'] as List).single['name'], 'weather');

      final input = _body(sent[1])['input'] as List;
      expect(input.map((i) => i['type'] ?? i['role']), ['developer', 'user', 'reasoning', 'function_call', 'function_call_output']);
      expect(input[2]['encrypted_content'], 'ENC');
      expect(input[3]['call_id'], 'call_1');
      expect(input[4], {'type': 'function_call_output', 'call_id': 'call_1', 'output': 'warm'});
    });

    test('older chat models get temperature and a system role, and no reasoning fields', () {
      final p = OpenAIProvider(apiKey: 'k');
      final b = p.responsesBody(
        'gpt-4.1',
        LanguageModelRequest(
          messages: [Message.system('S'), Message.user('hi')],
          temperature: 0.3,
          reasoning: ReasoningEffort.high,
          responseFormat: const ResponseFormat.json(schema: {'type': 'object'}),
          providerOptions: const OpenAIOptions(webSearch: true, verbosity: 'low').toJson(),
        ),
      );
      expect(b['temperature'], 0.3);
      expect(b.containsKey('reasoning'), isFalse);
      expect(b.containsKey('include'), isFalse);
      expect((b['input'] as List).first, {'role': 'system', 'content': 'S'});
      expect(b['tools'], [
        {'type': 'web_search'},
      ]);
      expect(b['text'], {
        'format': {
          'type': 'json_schema',
          'name': 'response',
          'schema': {'type': 'object'},
          'strict': false,
        },
        'verbosity': 'low',
      });
      expect(b.containsKey('openai'), isFalse);
    });

    test('files become input_image and input_file items', () {
      final p = OpenAIProvider(apiKey: 'k');
      final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0, 0]);
      final input = p.inputJson([
        Message.user('See', files: [
          FilePart.image(png),
          FilePart.pdf(Uint8List.fromList(utf8.encode('%PDF')), filename: 'r.pdf'),
          FilePart(url: Uri.parse('https://example.com/a.pdf'), mediaType: 'application/pdf'),
        ]),
      ]);
      final c = (input.single['content'] as List);
      expect(c[0], {'type': 'input_text', 'text': 'See'});
      expect(c[1]['type'], 'input_image');
      expect(c[1]['image_url'], startsWith('data:image/png;base64,'));
      expect(c[2]['type'], 'input_file');
      expect(c[2]['filename'], 'r.pdf');
      expect(c[2]['file_data'], startsWith('data:application/pdf;base64,'));
      expect(c[3], {'type': 'input_file', 'file_url': 'https://example.com/a.pdf'});
    });

    test('web sources and generated images stream out', () async {
      final png = base64Encode([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => _sse([
              {
                'type': 'response.output_item.done',
                'item': {'type': 'web_search_call', 'id': 'ws_1', 'status': 'completed'},
              },
              {'type': 'response.output_text.delta', 'delta': 'Here.'},
              {
                'type': 'response.output_text.annotation.added',
                'annotation': {'type': 'url_citation', 'url': 'https://dart.dev', 'title': 'Dart'},
              },
              {
                'type': 'response.output_item.done',
                'item': {'type': 'image_generation_call', 'id': 'ig_1', 'result': png, 'output_format': 'png'},
              },
              _completed(),
            ])),
      );
      final r = await generateText(model: p.languageModel('gpt-6-luna'), prompt: 'x', outputImages: true);
      expect(r.text, 'Here.');
      expect(r.sources.single.url, 'https://dart.dev');
      expect(r.files.single.mediaType, 'image/png');
      // The stored turn keeps the item, not the picture.
      final out = ((r.responseMessages.first.providerData!['openai'] as Map)['output'] as List);
      expect((out.last as Map).containsKey('result'), isFalse);
    });

    test('retries a refused reasoning request without summaries or encrypted reasoning', () async {
      final sent = <http.Request>[];
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          if (sent.length == 1) {
            return http.Response(
                jsonEncode({
                  'error': {'message': 'Your organization must be verified to generate reasoning summaries.'}
                }),
                400);
          }
          return _sse(_text('ok'));
        }),
      );
      final r = await generateText(model: p.languageModel('gpt-6-luna'), prompt: 'x', reasoning: ReasoningEffort.minimal);
      expect(r.text, 'ok');
      final b2 = _body(sent[1]);
      expect(b2['reasoning'], {'effort': 'low'});
      expect(b2.containsKey('include'), isFalse);
    });

    test('a failed response throws with its message', () async {
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => _sse([
              {
                'type': 'response.failed',
                'response': {
                  'error': {'message': 'Server overloaded'},
                },
              },
            ])),
      );
      await expectLater(
        generateText(model: p.languageModel('gpt-4.1'), prompt: 'x'),
        throwsA(isA<AiException>().having((e) => e.message, 'message', 'Server overloaded')),
      );
    });

    test('messages with audio go through Chat Completions with max_completion_tokens', () async {
      final sent = <http.Request>[];
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response(
            'data: ${jsonEncode({
                  'choices': [
                    {
                      'index': 0,
                      'delta': {'content': 'Heard it.'},
                      'finish_reason': 'stop',
                    },
                  ],
                })}\n\ndata: [DONE]\n\n',
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }),
      );
      final wav = Uint8List.fromList([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45]);
      final r = await generateText(
        model: p.languageModel('gpt-audio-1.5'),
        prompt: 'What is said?',
        files: [FilePart.audio(wav)],
        maxOutputTokens: 100,
        providerOptions: const OpenAIOptions(verbosity: 'low').toJson(),
      );
      expect(r.text, 'Heard it.');
      expect(sent.single.url.path, '/v1/chat/completions');
      final b = _body(sent.single);
      expect(b['max_completion_tokens'], 100);
      expect(b.containsKey('max_tokens'), isFalse);
      expect(b.containsKey('openai'), isFalse);
      final content = ((b['messages'] as List).last as Map)['content'] as List;
      expect(content.last['type'], 'input_audio');
    });

    test('images: gpt-image gets a size from the aspect ratio and no response_format', () async {
      final sent = <http.Request>[];
      final png = base64Encode([0x89, 0x50, 0x4E, 0x47, 9, 9]);
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response(
              jsonEncode({
                'output_format': 'png',
                'data': [
                  {'b64_json': png},
                ],
                'usage': {'input_tokens': 10, 'output_tokens': 100},
              }),
              200);
        }),
      );
      final r = await p.imageModel('gpt-image-2.6-flare').generate(const ImageRequest(prompt: 'a cat', aspectRatio: '16:9'));
      expect(r.image.mediaType, 'image/png');
      expect(r.usage.outputTokens, 100);
      final b = _body(sent.single);
      expect(sent.single.url.path, '/v1/images/generations');
      expect(b['size'], '1536x1024');
      expect(b.containsKey('response_format'), isFalse);

      await p.imageModel('dall-e-3').generate(const ImageRequest(prompt: 'a cat', aspectRatio: '9:16'));
      final d = _body(sent.last);
      expect(d['size'], '1024x1792');
      expect(d['response_format'], 'b64_json');
    });

    test('speech, transcription and embeddings use the usual endpoints', () async {
      final sent = <http.BaseRequest>[];
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          if (r.url.path.endsWith('/audio/speech')) return http.Response.bytes([0x49, 0x44, 0x33, 1], 200);
          if (r.url.path.endsWith('/audio/transcriptions')) return http.Response(jsonEncode({'text': ' hello '}), 200);
          return http.Response(
              jsonEncode({
                'data': [
                  {
                    'index': 0,
                    'embedding': [0.1, 0.2],
                  },
                ],
              }),
              200);
        }),
      );
      final audio = await p.speechModel('gpt-4o-mini-tts').speak(const SpeechRequest(text: 'hi', voice: 'marin'));
      expect(audio.mediaType, 'audio/mpeg');
      final t = await p.transcriptionModel('gpt-transcribe').transcribe(TranscriptionRequest(audio: Uint8List.fromList([1, 2, 3])));
      expect(t.text, 'hello');
      final e = await p.embeddingModel('text-embedding-3-small').embed(['x']);
      expect(e.embeddings.single, [0.1, 0.2]);
      expect(sent.map((r) => r.url.path), ['/v1/audio/speech', '/v1/audio/transcriptions', '/v1/embeddings']);
      expect((await p.listVoices()).map((v) => v.id), contains('marin'));
    });

    test('lists models by job and verifies the key', () async {
      final p = OpenAIProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => http.Response(
            jsonEncode({
              'data': [
                {'id': 'gpt-6-luna', 'created': 1780000000, 'owned_by': 'openai'},
                {'id': 'gpt-image-2.6-flare', 'created': 1780000000},
                {'id': 'gpt-realtime-2', 'created': 1780000000},
                {'id': 'text-embedding-3-small', 'created': 1700000000},
              ],
            }),
            200)),
      );
      final models = await p.listModels();
      expect(models.map((m) => m.id),
          ['openai:gpt-6-luna', 'openai:gpt-image-2.6-flare', 'openai:gpt-realtime-2', 'openai:text-embedding-3-small']);
      expect(models[2].types, {ModelType.realtime});
      expect(models.first.reasoning, isTrue);
      expect(models.first.types, {ModelType.text});
      expect(models[1].types, {ModelType.image});
      expect(models.first.releaseDate, '2026-05-28');
      expect(await p.verify(), isNull);
    });

    test('is registered on OmniAI and takes a key like the others', () async {
      final ai = OmniAI(openAIKey: 'sk-1', loadSavedKeys: false, keyStore: MemoryKeyStore());
      expect(ai.provider('openai'), same(ai.openAI));
      expect(ai.openAI.isConfigured, isTrue);
      expect(ai.apiKey('openai'), 'sk-1');
      await ai.setApiKey('openai', 'sk-2', persist: false);
      expect(ai.openAI.apiKey, 'sk-2');
      expect(ai.languageModel('openai:gpt-6-luna'), isA<OpenAIResponsesModel>());
      expect(ai.imageModel('openai:gpt-image-2.6-flare'), isA<OpenAIImagesModel>());
    });
  });
}
