import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omni_ai/omni_ai.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Anthropic-style SSE: `event:` lines plus `data:` lines.
http.Response _sse(List<Map<String, dynamic>> events) => http.Response(
      events.map((e) => 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n').join(),
      200,
      headers: {'content-type': 'text/event-stream'},
    );

List<Map<String, dynamic>> _textReply(String text, {String stop = 'end_turn', int index = 0}) => [
      {
        'type': 'message_start',
        'message': {
          'id': 'msg_1',
          'usage': {'input_tokens': 10, 'output_tokens': 1},
        },
      },
      {
        'type': 'content_block_start',
        'index': index,
        'content_block': {'type': 'text', 'text': ''},
      },
      {
        'type': 'content_block_delta',
        'index': index,
        'delta': {'type': 'text_delta', 'text': text},
      },
      {'type': 'content_block_stop', 'index': index},
      {
        'type': 'message_delta',
        'delta': {'stop_reason': stop},
        'usage': {'output_tokens': 5},
      },
      {'type': 'message_stop'},
    ];

/// Thinking, then a tool call.
final _thinkThenCall = <Map<String, dynamic>>[
  {
    'type': 'message_start',
    'message': {
      'id': 'msg_a',
      'usage': {'input_tokens': 20, 'cache_read_input_tokens': 100, 'cache_creation_input_tokens': 5, 'output_tokens': 1},
    },
  },
  {
    'type': 'content_block_start',
    'index': 0,
    'content_block': {'type': 'thinking', 'thinking': ''},
  },
  {
    'type': 'content_block_delta',
    'index': 0,
    'delta': {'type': 'thinking_delta', 'thinking': 'Need the weather.'},
  },
  {
    'type': 'content_block_delta',
    'index': 0,
    'delta': {'type': 'signature_delta', 'signature': 'sig-123'},
  },
  {'type': 'content_block_stop', 'index': 0},
  {
    'type': 'content_block_start',
    'index': 1,
    'content_block': {'type': 'tool_use', 'id': 'toolu_1', 'name': 'weather', 'input': {}},
  },
  {
    'type': 'content_block_delta',
    'index': 1,
    'delta': {'type': 'input_json_delta', 'partial_json': '{"city":'},
  },
  {
    'type': 'content_block_delta',
    'index': 1,
    'delta': {'type': 'input_json_delta', 'partial_json': '"Paris"}'},
  },
  {'type': 'content_block_stop', 'index': 1},
  {
    'type': 'message_delta',
    'delta': {'stop_reason': 'tool_use'},
    'usage': {'output_tokens': 30},
  },
  {'type': 'message_stop'},
];

Map<String, dynamic> _body(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('ClaudeModelTraits', () {
    test('reads model ids old and new', () {
      expect(ClaudeModelTraits.of('claude-opus-5-5').version, 5.5);
      expect(ClaudeModelTraits.of('claude-opus-5').version, 5.0);
      expect(ClaudeModelTraits.of('claude-sonnet-4-20250514').version, 4.0);
      expect(ClaudeModelTraits.of('claude-opus-4-5-20251101').version, 4.5);
      expect(ClaudeModelTraits.of('claude-3-7-sonnet-latest').family, 'sonnet');
      expect(ClaudeModelTraits.of('claude-3-7-sonnet-latest').version, 3.7);
      expect(ClaudeModelTraits.of('anthropic/claude-haiku-4-5').budgetThinking, isTrue);
      expect(ClaudeModelTraits.of('claude-fable-5-2').alwaysThinks, isTrue);
      expect(ClaudeModelTraits.of('claude-opus-5-5').forbidsForcedTools, isTrue);
      expect(ClaudeModelTraits.of('claude-opus-4-8').forbidsForcedTools, isFalse);
      expect(ClaudeModelTraits.of('claude-sonnet-5-5').betweenToolsOnly, isTrue);
      expect(ClaudeModelTraits.of('claude-sonnet-4-6').dynamicWebTools, isTrue);
      expect(ClaudeModelTraits.of('claude-haiku-4-5').dynamicWebTools, isFalse);
      expect(ClaudeModelTraits.of('claude-something-new').budgetThinking, isFalse);
    });
  });

  group('AnthropicProvider', () {
    test('streams thinking and a tool call, runs the tool, and sends the turn back unchanged', () async {
      final sent = <http.Request>[];
      final p = AnthropicProvider(
        apiKey: 'sk-ant-test',
        httpClient: MockClient((r) async {
          sent.add(r);
          return _sse(sent.length == 1 ? _thinkThenCall : _textReply('Sunny in Paris.'));
        }),
      );
      final weather = Tool(
        name: 'weather',
        description: 'Weather for a city',
        parameters: Schema.object({'city': Schema.string()}),
        execute: (i) => {'city': i['city'], 'sky': 'sunny'},
      );
      final r = await generateText(
        model: p.languageModel('claude-opus-5-5'),
        system: 'Be brief.',
        prompt: 'Weather in Paris?',
        tools: [weather],
        maxSteps: 3,
        reasoning: ReasoningEffort.high,
        temperature: 0.2,
      );

      expect(r.text, 'Sunny in Paris.');
      expect(r.reasoning, 'Need the weather.');
      expect(r.toolCalls.single.input, {'city': 'Paris'});
      expect(r.steps.first.finishReason, FinishReason.toolCalls);
      expect(r.steps.first.usage.inputTokens, 125);
      expect(r.steps.first.usage.cachedInputTokens, 100);
      expect(r.steps.first.usage.outputTokens, 30);

      final first = sent.first;
      expect(first.url.toString(), 'https://api.anthropic.com/v1/messages');
      expect(first.headers['x-api-key'], 'sk-ant-test');
      expect(first.headers['anthropic-version'], '2026-10-21');
      expect(first.headers['anthropic-beta'], contains('server-side-fallback-2026-07-01'));
      final b1 = _body(first);
      expect(b1['model'], 'claude-opus-5-5');
      expect(b1['system'], 'Be brief.');
      expect(b1['stream'], isTrue);
      expect(b1['max_tokens'], 64000);
      expect(b1['thinking'], {'type': 'adaptive', 'display': 'summarized'});
      expect(b1['output_config'], {'effort': 'high'});
      expect(b1['cache_control'], {'type': 'ephemeral'});
      expect(b1['fallbacks'], 'default');
      expect(b1.containsKey('temperature'), isFalse, reason: 'the 2026-10-21 API refuses sampling parameters');
      expect((b1['tools'] as List).single, {
        'name': 'weather',
        'description': 'Weather for a city',
        'input_schema': weather.parameters,
      });

      final msgs = _body(sent[1])['messages'] as List;
      expect(msgs, hasLength(3));
      final assistant = msgs[1] as Map;
      expect(assistant['role'], 'assistant');
      expect((assistant['content'] as List).first, {'type': 'thinking', 'thinking': 'Need the weather.', 'signature': 'sig-123'});
      expect((assistant['content'] as List)[1], {
        'type': 'tool_use',
        'id': 'toolu_1',
        'name': 'weather',
        'input': {'city': 'Paris'},
      });
      final results = (msgs[2] as Map)['content'] as List;
      expect(msgs[2]['role'], 'user');
      expect(results.single['type'], 'tool_result');
      expect(results.single['tool_use_id'], 'toolu_1');
      expect(jsonDecode(results.single['content'] as String), {'city': 'Paris', 'sky': 'sunny'});
    });

    test('maps reasoning levels per model', () {
      final p = AnthropicProvider(apiKey: 'k');
      Map<String, dynamic> body(String model, ReasoningEffort? e) =>
          p.buildBody(model, LanguageModelRequest(messages: [Message.user('hi')], reasoning: e), stream: true).body;

      // Older models: a thinking budget below max_tokens, no effort.
      final haiku = body('claude-haiku-4-5', ReasoningEffort.medium);
      expect(haiku['thinking'], {'type': 'enabled', 'budget_tokens': 8192});
      expect(haiku['max_tokens'], greaterThan(8192));
      expect(haiku.containsKey('output_config'), isFalse);
      expect(body('claude-haiku-4-5', null).containsKey('thinking'), isFalse);

      // Opus 5.5 can't turn thinking off: low effort instead.
      final opusOff = body('claude-opus-5-5', ReasoningEffort.none);
      expect(opusOff.containsKey('thinking'), isFalse);
      expect(opusOff['output_config'], {'effort': 'low'});

      // Sonnet 5.5 turns it off with between_tools; Opus 4.8 with disabled.
      expect(body('claude-sonnet-5-5', ReasoningEffort.none)['thinking'], {'type': 'between_tools'});
      expect(body('claude-opus-4-8', ReasoningEffort.none)['thinking'], {'type': 'disabled'});

      // Opus 4.6 has no xhigh; Opus 4.8 does. 4.6 shows summaries by default.
      expect(body('claude-opus-4-6', ReasoningEffort.xhigh)['output_config'], {'effort': 'high'});
      expect(body('claude-opus-4-6', ReasoningEffort.xhigh)['thinking'], {'type': 'adaptive'});
      expect(body('claude-opus-4-8', ReasoningEffort.xhigh)['output_config'], {'effort': 'xhigh'});

      // No reasoning given: models that think anyway show summaries;
      // Opus 4.8 is left as it is.
      expect(body('claude-opus-5-5', null)['thinking'], {'type': 'adaptive', 'display': 'summarized'});
      expect(body('claude-opus-4-8', null).containsKey('thinking'), isFalse);
      expect(body('claude-opus-4-8', null).containsKey('fallbacks'), isFalse);
    });

    test('forced tool use becomes auto with an instruction where the model refuses it', () {
      final p = AnthropicProvider(apiKey: 'k');
      final tool = Tool(name: 'save', description: 'Save it');
      Map<String, dynamic> body(String model) => p
          .buildBody(model, LanguageModelRequest(messages: [Message.user('hi')], tools: [tool], toolChoice: const ToolChoice.tool('save')),
              stream: true)
          .body;

      final opus55 = body('claude-opus-5-5');
      expect(opus55['tool_choice'], {'type': 'auto'});
      expect(opus55['system'], contains('`save`'));

      final opus48 = body('claude-opus-4-8');
      expect(opus48['tool_choice'], {'type': 'tool', 'name': 'save'});
      expect(opus48.containsKey('thinking'), isFalse);
    });

    test('sends images, PDFs and text files; merges tool results with the files that follow', () {
      final p = AnthropicProvider(apiKey: 'k');
      final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0]);
      final body = p
          .buildBody(
            'claude-opus-5-5',
            LanguageModelRequest(messages: [
              Message.user('Look', files: [
                FilePart.image(png),
                FilePart.pdf(Uint8List.fromList(utf8.encode('%PDF-1.4')), filename: 'a.pdf'),
                FilePart(bytes: Uint8List.fromList(utf8.encode('a,b')), mediaType: 'text/csv', filename: 'x.csv'),
                FilePart.imageUrl('https://example.com/cat.jpg'),
              ]),
              const Message(Role.assistant, [ToolCallPart(id: 't1', name: 'shot', input: {})]),
              Message.toolResults([const ToolResultPart(toolCallId: 't1', toolName: 'shot', output: 'done', isError: true)]),
              Message(Role.user, [const TextPart('The files'), FilePart.image(png)]),
            ]),
            stream: true,
          )
          .body;
      final msgs = body['messages'] as List;
      final first = (msgs[0] as Map)['content'] as List;
      expect(first[0], {'type': 'text', 'text': 'Look'});
      expect(first[1]['source'], {'type': 'base64', 'media_type': 'image/png', 'data': base64Encode(png)});
      expect(first[2]['type'], 'document');
      expect(first[2]['title'], 'a.pdf');
      expect(first[2]['source']['media_type'], 'application/pdf');
      expect(first[3]['source'], {'type': 'text', 'media_type': 'text/plain', 'data': 'a,b'});
      expect(first[4]['source'], {'type': 'url', 'url': 'https://example.com/cat.jpg'});

      expect(msgs, hasLength(3), reason: 'tool results and the following files form one user turn');
      final last = (msgs[2] as Map)['content'] as List;
      expect(last[0]['type'], 'tool_result');
      expect(last[0]['is_error'], isTrue);
      expect(last[1], {'type': 'text', 'text': 'The files'});
      expect(last[2]['type'], 'image');

      expect(
        () => p.buildBody(
            'claude-opus-5-5',
            LanguageModelRequest(messages: [
              Message.user('x', files: [FilePart.audio(png, mediaType: 'audio/wav')])
            ]),
            stream: true),
        throwsA(isA<UnsupportedFeatureException>()),
      );
    });

    test('web search: sources stream, pause_turn continues, built-in tool versions follow the model', () async {
      final sent = <http.Request>[];
      final paused = <Map<String, dynamic>>[
        {
          'type': 'message_start',
          'message': {
            'usage': {'input_tokens': 5, 'output_tokens': 0},
          },
        },
        {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'server_tool_use', 'id': 'srv_1', 'name': 'web_search', 'input': {}},
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'input_json_delta', 'partial_json': '{"query":"flutter"}'},
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'content_block_start',
          'index': 1,
          'content_block': {
            'type': 'web_search_tool_result',
            'tool_use_id': 'srv_1',
            'content': [
              {'type': 'web_search_result', 'url': 'https://flutter.dev', 'title': 'Flutter'},
            ],
          },
        },
        {'type': 'content_block_stop', 'index': 1},
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'pause_turn'},
          'usage': {'output_tokens': 3},
        },
      ];
      final p = AnthropicProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          return _sse(sent.length == 1 ? paused : _textReply('Flutter 4 shipped.'));
        }),
      );
      final r = await generateText(
        model: p.languageModel('claude-sonnet-5-5'),
        prompt: 'News?',
        providerOptions: const AnthropicOptions(webSearch: true, webSearchMaxUses: 2, cache: false).toJson(),
      );
      expect(r.text, 'Flutter 4 shipped.');
      expect(r.sources.single.url, 'https://flutter.dev');
      expect(r.steps, hasLength(1));
      expect(r.usage.outputTokens, 8);

      final b1 = _body(sent[0]);
      expect(b1['tools'], [
        {'type': 'web_search_20260209', 'name': 'web_search', 'max_uses': 2},
      ]);
      expect(b1.containsKey('cache_control'), isFalse);
      expect(b1.containsKey('anthropic'), isFalse, reason: 'options are not sent as a body field');
      final cont = (_body(sent[1])['messages'] as List).last as Map;
      expect(cont['role'], 'assistant');
      expect((cont['content'] as List).map((b) => b['type']), ['server_tool_use', 'web_search_tool_result']);
      expect((cont['content'] as List).first['input'], {'query': 'flutter'});

      final old = AnthropicOptions.from(const AnthropicOptions(webSearch: true, webFetch: true).toJson())
          .serverTools(ClaudeModelTraits.of('claude-haiku-4-5'));
      expect(old.map((t) => t['type']), ['web_search_20250305', 'web_fetch_20250910']);
    });

    test('retries once without the optional extras when the API refuses them', () async {
      final sent = <http.Request>[];
      final p = AnthropicProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          if (sent.length == 1) {
            return http.Response(
                jsonEncode({
                  'type': 'error',
                  'error': {'type': 'invalid_request_error', 'message': 'fallbacks: unknown'}
                }),
                400);
          }
          return _sse(_textReply('{"ok":true}'));
        }),
      );
      final r = await generateObject(
        model: p.languageModel('claude-opus-5-5'),
        schema: Schema.object({'ok': Schema.boolean()}),
        prompt: 'ok?',
      );
      expect(r.object, {'ok': true});
      final b1 = _body(sent[0]);
      expect(b1['fallbacks'], 'default');
      expect((b1['output_config'] as Map)['format']['type'], 'json_schema');
      final b2 = _body(sent[1]);
      expect(b2.containsKey('fallbacks'), isFalse);
      expect(b2.containsKey('cache_control'), isFalse);
      expect(b2.containsKey('output_config'), isFalse);
      expect(b2['system'], contains('JSON Schema'));
      expect(sent[1].headers['anthropic-beta'], isNull);
    });

    test('reports a refusal and a mid-stream error', () async {
      final p = AnthropicProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => _sse(_textReply('No.', stop: 'refusal'))),
      );
      final r = await generateText(model: p.languageModel('claude-opus-5-5'), prompt: 'x');
      expect(r.finishReason, FinishReason.contentFilter);

      final busy = AnthropicProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => _sse([
              {
                'type': 'error',
                'error': {'type': 'overloaded_error', 'message': 'Overloaded'},
              },
            ])),
      );
      await expectLater(
        generateText(model: busy.languageModel('claude-opus-5-5'), prompt: 'x'),
        throwsA(isA<AiException>().having((e) => e.statusCode, 'status', 529).having((e) => e.message, 'message', 'Overloaded')),
      );
    });

    test('lists models with limits, verifies the key, counts tokens', () async {
      final seen = <http.Request>[];
      final p = AnthropicProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          seen.add(r);
          if (r.url.path.endsWith('count_tokens')) return http.Response(jsonEncode({'input_tokens': 42}), 200);
          if (r.url.queryParameters['limit'] == '1') return http.Response(jsonEncode({'data': [], 'has_more': false}), 200);
          final page2 = r.url.queryParameters['after_id'] == 'claude-opus-5-5';
          return http.Response(
            jsonEncode({
              'data': [
                if (!page2)
                  {
                    'id': 'claude-opus-5-5',
                    'display_name': 'Claude Opus 5.5',
                    'created_at': '2026-10-01T00:00:00Z',
                    'max_input_tokens': 1000000,
                    'max_tokens': 128000,
                    'capabilities': {
                      'image_input': {'supported': true},
                      'pdf_input': {'supported': true},
                      'structured_outputs': {'supported': true},
                      'thinking': {'supported': true},
                    },
                  }
                else
                  {'id': 'claude-haiku-4-5', 'display_name': 'Claude Haiku 4.5'},
              ],
              'has_more': !page2,
              'last_id': page2 ? 'claude-haiku-4-5' : 'claude-opus-5-5',
            }),
            200,
          );
        }),
      );
      final models = await p.listModels();
      expect(models.map((m) => m.id), ['anthropic:claude-opus-5-5', 'anthropic:claude-haiku-4-5']);
      final opus = models.first;
      expect(opus.name, 'Claude Opus 5.5');
      expect(opus.contextWindow, 1000000);
      expect(opus.maxOutput, 128000);
      expect(opus.inputModalities, ['text', 'image', 'pdf']);
      expect(opus.structuredOutput, isTrue);
      expect(opus.releaseDate, '2026-10-01');
      expect(opus.family, 'opus');

      expect(await p.verify(), isNull);
      expect(await p.countTokens('claude-opus-5-5', LanguageModelRequest(messages: [Message.user('hi')])), 42);
      final count = jsonDecode(seen.last.body) as Map;
      expect(count.containsKey('max_tokens'), isFalse);
      expect(count.containsKey('stream'), isFalse);
    });

    test('a wrong key reads as a key problem', () async {
      final p = AnthropicProvider(
        apiKey: 'bad',
        httpClient: MockClient((r) async => http.Response(
            jsonEncode({
              'type': 'error',
              'error': {'type': 'authentication_error', 'message': 'invalid x-api-key'}
            }),
            401)),
      );
      expect(await p.verify(), 'invalid x-api-key Check your Anthropic API key.');
      expect(AnthropicProvider().verify(), completion('Add a Anthropic API key to use this model.'));
    });

    test('is registered on OmniAI and takes a key like the others', () async {
      final sent = <http.Request>[];
      final ai = OmniAI(
        loadSavedKeys: false,
        keyStore: MemoryKeyStore(),
        httpClient: MockClient((r) async {
          sent.add(r);
          return _sse(_textReply('Hi there'));
        }),
      );
      expect(ai.provider('anthropic'), same(ai.anthropic));
      expect(ai.anthropic.isConfigured, isFalse);
      await ai.setApiKey('anthropic', 'sk-ant-1', persist: false);
      expect(ai.apiKey('anthropic'), 'sk-ant-1');
      expect(await ai.ask('Hello', model: 'anthropic:claude-haiku-5-5'), 'Hi there');
      expect(sent.single.headers['x-api-key'], 'sk-ant-1');
      expect(ai.services.map((s) => s.id), containsAll(['anthropic', 'openai']));
    });

    test('loads a saved key at start', () async {
      final store = MemoryKeyStore();
      await store.write('key.anthropic', 'sk-ant-saved');
      await store.write('key.opencode', 'oc-saved');
      final ai = OmniAI(keyStore: store);
      await ai.ready;
      expect(ai.anthropic.apiKey, 'sk-ant-saved');
      expect(ai.openCode.apiKey, 'oc-saved');
    });
  });
}
