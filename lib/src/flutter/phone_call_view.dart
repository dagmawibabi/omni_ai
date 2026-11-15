import 'dart:async';
import 'dart:convert';

// Kept for Flutter < 3.47 (package:material_ui needs 3.47+).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../core/cancel.dart';
import '../toolkits/vapi.dart';
import 'audio.dart';

/// A finished or ongoing Vapi call: who, status, outcome, length, cost,
/// summary, collected answers, transcript and the recording.
///
/// ```dart
/// PhoneCallCard(call: await ai.vapi.client.getCall(id))
/// ```
class PhoneCallCard extends StatelessWidget {
  const PhoneCallCard({super.key, required this.call, this.onEnd, this.showTranscript = true});

  final VapiCall call;

  /// Shown as a Hang up button while the call is live.
  final VoidCallback? onEnd;
  final bool showTranscript;

  static String _length(Duration d) {
    final m = d.inMinutes, s = d.inSeconds % 60;
    return m == 0 ? '${s}s' : '${m}m ${s.toString().padLeft(2, '0')}s';
  }

  static String _status(VapiCall c) => switch (c.status) {
        'scheduled' => 'Scheduled',
        'queued' => 'Dialing…',
        'ringing' => 'Ringing…',
        'in-progress' => 'On the call',
        'forwarding' => 'Transferring…',
        'ended' => c.outcome ?? 'Ended',
        _ => c.status,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final live = call.isLive || call.status == 'queued';
    final color = live ? scheme.primary : (call.endedReason?.contains('error') ?? false ? scheme.error : scheme.onSurfaceVariant);
    final data = call.structuredData;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 18,
                  backgroundColor: color.withValues(alpha: 0.12),
                  child: Icon(live ? Icons.phone_in_talk_rounded : Icons.call_end_rounded, color: color, size: 20),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(call.customerName ?? call.customerNumber ?? 'Phone call',
                          style: theme.textTheme.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                      Text(
                        [
                          _status(call),
                          if (call.duration != null) _length(call.duration!),
                          if (call.cost != null && call.cost! > 0) '\$${call.cost!.toStringAsFixed(2)}',
                        ].join(' · '),
                        style: theme.textTheme.bodySmall?.copyWith(color: color),
                      ),
                    ],
                  ),
                ),
                if (live && onEnd != null)
                  FilledButton.tonalIcon(
                    onPressed: onEnd,
                    icon: const Icon(Icons.call_end_rounded, size: 18),
                    label: const Text('Hang up'),
                    style: FilledButton.styleFrom(foregroundColor: scheme.error),
                  ),
                if (call.recordingUrl != null) _PlayButton(url: call.recordingUrl!),
              ],
            ),
            if (live) const Padding(padding: EdgeInsets.only(top: 10), child: LinearProgressIndicator(minHeight: 2)),
            if (call.summary != null) ...[
              const SizedBox(height: 10),
              Text(call.summary!, style: theme.textTheme.bodyMedium),
            ],
            if (data is Map && data.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final e in data.entries)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text('${e.key.toString().replaceAll('_', ' ')}: ${e.value is String ? e.value : jsonEncode(e.value)}'),
                    ),
                ],
              ),
            ],
            if (showTranscript && call.lines.isNotEmpty)
              Theme(
                data: theme.copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 4),
                  initiallyExpanded: live,
                  title: Text('Transcript (${call.lines.length})', style: theme.textTheme.labelLarge),
                  children: [
                    for (final l in call.lines)
                      Align(
                        alignment: l.role == 'assistant' ? Alignment.centerLeft : Alignment.centerRight,
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          constraints: const BoxConstraints(maxWidth: 320),
                          decoration: BoxDecoration(
                            color: l.role == 'assistant' ? scheme.surfaceContainerHighest : scheme.primaryContainer,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(l.text, style: theme.textTheme.bodySmall),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.url});
  final String url;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: AiAudio.instance,
        builder: (context, _) {
          final playing = AiAudio.instance.playing == url;
          return IconButton(
            tooltip: playing ? 'Stop' : 'Play recording',
            icon: Icon(playing ? Icons.stop_circle_outlined : Icons.play_circle_outline_rounded),
            onPressed: () => AiAudio.instance.playUrl(url),
          );
        },
      );
}

/// Follows a call live (every few seconds) and shows it as a
/// [PhoneCallCard], with a Hang up button while it's on.
///
/// ```dart
/// PhoneCallView(client: ai.vapi.client, callId: id)
/// ```
class PhoneCallView extends StatefulWidget {
  const PhoneCallView({super.key, required this.client, required this.callId, this.initial, this.onChanged, this.allowHangUp = true});

  final VapiClient client;
  final String callId;

  /// What to show before the first update.
  final VapiCall? initial;

  /// Each new state of the call (to save it, or tell the agent).
  final ValueChanged<VapiCall>? onChanged;
  final bool allowHangUp;

  @override
  State<PhoneCallView> createState() => _PhoneCallViewState();
}

class _PhoneCallViewState extends State<PhoneCallView> {
  VapiCall? _call;
  Object? _error;
  StreamSubscription<VapiCall>? _sub;
  CancelToken _token = CancelToken();

  @override
  void initState() {
    super.initState();
    _call = widget.initial;
    _watch();
  }

  @override
  void didUpdateWidget(PhoneCallView old) {
    super.didUpdateWidget(old);
    if (old.callId != widget.callId || old.client != widget.client) {
      _call = widget.initial;
      _watch();
    }
  }

  void _watch() {
    _sub?.cancel();
    _token.cancel();
    _token = CancelToken();
    _sub = widget.client.watchCall(widget.callId, cancelToken: _token).listen(
      (c) {
        if (!mounted) return;
        setState(() {
          _call = c;
          _error = null;
        });
        widget.onChanged?.call(c);
      },
      onError: (Object e) {
        if (mounted) setState(() => _error = e);
      },
    );
  }

  Future<void> _hangUp() async {
    final c = _call;
    if (c == null) return;
    try {
      await widget.client.endCall(c);
    } catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _token.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _call;
    if (c == null) {
      return Card(
        child: ListTile(
          leading: _error == null
              ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.error_outline),
          title: Text(_error == null ? 'Connecting…' : '$_error'),
          trailing: _error == null ? null : IconButton(icon: const Icon(Icons.refresh), onPressed: _watch),
        ),
      );
    }
    return PhoneCallCard(call: c, onEnd: widget.allowHangUp ? _hangUp : null);
  }
}
