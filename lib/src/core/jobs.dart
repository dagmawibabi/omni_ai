import 'dart:typed_data';

import 'cancel.dart';
import 'errors.dart';
import 'messages.dart';
import 'models.dart';
import 'usage.dart';

/// Files kept at a provider, to send by id (`FilePart.uploaded`) instead
/// of uploading the bytes with every request.
///
/// ```dart
/// final f = await ai.anthropic.files.upload(pdf, filename: 'report.pdf');
/// await ai.ask('Summarize', model: 'anthropic:claude-opus-5-5', files: [FilePart.uploaded(f)]);
/// ```
abstract interface class ProviderFiles {
  Future<ProviderFile> upload(Uint8List bytes, {required String filename, String? mediaType, CancelToken? cancelToken});
  Future<List<ProviderFile>> list({CancelToken? cancelToken});
  Future<void> delete(String id, {CancelToken? cancelToken});
}

/// One request in a batch.
class BatchRequest {
  const BatchRequest(this.customId, {required this.modelId, required this.request});

  /// A batch request from a prompt.
  factory BatchRequest.prompt(String customId,
          {required String modelId, required String prompt, String? system, int? maxOutputTokens, double? temperature, ReasoningEffort? reasoning}) =>
      BatchRequest(
        customId,
        modelId: modelId,
        request: LanguageModelRequest(
          messages: [if (system != null) Message.system(system), Message.user(prompt)],
          maxOutputTokens: maxOutputTokens,
          temperature: temperature,
          reasoning: reasoning,
        ),
      );

  /// Your id for it, to match its result.
  final String customId;

  /// The provider's model id (no `provider:` prefix).
  final String modelId;
  final LanguageModelRequest request;
}

enum BatchStatus {
  /// Validating, queued or running.
  running,
  canceling,

  /// Finished; read the results.
  done,
  failed,
  expired,
  canceled;

  bool get isFinal => this != running && this != canceling;
}

/// A batch of requests run within a day at half the price.
class BatchJob {
  const BatchJob({
    required this.id,
    required this.provider,
    required this.status,
    this.total = 0,
    this.succeeded = 0,
    this.failed = 0,
    this.createdAt,
    this.raw = const {},
  });
  final String id;
  final String provider;
  final BatchStatus status;
  final int total;
  final int succeeded;
  final int failed;
  final DateTime? createdAt;
  final Map<String, dynamic> raw;

  @override
  String toString() => 'BatchJob($id, ${status.name}, $succeeded/$total done${failed > 0 ? ', $failed failed' : ''})';
}

/// The answer to one [BatchRequest].
class BatchResult {
  const BatchResult({required this.customId, this.text = '', this.usage = const Usage(), this.error, this.raw = const {}});
  final String customId;
  final String text;
  final Usage usage;

  /// Why it failed, or null.
  final String? error;
  final Map<String, dynamic> raw;
  bool get ok => error == null;

  @override
  String toString() => ok ? 'BatchResult($customId: $text)' : 'BatchResult($customId failed: $error)';
}

/// Batch processing at a provider: send many requests at once, collect the
/// answers later, pay about half.
abstract class ProviderBatches {
  Future<BatchJob> create(List<BatchRequest> requests, {CancelToken? cancelToken});
  Future<BatchJob> get(String id, {CancelToken? cancelToken});
  Future<List<BatchResult>> results(String id, {CancelToken? cancelToken});
  Future<BatchJob> cancel(String id, {CancelToken? cancelToken});

  /// Polls [id] until it finishes, then returns its results.
  Future<List<BatchResult>> wait(String id,
      {Duration every = const Duration(seconds: 30), void Function(BatchJob job)? onUpdate, CancelToken? cancelToken}) async {
    while (true) {
      final job = await get(id, cancelToken: cancelToken);
      onUpdate?.call(job);
      if (job.status == BatchStatus.done || job.status == BatchStatus.expired || job.status == BatchStatus.canceled) {
        return results(id, cancelToken: cancelToken);
      }
      if (job.status == BatchStatus.failed) throw AiException('Batch $id failed.', provider: job.provider);
      await Future.any([Future<void>.delayed(every), if (cancelToken != null) cancelToken.whenCancelled]);
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
    }
  }
}
