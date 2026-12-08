import 'dart:async';
import 'dart:collection' show UnmodifiableMapView;
import 'dart:convert';

import '../providers/openai_compatible.dart' show ThinkTagSplitter;
import 'cancel.dart';
import 'models.dart';
import 'stream_parts.dart';
import 'usage.dart';

/// Changes what goes into a language model, or what comes out, for every
/// call: logging, usage and cost tracking, caching, default settings.
///
/// ```dart
/// ai.middleware.addAll([ai.usage, LoggingMiddleware(), CacheMiddleware()]);
/// await ai.ask('Hi');
/// print(ai.usage.total);
/// ```
///
/// Or on one model: `wrapLanguageModel(model, [LoggingMiddleware()])`.
abstract class LanguageModelMiddleware {
  const LanguageModelMiddleware();

  /// Changes the request before it is sent.
  FutureOr<LanguageModelRequest> transformRequest(LanguageModel model, LanguageModelRequest request) => request;

  /// Wraps the model's stream: call [next] to run the model (or don't, to
  /// answer from somewhere else), and change the parts it yields.
  Stream<StreamPart> wrapStream(
          LanguageModel model, LanguageModelRequest request, Stream<StreamPart> Function(LanguageModelRequest) next) =>
      next(request);
}

/// [model] with [middleware] around it; the first runs outermost.
LanguageModel wrapLanguageModel(LanguageModel model, List<LanguageModelMiddleware> middleware) =>
    middleware.isEmpty ? model : WrappedLanguageModel(model, List.unmodifiable(middleware));

/// A model with middleware; [inner] is the model itself.
class WrappedLanguageModel implements LanguageModel {
  WrappedLanguageModel(this.inner, this.middleware);
  final LanguageModel inner;
  final List<LanguageModelMiddleware> middleware;

  @override
  String get provider => inner.provider;
  @override
  String get modelId => inner.modelId;

  @override
  Stream<StreamPart> stream(LanguageModelRequest request, {CancelToken? cancelToken}) {
    Stream<StreamPart> run(int i, LanguageModelRequest r) {
      if (i == middleware.length) return inner.stream(r, cancelToken: cancelToken);
      final m = middleware[i];
      return Stream.fromFuture(Future.value(m.transformRequest(inner, r)))
          .asyncExpand((changed) => m.wrapStream(inner, changed, (next) => run(i + 1, next)));
    }

    return run(0, request);
  }
}

/// Fills settings a call left out.
class DefaultSettingsMiddleware extends LanguageModelMiddleware {
  const DefaultSettingsMiddleware(
      {this.temperature, this.maxOutputTokens, this.reasoning, this.providerOptions = const {}, this.headers = const {}});
  final double? temperature;
  final int? maxOutputTokens;
  final ReasoningEffort? reasoning;
  final Map<String, dynamic> providerOptions;
  final Map<String, String> headers;

  @override
  LanguageModelRequest transformRequest(LanguageModel model, LanguageModelRequest request) => request.copyWith(
        temperature: request.temperature ?? temperature,
        maxOutputTokens: request.maxOutputTokens ?? maxOutputTokens,
        reasoning: request.reasoning ?? reasoning,
        providerOptions: {...providerOptions, ...request.providerOptions},
        headers: {...headers, ...request.headers},
      );
}

/// One model call, as [UsageTracker] and [LoggingMiddleware] see it.
class ModelCallRecord {
  const ModelCallRecord({
    required this.provider,
    required this.modelId,
    required this.usage,
    required this.finishReason,
    required this.duration,
    this.timeToFirstToken,
    this.error,
  });
  final String provider;
  final String modelId;
  final Usage usage;
  final FinishReason finishReason;
  final Duration duration;
  final Duration? timeToFirstToken;
  final Object? error;

  /// `provider:model`.
  String get model => '$provider:$modelId';

  @override
  String toString() => '$model: ${usage.inputTokens} in, ${usage.outputTokens} out, ${finishReason.name}, '
      '${duration.inMilliseconds} ms${timeToFirstToken == null ? '' : ' (first token ${timeToFirstToken!.inMilliseconds} ms)'}'
      '${error == null ? '' : ', failed: $error'}';
}

/// Times one model call and reports it when the stream ends.
Stream<StreamPart> _observe(LanguageModel model, Stream<StreamPart> parts, void Function(ModelCallRecord) report) async* {
  final watch = Stopwatch()..start();
  Duration? first;
  var usage = const Usage();
  var finish = FinishReason.unknown;
  Object? error;
  try {
    await for (final p in parts) {
      if (first == null && (p is TextDelta || p is ReasoningDelta || p is ToolCallStart)) first = watch.elapsed;
      if (p is StepFinish) {
        usage += p.usage;
        finish = p.finishReason;
      }
      yield p;
    }
  } catch (e) {
    error = e;
    finish = FinishReason.error;
    rethrow;
  } finally {
    report(ModelCallRecord(
      provider: model.provider,
      modelId: model.modelId,
      usage: usage,
      finishReason: finish,
      duration: watch.elapsed,
      timeToFirstToken: first,
      error: error,
    ));
  }
}

/// Adds up tokens (and cost, where the provider reports it or a price is
/// known) across every call, in total and per model.
///
/// ```dart
/// ai.middleware.add(ai.usage);
/// …
/// print(ai.usage.total);                         // Usage(in: 5120, out: 830)
/// print(ai.usage.byModel['openai:gpt-6-luna']);
/// ```
class UsageTracker extends LanguageModelMiddleware {
  UsageTracker({this.onCall, this.price});

  /// Called after every model call.
  void Function(ModelCallRecord call)? onCall;

  /// USD for a call whose provider reports no cost, e.g.
  /// `(model, usage) => ai.estimateCost(model, usage)`.
  double? Function(String model, Usage usage)? price;

  final _byModel = <String, Usage>{};
  var _total = const Usage();
  var _calls = 0;
  var _failures = 0;

  Usage get total => _total;

  /// Totals per `provider:model`.
  Map<String, Usage> get byModel => UnmodifiableMapView(_byModel);
  int get calls => _calls;
  int get failures => _failures;

  /// USD spent, from reported and estimated costs; null when nothing is
  /// priced.
  double? get cost => _total.cost;

  void reset() {
    _byModel.clear();
    _total = const Usage();
    _calls = 0;
    _failures = 0;
  }

  @override
  Stream<StreamPart> wrapStream(
          LanguageModel model, LanguageModelRequest request, Stream<StreamPart> Function(LanguageModelRequest) next) =>
      _observe(model, next(request), (c) {
        var u = c.usage;
        if (u.cost == null && price != null) {
          final usd = price!(c.model, u);
          if (usd != null) {
            u = Usage(
                inputTokens: u.inputTokens,
                outputTokens: u.outputTokens,
                reasoningTokens: u.reasoningTokens,
                cachedInputTokens: u.cachedInputTokens,
                cost: usd);
          }
        }
        _calls++;
        if (c.error != null) _failures++;
        _total += u;
        _byModel[c.model] = (_byModel[c.model] ?? const Usage()) + u;
        onCall?.call(ModelCallRecord(
          provider: c.provider,
          modelId: c.modelId,
          usage: u,
          finishReason: c.finishReason,
          duration: c.duration,
          timeToFirstToken: c.timeToFirstToken,
          error: c.error,
        ));
      });
}

/// Logs each call: model, tokens, time to first token, errors. Never logs
/// prompts or keys unless [logPrompts] is on.
class LoggingMiddleware extends LanguageModelMiddleware {
  LoggingMiddleware({void Function(String line)? log, this.logPrompts = false}) : log = log ?? print;
  final void Function(String line) log;
  final bool logPrompts;

  @override
  Stream<StreamPart> wrapStream(LanguageModel model, LanguageModelRequest request, Stream<StreamPart> Function(LanguageModelRequest) next) {
    if (logPrompts && request.messages.isNotEmpty) {
      final last = request.messages.last.text;
      log('[omni_ai] ${model.provider}:${model.modelId} ← ${last.length > 200 ? '${last.substring(0, 200)}…' : last}');
    }
    return _observe(model, next(request), (c) => log('[omni_ai] $c'));
  }
}

/// Answers a repeated request from memory instead of calling the model.
/// Useful in development, tests and for fixed prompts. Only finished,
/// error-free answers are kept.
class CacheMiddleware extends LanguageModelMiddleware {
  CacheMiddleware({this.maxEntries = 100, this.ttl = const Duration(hours: 1)});
  final int maxEntries;
  final Duration ttl;
  final _entries = <String, ({DateTime at, List<StreamPart> parts})>{};

  int get length => _entries.length;
  void clear() => _entries.clear();

  /// The cache key of a request: model, messages, tools and settings.
  static String keyOf(LanguageModel model, LanguageModelRequest r) => jsonEncode({
        'm': '${model.provider}:${model.modelId}',
        'msg': [for (final m in r.messages) m.toJson()],
        't': [for (final t in r.tools) t.toOpenAI()],
        'tc': r.toolChoice?.toString(),
        's': [r.temperature, r.topP, r.topK, r.maxOutputTokens, r.stopSequences, r.seed, r.reasoning?.name, r.outputImages],
        'f': r.responseFormat == null ? null : [r.responseFormat!.name, r.responseFormat!.schema],
        'o': r.providerOptions,
      });

  @override
  Stream<StreamPart> wrapStream(
      LanguageModel model, LanguageModelRequest request, Stream<StreamPart> Function(LanguageModelRequest) next) async* {
    final key = keyOf(model, request);
    final hit = _entries.remove(key);
    if (hit != null && DateTime.now().difference(hit.at) < ttl) {
      _entries[key] = hit;
      yield* Stream.fromIterable(hit.parts);
      return;
    }
    final parts = <StreamPart>[];
    var finish = FinishReason.unknown;
    await for (final p in next(request)) {
      parts.add(p);
      if (p is StepFinish) finish = p.finishReason;
      yield p;
    }
    if (finish == FinishReason.error || finish == FinishReason.unknown) return;
    _entries[key] = (at: DateTime.now(), parts: parts);
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }
}

/// Splits `<think>…</think>` out of any model's text into reasoning, for
/// models served without a reasoning field.
class ThinkTagMiddleware extends LanguageModelMiddleware {
  const ThinkTagMiddleware();

  @override
  Stream<StreamPart> wrapStream(
      LanguageModel model, LanguageModelRequest request, Stream<StreamPart> Function(LanguageModelRequest) next) async* {
    final split = ThinkTagSplitter();
    await for (final p in next(request)) {
      if (p is TextDelta) {
        yield* Stream.fromIterable(split.add(p.text));
      } else {
        if (p is StepFinish) yield* Stream.fromIterable(split.flush());
        yield p;
      }
    }
  }
}
