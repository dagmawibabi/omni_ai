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

Map<String, dynamic> _body(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;

/// A WAV clip of [samples] 16-bit mono samples at 24 kHz.
Uint8List _wav(List<int> samples) {
  final pcm = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    pcm.setInt16(i * 2, samples[i], Endian.little);
  }
  return pcmToWav(pcm.buffer.asUint8List());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('GroqProvider', () {
    test('maps reasoning per model', () {
      final p = GroqProvider(apiKey: 'k');
      expect(p.reasoningBody('openai/gpt-oss-120b', ReasoningEffort.xhigh), {'reasoning_effort': 'high'});
      expect(p.reasoningBody('openai/gpt-oss-20b', ReasoningEffort.none), {'reasoning_effort': 'low'});
      expect(p.reasoningBody('openai/gpt-oss-20b', null), isEmpty);
      expect(p.reasoningBody('qwen/qwen3.8-27b', ReasoningEffort.none), {'reasoning_effort': 'none', 'reasoning_format': 'hidden'});
      expect(p.reasoningBody('qwen/qwen3.8-27b', ReasoningEffort.xhigh), {'reasoning_effort': 'high', 'reasoning_format': 'parsed'});
      expect(p.reasoningBody('qwen/qwen3.8-27b', null), {'reasoning_format': 'parsed'});
      expect(p.reasoningBody('meta-models/muse-spark-open', ReasoningEffort.xhigh)['reasoning_effort'], 'xhigh');
      expect(p.reasoningBody('meta-models/muse-spark-open', ReasoningEffort.none)['reasoning_effort'], 'low');
      expect(p.reasoningBody('llama-3.3-70b-versatile', ReasoningEffort.high), isEmpty);
    });

    test('streams reasoning, text and a tool call from Chat Completions', () async {
      final sent = <http.Request>[];
      final p = GroqProvider(
        apiKey: 'gsk_test',
        httpClient: MockClient((r) async {
          sent.add(r);
          if (sent.length == 1) {
            return _sse([
              {
                'choices': [
                  {
                    'index': 0,
                    'delta': {'reasoning': 'Use the tool.'},
                  },
                ],
              },
              {
                'choices': [
                  {
                    'index': 0,
                    'delta': {
                      'tool_calls': [
                        {
                          'index': 0,
                          'id': 'call_1',
                          'function': {'name': 'time', 'arguments': '{}'},
                        },
                      ],
                    },
                    'finish_reason': 'tool_calls',
                  },
                ],
              },
            ]);
          }
          return _sse([
            {
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'It is noon.'},
                  'finish_reason': 'stop',
                },
              ],
              'x_groq': {'id': 'req_1'},
              'usage': {'prompt_tokens': 9, 'completion_tokens': 4},
            },
          ]);
        }),
      );
      final r = await generateText(
        model: p.languageModel('openai/gpt-oss-120b'),
        prompt: 'Time?',
        tools: [Tool(name: 'time', description: 'Now', execute: (_) => '12:00')],
        maxSteps: 3,
        reasoning: ReasoningEffort.medium,
      );
      expect(r.text, 'It is noon.');
      expect(r.reasoning, 'Use the tool.');
      expect(r.toolCalls.single.name, 'time');
      expect(sent.first.url.toString(), 'https://api.groq.com/openai/v1/chat/completions');
      expect(sent.first.headers['Authorization'], 'Bearer gsk_test');
      final b = _body(sent.first);
      expect(b['model'], 'openai/gpt-oss-120b');
      expect(b['reasoning_effort'], 'medium');
      expect(b['stream'], isTrue);
      expect(b.containsKey('reasoning_format'), isFalse);
    });

    test('structured output goes without streaming, and falls back to JSON mode', () async {
      final sent = <http.Request>[];
      final p = GroqProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          if (sent.length == 1) {
            return http.Response(
                jsonEncode({
                  'error': {'message': 'json_schema not supported by this model'}
                }),
                400);
          }
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': '{"city":"Addis Ababa"}'},
                  'finish_reason': 'stop',
                },
              ],
              'usage': {'prompt_tokens': 20, 'completion_tokens': 8},
            }),
            200,
          );
        }),
      );
      final r = await generateObject(
        model: p.languageModel('llama-3.3-70b-versatile'),
        schema: Schema.object({'city': Schema.string()}),
        prompt: 'Capital of Ethiopia?',
      );
      expect(r.object, {'city': 'Addis Ababa'});
      expect(r.usage.outputTokens, 8);
      final b1 = _body(sent[0]);
      expect(b1['stream'], isFalse);
      expect(b1.containsKey('stream_options'), isFalse);
      expect((b1['response_format'] as Map)['type'], 'json_schema');
      expect(_body(sent[1])['response_format'], {'type': 'json_object'});
    });

    test('Orpheus speech: splits long text, adds the vocal direction, joins the WAVs', () async {
      final sent = <http.Request>[];
      final p = GroqProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response.bytes(_wav([sent.length, sent.length]), 200, headers: {'content-type': 'audio/wav'});
        }),
      );
      final text = List.filled(30, 'This is a sentence.').join(' ');
      final audio = await p.speechModel('canopylabs/orpheus-v1-english').speak(SpeechRequest(text: text, instructions: 'cheerful'));

      expect(sent.length, greaterThan(1));
      for (final r in sent) {
        final b = _body(r);
        expect(r.url.path, '/openai/v1/audio/speech');
        expect((b['input'] as String).length, lessThanOrEqualTo(200));
        expect(b['input'], startsWith('[cheerful] '));
        expect(b['voice'], 'autumn');
        expect(b['response_format'], 'wav');
      }
      expect(audio.mediaType, 'audio/wav');
      // One header, and each clip's two samples.
      expect(audio.bytes.length, 44 + sent.length * 4);
      final pieces = GroqSpeechModel.split(text, 200);
      expect(pieces.every((s) => s.endsWith('.')), isTrue);
      expect(pieces.join(' '), text);
    });

    test('transcribes with Whisper', () async {
      final sent = <http.BaseRequest>[];
      final p = GroqProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response(jsonEncode({'text': ' Selam ', 'language': 'amharic', 'duration': 1.5}), 200);
        }),
      );
      final t = await p.transcriptionModel('whisper-large-v3-turbo').transcribe(TranscriptionRequest(audio: _wav([0, 1])));
      expect(t.text, 'Selam');
      expect(t.duration, const Duration(milliseconds: 1500));
      expect(sent.single.url.path, '/openai/v1/audio/transcriptions');
    });

    test('lists models with limits and jobs, and voices', () async {
      final p = GroqProvider(
        apiKey: 'k',
        httpClient: MockClient((r) async => http.Response(
            jsonEncode({
              'object': 'list',
              'data': [
                {
                  'id': 'openai/gpt-oss-120b',
                  'owned_by': 'OpenAI',
                  'active': true,
                  'context_window': 131072,
                  'max_completion_tokens': 65536
                },
                {'id': 'llama-3.3-70b-versatile', 'owned_by': 'Meta', 'active': true, 'context_window': 131072},
                {'id': 'whisper-large-v3-turbo', 'owned_by': 'OpenAI', 'active': true},
                {'id': 'canopylabs/orpheus-arabic-saudi', 'owned_by': 'Canopy Labs', 'active': true},
                {'id': 'meta-llama/llama-prompt-guard-2-22m', 'active': true},
                {'id': 'old-model', 'active': false},
              ],
            }),
            200)),
      );
      final models = await p.listModels();
      expect(models.map((m) => m.modelId),
          ['openai/gpt-oss-120b', 'llama-3.3-70b-versatile', 'whisper-large-v3-turbo', 'canopylabs/orpheus-arabic-saudi']);
      expect(models[0].contextWindow, 131072);
      expect(models[0].maxOutput, 65536);
      expect(models[0].reasoning, isTrue);
      expect(models[0].lab, 'openai');
      expect(models[1].reasoning, isFalse);
      expect(models[1].lab, 'meta');
      expect(models[2].types, {ModelType.transcription});
      expect(models[3].types, {ModelType.speech});
      expect(models[3].voices, contains('noura'));
      expect((await p.listVoices()).map((v) => v.id), contains('troy'));
      expect((await p.listVoices(modelId: 'canopylabs/orpheus-arabic-saudi')).first.language, 'ar-SA');
      expect(await p.verify(), isNull);
    });

    test('is registered on OmniAI, takes and restores a key', () async {
      final ai = OmniAI(groqKey: 'gsk_1', loadSavedKeys: false, keyStore: MemoryKeyStore());
      expect(ai.provider('groq'), same(ai.groq));
      expect(ai.apiKey('groq'), 'gsk_1');
      expect(ai.languageModel('groq:openai/gpt-oss-20b'), isA<GroqChatModel>());
      expect(ai.speechModel('groq:canopylabs/orpheus-v1-english'), isA<GroqSpeechModel>());
      expect(ai.services.map((s) => s.id), contains('groq'));

      final store = MemoryKeyStore();
      await store.write('key.groq', 'gsk_saved');
      final restored = OmniAI(keyStore: store);
      await restored.ready;
      expect(restored.groq.apiKey, 'gsk_saved');
      expect(restored.groq.apiKeyUrl, 'https://console.groq.com/keys');
    });
  });
}
