import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../core/messages.dart';
import '../core/realtime.dart';
import '../core/usage.dart';
import 'google.dart';
import 'openai_compatible.dart';
import 'provider.dart' show deepMerge;

/// OpenAI's Realtime API (`gpt-realtime`), and Azure's, over a WebSocket.
class OpenAIRealtimeModel implements RealtimeModel {
  OpenAIRealtimeModel(this.p, this.modelId);
  final OpenAICompatibleProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  /// `wss://…/realtime?model=…` from the provider's base URL.
  Uri get url => Uri.parse('${p.baseUrl.replaceFirst(RegExp('^http'), 'ws')}/realtime').replace(queryParameters: {'model': modelId});

  @override
  Future<RealtimeSession> connect(RealtimeConfig config, {RealtimeTransport? transport}) async {
    final headers = p.authHeaders();
    final key = (headers['Authorization'] ?? '').replaceFirst('Bearer ', '');
    final t = transport ??
        WebSocketTransport.connect(
          url,
          headers: headers,
          // Browsers can't send headers; OpenAI takes the key as a protocol.
          protocols: WebSocketTransport.canSendHeaders || key.isEmpty ? null : ['realtime', 'openai-insecure-api-key.$key'],
        );
    final s = OpenAIRealtimeSession(t, config, modelId);
    s.start();
    await s.ready.timeout(const Duration(seconds: 20));
    return s;
  }
}

class OpenAIRealtimeSession extends RealtimeSession {
  OpenAIRealtimeSession(super.transport, super.config, this.modelId);
  final String modelId;
  final _pendingCalls = <Future<void>>[];
  var _sawFunctionCall = false;

  @override
  int get inputSampleRate => 24000;
  @override
  int get outputSampleRate => 24000;

  @override
  void start() {
    sendJson({
      'type': 'session.update',
      'session': deepMerge({
        'type': 'realtime',
        if (config.instructions != null) 'instructions': config.instructions,
        'output_modalities': [if (config.audioOutput) 'audio' else 'text'],
        'audio': {
          'input': {
            'format': {'type': 'audio/pcm', 'rate': 24000},
            if (config.transcribe) 'transcription': {'model': 'gpt-4o-mini-transcribe'},
            'turn_detection': config.turnDetection ? {'type': 'server_vad'} : null,
          },
          'output': {
            'format': {'type': 'audio/pcm', 'rate': 24000},
            if (config.voice != null) 'voice': config.voice,
          },
        },
        if (config.tools.isNotEmpty)
          'tools': [
            for (final t in config.tools) {'type': 'function', 'name': t.name, 'description': t.description, 'parameters': t.parameters},
          ],
        if (config.tools.isNotEmpty) 'tool_choice': 'auto',
      }, config.providerOptions),
    });
  }

  @override
  void onMessage(Map<String, dynamic> m) {
    switch ('${m['type']}') {
      case 'session.created':
        break;
      case 'session.updated':
        emit(const RealtimeReady());
      case 'input_audio_buffer.speech_started':
        emit(const RealtimeSpeechStarted());
      case 'conversation.item.input_audio_transcription.delta':
        emit(RealtimeTranscript('${m['delta'] ?? ''}', user: true));
      case 'conversation.item.input_audio_transcription.completed':
        emit(RealtimeTranscript('${m['transcript'] ?? ''}', user: true, done: true));
      case 'response.output_audio.delta' || 'response.audio.delta':
        emit(RealtimeAudio(base64Decode('${m['delta']}'), outputSampleRate));
      case 'response.output_audio_transcript.delta' || 'response.audio_transcript.delta' || 'response.output_text.delta' || 'response.text.delta':
        emit(RealtimeTranscript('${m['delta'] ?? ''}'));
      case 'response.output_audio_transcript.done' || 'response.audio_transcript.done':
        emit(RealtimeTranscript('${m['transcript'] ?? ''}', done: true));
      case 'response.output_text.done' || 'response.text.done':
        emit(RealtimeTranscript('${m['text'] ?? ''}', done: true));
      case 'response.function_call_arguments.done':
        _sawFunctionCall = true;
        final call = ToolCallPart(id: '${m['call_id']}', name: '${m['name']}', input: parseToolArgs('${m['arguments'] ?? ''}'));
        _pendingCalls.add(runTool(call).then((r) {
          sendJson({
            'type': 'conversation.item.create',
            'item': {'type': 'function_call_output', 'call_id': r.toolCallId, 'output': r.outputText},
          });
        }));
      case 'response.done':
        final resp = (m['response'] as Map?) ?? const {};
        emit(RealtimeTurnDone(usage: Usage.fromJson(resp['usage']), interrupted: resp['status'] == 'cancelled'));
        if (_sawFunctionCall) {
          _sawFunctionCall = false;
          final calls = List.of(_pendingCalls);
          _pendingCalls.clear();
          unawaited(Future.wait(calls).then((_) => sendJson({'type': 'response.create'})));
        }
      case 'error':
        final e = m['error'];
        emit(RealtimeError(e is Map ? '${e['message'] ?? e}' : '$e'));
    }
  }

  @override
  void sendAudio(Uint8List pcm16) => sendJson({'type': 'input_audio_buffer.append', 'audio': base64Encode(pcm16)});

  @override
  void commitAudio() {
    sendJson({'type': 'input_audio_buffer.commit'});
    sendJson({'type': 'response.create'});
  }

  @override
  void sendText(String text) {
    sendJson({
      'type': 'conversation.item.create',
      'item': {
        'type': 'message',
        'role': 'user',
        'content': [
          {'type': 'input_text', 'text': text},
        ],
      },
    });
    sendJson({'type': 'response.create'});
  }

  @override
  void interrupt() => sendJson({'type': 'response.cancel'});
}

/// Gemini Live (`gemini-…-native-audio…`, `gemini-live-…`) over a WebSocket.
class GeminiLiveModel implements RealtimeModel {
  GeminiLiveModel(this.p, this.modelId);
  final GoogleProvider p;
  @override
  final String modelId;
  @override
  String get provider => p.id;

  static const defaultUrl = 'wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent';

  @override
  Future<RealtimeSession> connect(RealtimeConfig config, {RealtimeTransport? transport}) async {
    final key = p.headers()['x-goog-api-key'] ?? '';
    final t = transport ?? WebSocketTransport.connect(Uri.parse(defaultUrl).replace(queryParameters: {'key': key}));
    final s = GeminiLiveSession(t, config, modelId);
    s.start();
    await s.ready.timeout(const Duration(seconds: 20));
    return s;
  }
}

class GeminiLiveSession extends RealtimeSession {
  GeminiLiveSession(super.transport, super.config, this.modelId);
  final String modelId;
  final _out = StringBuffer();

  @override
  int get inputSampleRate => 16000;
  @override
  int get outputSampleRate => 24000;

  @override
  void start() {
    sendJson({
      'setup': deepMerge({
        'model': modelId.startsWith('models/') ? modelId : 'models/$modelId',
        'generationConfig': {
          'responseModalities': [if (config.audioOutput) 'AUDIO' else 'TEXT'],
          if (config.temperature != null) 'temperature': config.temperature,
          if (config.voice != null)
            'speechConfig': {
              'voiceConfig': {
                'prebuiltVoiceConfig': {'voiceName': config.voice},
              },
            },
        },
        if (config.instructions != null)
          'systemInstruction': {
            'parts': [
              {'text': config.instructions},
            ],
          },
        if (config.tools.isNotEmpty)
          'tools': [
            {
              'functionDeclarations': [
                for (final t in config.tools) {'name': t.name, 'description': t.description, 'parameters': t.parameters},
              ],
            },
          ],
        if (config.transcribe) 'inputAudioTranscription': <String, dynamic>{},
        if (config.audioOutput) 'outputAudioTranscription': <String, dynamic>{},
        if (!config.turnDetection)
          'realtimeInputConfig': {
            'automaticActivityDetection': {'disabled': true},
          },
      }, config.providerOptions),
    });
  }

  var _speaking = false;

  @override
  void onMessage(Map<String, dynamic> m) {
    if (m['setupComplete'] != null) emit(const RealtimeReady());
    final sc = m['serverContent'];
    if (sc is Map) {
      final input = (sc['inputTranscription'] as Map?)?['text'];
      if (input is String && input.isNotEmpty) emit(RealtimeTranscript(input, user: true));
      final output = (sc['outputTranscription'] as Map?)?['text'];
      if (output is String && output.isNotEmpty) {
        _out.write(output);
        emit(RealtimeTranscript(output));
      }
      final parts = ((sc['modelTurn'] as Map?)?['parts'] as List?) ?? const [];
      for (final part in parts.whereType<Map>()) {
        final inline = part['inlineData'];
        if (inline is Map && '${inline['mimeType']}'.startsWith('audio/')) {
          final rate = int.tryParse(RegExp(r'rate=(\d+)').firstMatch('${inline['mimeType']}')?[1] ?? '') ?? outputSampleRate;
          emit(RealtimeAudio(base64Decode('${inline['data']}'), rate));
        } else if (part['text'] is String && part['thought'] != true) {
          _out.write(part['text']);
          emit(RealtimeTranscript(part['text'] as String));
        }
      }
      if (sc['interrupted'] == true) {
        emit(const RealtimeSpeechStarted());
        _finish(interrupted: true, usage: const Usage());
      }
      if (sc['turnComplete'] == true) _finish(usage: Usage.fromJson(m['usageMetadata']));
    }
    final tc = m['toolCall'];
    if (tc is Map) {
      final calls = [
        for (final f in (tc['functionCalls'] as List? ?? const []).whereType<Map>())
          ToolCallPart(id: '${f['id']}', name: '${f['name']}', input: Map<String, dynamic>.from((f['args'] as Map?) ?? const {})),
      ];
      unawaited(Future.wait(calls.map(runTool)).then((results) => sendJson({
            'toolResponse': {
              'functionResponses': [
                for (final r in results)
                  {
                    'id': r.toolCallId,
                    'name': r.toolName,
                    'response': {r.isError ? 'error' : 'result': r.output},
                  },
              ],
            },
          })));
    }
    if (m['error'] != null) emit(RealtimeError('${(m['error'] as Map?)?['message'] ?? m['error']}'));
  }

  void _finish({required Usage usage, bool interrupted = false}) {
    if (_out.isNotEmpty) {
      emit(RealtimeTranscript(_out.toString(), done: true));
      _out.clear();
    }
    emit(RealtimeTurnDone(usage: usage, interrupted: interrupted));
  }

  @override
  void sendAudio(Uint8List pcm16) {
    if (!config.turnDetection && !_speaking) {
      _speaking = true;
      sendJson({
        'realtimeInput': {'activityStart': <String, dynamic>{}},
      });
    }
    sendJson({
      'realtimeInput': {
        'audio': {'data': base64Encode(pcm16), 'mimeType': 'audio/pcm;rate=$inputSampleRate'},
      },
    });
  }

  @override
  void commitAudio() {
    if (!config.turnDetection) {
      _speaking = false;
      sendJson({
        'realtimeInput': {'activityEnd': <String, dynamic>{}},
      });
    } else {
      sendJson({
        'realtimeInput': {'audioStreamEnd': true},
      });
    }
  }

  @override
  void sendText(String text) => sendJson({
        'clientContent': {
          'turns': [
            {
              'role': 'user',
              'parts': [
                {'text': text},
              ],
            },
          ],
          'turnComplete': true,
        },
      });

  /// Gemini stops on its own when the user speaks; there is no cancel.
  @override
  void interrupt() {}
}
