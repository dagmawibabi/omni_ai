import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:record/record.dart';

import '../core/media.dart';
import '../core/realtime.dart';
import 'audio.dart';

/// One line of a live conversation.
class RealtimeLine {
  RealtimeLine({required this.user, this.text = ''});
  final bool user;
  String text;
}

/// A live voice conversation: the microphone goes to a [RealtimeSession],
/// and its speech plays back. Listen to it to rebuild your UI.
///
/// ```dart
/// final voice = RealtimeVoice(() => ai.realtime(model: 'openai:gpt-realtime',
///     config: const RealtimeConfig(instructions: 'You are a friendly tutor.')));
/// await voice.start();
/// // voice.lines: what was said; voice.state: listening / speaking
/// await voice.stop();
/// ```
///
/// Speech plays in short pieces as it arrives; for gapless audio feed
/// [RealtimeAudio] events to a streaming PCM player of your own.
class RealtimeVoice extends ChangeNotifier {
  RealtimeVoice(this.open, {this.chunk = const Duration(milliseconds: 900)});

  /// Opens the session (called by [start]).
  final Future<RealtimeSession> Function() open;

  /// How much speech to gather before playing a piece.
  final Duration chunk;

  RealtimeSession? session;
  final lines = <RealtimeLine>[];

  /// `idle`, `connecting`, `listening`, `speaking`.
  String state = 'idle';
  String? error;

  /// Microphone loudness, 0–1.
  double level = 0;

  final _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _mic;
  StreamSubscription<Amplitude>? _amp;
  StreamSubscription<RealtimeEvent>? _events;
  final _pending = BytesBuilder(copy: false);
  final _queue = <Uint8List>[];
  var _playing = false;
  var _rate = 24000;

  bool get active => state != 'idle';

  Future<void> start() async {
    if (active) return;
    error = null;
    state = 'connecting';
    notifyListeners();
    try {
      if (!await _recorder.hasPermission()) throw StateError('Microphone access is off.');
      final s = session = await open();
      _rate = s.outputSampleRate;
      _events = s.events.listen(_on, onDone: () {
        if (active) unawaited(stop());
      });
      final stream = await _recorder.startStream(RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: s.inputSampleRate,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
      ));
      _mic = stream.listen(s.sendAudio);
      _amp = _recorder.onAmplitudeChanged(const Duration(milliseconds: 120)).listen((a) {
        level = ((a.current + 50) / 50).clamp(0, 1).toDouble();
        notifyListeners();
      });
      state = 'listening';
    } catch (e) {
      error = '$e';
      await stop();
    }
    notifyListeners();
  }

  void _on(RealtimeEvent e) {
    switch (e) {
      case RealtimeTranscript(:final text, :final user, :final done):
        final last = lines.lastOrNull;
        if (done) {
          if (last != null && last.user == user && !_closedLine) {
            last.text = text.isEmpty ? last.text : text;
          } else if (text.isNotEmpty) {
            lines.add(RealtimeLine(user: user, text: text));
          }
          _closedLine = true;
        } else if (last != null && last.user == user && !_closedLine) {
          last.text += text;
        } else {
          lines.add(RealtimeLine(user: user, text: text));
          _closedLine = false;
        }
      case RealtimeAudio(:final pcm16, :final sampleRate):
        _rate = sampleRate;
        _pending.add(pcm16);
        if (_pending.length >= sampleRate * 2 * chunk.inMilliseconds ~/ 1000) _flush();
      case RealtimeSpeechStarted():
        _queue.clear();
        _pending.clear();
        unawaited(AiAudio.instance.stop());
        state = 'listening';
      case RealtimeTurnDone():
        _flush();
      case RealtimeError(:final message):
        error = message;
      default:
        break;
    }
    notifyListeners();
  }

  var _closedLine = true;

  void _flush() {
    if (_pending.isEmpty) return;
    _queue.add(pcmToWav(_pending.takeBytes(), sampleRate: _rate));
    if (!_playing) unawaited(_pump());
  }

  Future<void> _pump() async {
    _playing = true;
    while (_queue.isNotEmpty && active) {
      state = 'speaking';
      notifyListeners();
      final wav = _queue.removeAt(0);
      await AiAudio.instance.play(GeneratedFile(wav, mediaType: 'audio/wav'), wait: true);
    }
    _playing = false;
    if (active) state = 'listening';
    notifyListeners();
  }

  /// Types a message instead of speaking.
  void say(String text) {
    lines.add(RealtimeLine(user: true, text: text));
    _closedLine = true;
    session?.sendText(text);
    notifyListeners();
  }

  Future<void> stop() async {
    state = 'idle';
    await _mic?.cancel();
    await _amp?.cancel();
    await _events?.cancel();
    _mic = _amp = _events = null;
    if (await _recorder.isRecording()) await _recorder.stop();
    _queue.clear();
    _pending.clear();
    await AiAudio.instance.stop();
    await session?.close();
    session = null;
    level = 0;
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(stop());
    _recorder.dispose();
    super.dispose();
  }
}
