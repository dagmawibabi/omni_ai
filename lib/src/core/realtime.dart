import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'errors.dart';
import 'messages.dart';
import 'models.dart';
import 'tools.dart';
import 'usage.dart';
import 'ws_web.dart' if (dart.library.io) 'ws_io.dart' as ws;

/// A two-way connection to a realtime model, sending and receiving text
/// frames. Swap it for a fake in tests.
abstract interface class RealtimeTransport {
  Stream<String> get messages;
  void send(String data);
  Future<void> close();
}

/// A [RealtimeTransport] over a WebSocket.
class WebSocketTransport implements RealtimeTransport {
  WebSocketTransport(this.channel);

  /// Opens [url] with [headers] (dropped on the web, where browsers can't
  /// send them) and [protocols].
  factory WebSocketTransport.connect(Uri url, {Map<String, String> headers = const {}, List<String>? protocols}) =>
      WebSocketTransport(ws.openWebSocket(url, headers: headers, protocols: protocols));

  /// Whether this platform can send headers on a WebSocket.
  static bool get canSendHeaders => ws.webSocketHeaders;

  final WebSocketChannel channel;

  @override
  Stream<String> get messages => channel.stream.map((m) => m is String ? m : utf8.decode(m as List<int>));
  @override
  void send(String data) => channel.sink.add(data);
  @override
  Future<void> close() async => channel.sink.close();
}

/// How a realtime voice session behaves.
class RealtimeConfig {
  const RealtimeConfig({
    this.instructions,
    this.voice,
    this.tools = const [],
    this.temperature,
    this.transcribe = true,
    this.turnDetection = true,
    this.audioOutput = true,
    this.providerOptions = const {},
  });

  /// The system prompt.
  final String? instructions;
  final String? voice;

  /// Tools the model may call; ones with `execute` run on their own.
  final List<Tool> tools;
  final double? temperature;

  /// Also send what the user said as text ([RealtimeTranscript] with
  /// `user: true`).
  final bool transcribe;

  /// Let the server hear when the user stops talking and answer then. Off:
  /// call [RealtimeSession.commitAudio] yourself (push to talk).
  final bool turnDetection;

  /// Answer with speech (and its transcript). Off: text only.
  final bool audioOutput;

  /// Merged into the provider's session settings.
  final Map<String, dynamic> providerOptions;
}

/// Something that happened in a realtime session.
sealed class RealtimeEvent {
  const RealtimeEvent();
}

/// The session is set up; send audio now.
class RealtimeReady extends RealtimeEvent {
  const RealtimeReady();
}

/// Speech from the model: 16-bit little-endian mono PCM.
class RealtimeAudio extends RealtimeEvent {
  const RealtimeAudio(this.pcm16, this.sampleRate);
  final Uint8List pcm16;
  final int sampleRate;
}

/// Words: the model's speech as text, or (with [user]) what the user said.
class RealtimeTranscript extends RealtimeEvent {
  const RealtimeTranscript(this.text, {this.user = false, this.done = false});

  /// A piece, or the whole line when [done].
  final String text;
  final bool user;
  final bool done;
}

/// The user started talking: stop playing the model's speech.
class RealtimeSpeechStarted extends RealtimeEvent {
  const RealtimeSpeechStarted();
}

/// The model called a tool.
class RealtimeToolCall extends RealtimeEvent {
  const RealtimeToolCall(this.call);
  final ToolCallPart call;
}

/// A tool finished and its result went back to the model.
class RealtimeToolResult extends RealtimeEvent {
  const RealtimeToolResult(this.result);
  final ToolResultPart result;
}

/// The model finished a reply.
class RealtimeTurnDone extends RealtimeEvent {
  const RealtimeTurnDone({this.usage = const Usage(), this.interrupted = false});
  final Usage usage;
  final bool interrupted;
}

class RealtimeError extends RealtimeEvent {
  const RealtimeError(this.message);
  final String message;
}

/// A live voice conversation with a model.
///
/// ```dart
/// final session = await ai.realtime(model: 'openai:gpt-realtime',
///     config: const RealtimeConfig(instructions: 'Be brief.', voice: 'marin'));
/// session.events.listen((e) { if (e is RealtimeAudio) player.add(e.pcm16); });
/// micStream.listen(session.sendAudio);     // PCM16 at session.inputSampleRate
/// ```
///
/// `RealtimeVoice` (Flutter) does the microphone and speaker for you.
abstract class RealtimeSession {
  RealtimeSession(this.transport, this.config) {
    _sub = transport.messages.listen(
      (m) {
        try {
          final j = jsonDecode(m);
          if (j is Map<String, dynamic>) onMessage(j);
        } catch (e) {
          emit(RealtimeError('Bad message from the server: $e'));
        }
      },
      onError: (Object e) => emit(RealtimeError('$e')),
      onDone: () {
        _closed = true;
        if (!_ready.isCompleted) _ready.completeError(const AiException('The realtime connection closed before it was ready.'));
        _events.close();
      },
    );
  }

  final RealtimeTransport transport;
  final RealtimeConfig config;
  late final StreamSubscription<String> _sub;
  final _events = StreamController<RealtimeEvent>.broadcast();
  final _ready = Completer<void>();
  var _closed = false;

  /// What happens: audio, transcripts, tool calls, turns.
  Stream<RealtimeEvent> get events => _events.stream;

  /// Completes when the server has accepted the session.
  Future<void> get ready => _ready.future;
  bool get isClosed => _closed;

  /// The sample rate [sendAudio] expects.
  int get inputSampleRate;

  /// The sample rate of [RealtimeAudio].
  int get outputSampleRate;

  /// Sends the opening settings.
  void start();

  /// Handles one server message.
  void onMessage(Map<String, dynamic> m);

  /// Sends microphone audio: 16-bit little-endian mono PCM at
  /// [inputSampleRate].
  void sendAudio(Uint8List pcm16);

  /// Ends the user's turn (with turn detection off).
  void commitAudio();

  /// Sends a typed message and asks for an answer.
  void sendText(String text);

  /// Stops the model's current answer.
  void interrupt();

  void sendJson(Map<String, dynamic> j) {
    if (!_closed) transport.send(jsonEncode(j));
  }

  void emit(RealtimeEvent e) {
    if (e is RealtimeReady && !_ready.isCompleted) _ready.complete();
    if (e is RealtimeError && !_ready.isCompleted) _ready.completeError(AiException(e.message));
    if (!_events.isClosed) _events.add(e);
  }

  /// Runs a tool call and returns what to send back.
  Future<ToolResultPart> runTool(ToolCallPart call) async {
    emit(RealtimeToolCall(call));
    final tool = config.tools.where((t) => t.name == call.name).firstOrNull;
    ToolResultPart result;
    if (tool?.execute == null) {
      result = ToolResultPart(toolCallId: call.id, toolName: call.name, output: 'No tool named ${call.name} can run here.', isError: true);
    } else {
      try {
        var out = await tool!.execute!(call.input);
        if (out is ToolOutput) out = out.value;
        result = ToolResultPart(toolCallId: call.id, toolName: call.name, output: out ?? 'Done.');
      } catch (e) {
        result = ToolResultPart(toolCallId: call.id, toolName: call.name, output: 'Error: $e', isError: true);
      }
    }
    emit(RealtimeToolResult(result));
    return result;
  }

  Future<void> close() async {
    _closed = true;
    await _sub.cancel();
    await transport.close();
    if (!_events.isClosed) await _events.close();
  }
}

/// A model that talks in real time (OpenAI Realtime, Gemini Live).
abstract interface class RealtimeModel implements AiModel {
  /// Opens a session. [transport] replaces the WebSocket (for tests).
  Future<RealtimeSession> connect(RealtimeConfig config, {RealtimeTransport? transport});
}
