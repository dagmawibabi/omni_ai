import 'dart:async';

import 'package:http/http.dart' as http;

import '../agents/toolkit.dart';
import '../core/cancel.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/tools.dart';

/// One line of a call's conversation.
class VapiTranscriptLine {
  const VapiTranscriptLine({required this.role, required this.text, this.secondsFromStart});

  /// `assistant` (the voice agent) or `user` (the person called).
  final String role;
  final String text;

  /// When it was said, in seconds from the start of the call.
  final double? secondsFromStart;

  /// Reads one of `artifact.messages`; null for tool calls and system lines.
  static VapiTranscriptLine? fromJson(Map j) {
    final role = '${j['role'] ?? ''}';
    final text = '${j['message'] ?? j['content'] ?? ''}'.trim();
    if (text.isEmpty) return null;
    final who = switch (role) {
      'bot' || 'assistant' => 'assistant',
      'user' || 'customer' => 'user',
      _ => null,
    };
    if (who == null) return null;
    return VapiTranscriptLine(role: who, text: text, secondsFromStart: (j['secondsFromStart'] as num?)?.toDouble());
  }

  Map<String, dynamic> toJson() => {'role': role, 'text': text};
}

/// A phone (or web) call made through Vapi, as `GET /call/{id}` returns it.
class VapiCall {
  const VapiCall({
    required this.id,
    this.status = 'queued',
    this.type,
    this.name,
    this.customerNumber,
    this.customerName,
    this.phoneNumberId,
    this.assistantId,
    this.endedReason,
    this.endedMessage,
    this.createdAt,
    this.startedAt,
    this.endedAt,
    this.cost,
    this.transcript,
    this.lines = const [],
    this.summary,
    this.structuredData,
    this.successEvaluation,
    this.structuredOutputs,
    this.recordingUrl,
    this.stereoRecordingUrl,
    this.controlUrl,
    this.listenUrl,
    this.raw = const {},
  });

  factory VapiCall.fromJson(Map j) {
    final customer = j['customer'] as Map? ?? const {};
    final artifact = j['artifact'] as Map? ?? const {};
    final analysis = j['analysis'] as Map? ?? const {};
    final monitor = j['monitor'] as Map? ?? const {};
    final recording = artifact['recording'] as Map? ?? const {};
    final mono = recording['mono'] as Map? ?? const {};
    final messages = (artifact['messages'] as List?) ?? (j['messages'] as List?) ?? const [];
    String? str(Object? v) => v == null || '$v'.isEmpty ? null : '$v';
    return VapiCall(
      id: '${j['id']}',
      status: '${j['status'] ?? 'queued'}',
      type: str(j['type']),
      name: str(j['name']),
      customerNumber: str(customer['number'] ?? customer['sipUri']),
      customerName: str(customer['name']),
      phoneNumberId: str(j['phoneNumberId']),
      assistantId: str(j['assistantId']),
      endedReason: str(j['endedReason']),
      endedMessage: str(j['endedMessage']),
      createdAt: DateTime.tryParse('${j['createdAt'] ?? ''}'),
      startedAt: DateTime.tryParse('${j['startedAt'] ?? ''}'),
      endedAt: DateTime.tryParse('${j['endedAt'] ?? ''}'),
      cost: (j['cost'] as num?)?.toDouble(),
      transcript: str(artifact['transcript'] ?? j['transcript']),
      lines: messages.whereType<Map>().map(VapiTranscriptLine.fromJson).whereType<VapiTranscriptLine>().toList(),
      summary: str(analysis['summary'] ?? j['summary']),
      structuredData: analysis['structuredData'],
      successEvaluation: str(analysis['successEvaluation']),
      structuredOutputs: artifact['structuredOutputs'],
      recordingUrl: str(artifact['presignedMonoUrl'] ?? mono['combinedUrl'] ?? artifact['recordingUrl'] ?? j['recordingUrl']),
      stereoRecordingUrl: str(artifact['presignedStereoUrl'] ?? recording['stereoUrl'] ?? artifact['stereoRecordingUrl']),
      controlUrl: str(monitor['controlUrl']),
      listenUrl: str(monitor['listenUrl']),
      raw: Map<String, dynamic>.from(j),
    );
  }

  final String id;

  /// `scheduled`, `queued`, `ringing`, `in-progress`, `forwarding` or `ended`.
  final String status;

  /// `outboundPhoneCall`, `inboundPhoneCall`, `webCall`…
  final String? type;
  final String? name;
  final String? customerNumber;
  final String? customerName;
  final String? phoneNumberId;
  final String? assistantId;

  /// Why it ended, e.g. `customer-ended-call`, `assistant-ended-call`,
  /// `voicemail`, `customer-did-not-answer`, `customer-busy`.
  final String? endedReason;
  final String? endedMessage;
  final DateTime? createdAt;
  final DateTime? startedAt;
  final DateTime? endedAt;

  /// What the call cost, in US dollars.
  final double? cost;
  final String? transcript;

  /// The conversation, line by line.
  final List<VapiTranscriptLine> lines;

  /// A short summary written after the call.
  final String? summary;

  /// What [VapiVoiceAgent.collect] asked for, filled in after the call.
  final Object? structuredData;

  /// Whether the call reached its goal, as judged after the call.
  final String? successEvaluation;

  /// Results of saved structured outputs linked to the assistant.
  final Object? structuredOutputs;

  /// A link to the recording; presigned links expire after a while (get a
  /// fresh one with [VapiClient.recordingLink]).
  final String? recordingUrl;
  final String? stereoRecordingUrl;

  /// Where live commands go while the call is in progress.
  final String? controlUrl;
  final String? listenUrl;

  /// The whole call object, for fields this class doesn't read.
  final Map<String, dynamic> raw;

  bool get isEnded => status == 'ended' || status == 'not-found';
  bool get isScheduled => status == 'scheduled';
  bool get isLive => status == 'ringing' || status == 'in-progress' || status == 'forwarding';

  /// Whether the analysis (summary, structured data) has arrived. It runs
  /// for a few seconds after the call ends.
  bool get hasAnalysis => summary != null || structuredData != null || successEvaluation != null;

  /// How long the call lasted (or has lasted so far).
  Duration? get duration {
    final start = startedAt;
    if (start == null) return null;
    return (endedAt ?? DateTime.now().toUtc()).difference(start);
  }

  /// A readable [endedReason]: "They hung up", "No answer"…
  String? get outcome => endedReason == null ? null : describeEndedReason(endedReason!);

  /// Words for a Vapi `endedReason`.
  static String describeEndedReason(String reason) {
    final r = reason.toLowerCase();
    if (r == 'customer-ended-call') return 'They hung up';
    if (r == 'assistant-ended-call' || r.contains('assistant-said-end-call-phrase')) return 'The agent ended the call';
    if (r.contains('did-not-answer') || r.contains('no-answer')) return 'No answer';
    if (r.contains('busy')) return 'Line busy';
    if (r == 'voicemail' || r.contains('voicemail')) return 'Went to voicemail';
    if (r.contains('exceeded-max-duration')) return 'Reached the time limit';
    if (r.contains('silence-timed-out')) return 'Ended after silence';
    if (r.contains('forwarded')) return 'Transferred';
    if (r.contains('manually-canceled') || r.contains('vonage-rejected') || r.contains('call.ringing.hook')) return 'Canceled';
    if (r.contains('error') || r.contains('failed') || r.contains('fault')) return 'Failed ($reason)';
    return reason.replaceAll(RegExp(r'[-.]'), ' ');
  }

  /// A compact JSON for a model: status, outcome, summary, collected data,
  /// and (when [includeTranscript]) the conversation.
  Map<String, dynamic> toJson({bool includeTranscript = true, int maxTranscript = 8000}) {
    final t = transcript ?? lines.map((l) => '${l.role == 'assistant' ? 'Agent' : 'Them'}: ${l.text}').join('\n');
    return {
      'id': id,
      'status': status,
      if (customerNumber != null) 'to': customerNumber,
      if (customerName != null) 'name': customerName,
      if (outcome != null) 'outcome': outcome,
      if (endedReason != null) 'ended_reason': endedReason,
      if (duration != null) 'duration_seconds': duration!.inSeconds,
      if (cost != null) 'cost_usd': double.parse(cost!.toStringAsFixed(4)),
      if (summary != null) 'summary': summary,
      if (structuredData != null) 'collected': structuredData,
      if (successEvaluation != null) 'success': successEvaluation,
      if (structuredOutputs != null) 'structured_outputs': structuredOutputs,
      if (recordingUrl != null) 'recording_url': recordingUrl,
      if (includeTranscript && t.isNotEmpty) 'transcript': t.length > maxTranscript ? '${t.substring(0, maxTranscript)}…' : t,
      if (isEnded && !hasAnalysis) 'note': 'The summary arrives a few seconds after the call ends; check again shortly.',
    };
  }
}

/// A phone number in the Vapi account, to call from.
class VapiPhoneNumber {
  const VapiPhoneNumber({required this.id, this.number, this.name, this.provider, this.status, this.sipUri});

  factory VapiPhoneNumber.fromJson(Map j) => VapiPhoneNumber(
        id: '${j['id']}',
        number: j['number'] as String?,
        name: j['name'] as String?,
        provider: j['provider'] as String?,
        status: j['status'] as String?,
        sipUri: j['sipUri'] as String?,
      );

  final String id;

  /// E.164, e.g. `+14155550100` (SIP numbers have [sipUri] instead).
  final String? number;
  final String? name;

  /// `vapi`, `twilio`, `vonage`, `telnyx` or `byo-phone-number`. Free
  /// `vapi` numbers can't call out internationally.
  final String? provider;
  final String? status;
  final String? sipUri;

  Map<String, dynamic> toJson() => {
        'id': id,
        if (number != null) 'number': number,
        if (sipUri != null) 'sip_uri': sipUri,
        if (name != null) 'name': name,
        if (provider != null) 'provider': provider,
        if (status != null) 'status': status,
      };
}

/// A saved Vapi assistant.
class VapiAssistant {
  const VapiAssistant({required this.id, this.name, this.firstMessage, this.createdAt});

  factory VapiAssistant.fromJson(Map j) => VapiAssistant(
        id: '${j['id']}',
        name: j['name'] as String?,
        firstMessage: j['firstMessage'] as String?,
        createdAt: DateTime.tryParse('${j['createdAt'] ?? ''}'),
      );

  final String id;
  final String? name;
  final String? firstMessage;
  final DateTime? createdAt;

  Map<String, dynamic> toJson() => {'id': id, if (name != null) 'name': name, if (firstMessage != null) 'first_message': firstMessage};
}

/// The voice agent that talks on a call, built for one job (Vapi calls this
/// a transient assistant): nothing is saved in the Vapi dashboard.
///
/// ```dart
/// VapiVoiceAgent(
///   goal: 'Book a table for 4 at 7pm Friday under the name Sam.',
///   collect: {'booked': 'true if a table was booked', 'time': 'the time agreed'},
/// )
/// ```
class VapiVoiceAgent {
  const VapiVoiceAgent({
    required this.goal,
    this.firstMessage,
    this.context,
    this.onBehalfOf,
    this.voiceId = 'Elliot',
    this.voiceVersion = '2',
    this.language,
    this.modelProvider = 'openai',
    this.model = 'gpt-4.1-mini',
    this.maxDurationSeconds = 600,
    this.voicemailMessage,
    this.endCallMessage,
    this.collect = const {},
    this.summaryPrompt,
    this.transferNumber,
    this.recordingEnabled = true,
    this.backgroundSound = 'off',
    this.name,
  });

  /// What the call is for, in plain words. Becomes the agent's instructions.
  final String goal;

  /// What the agent says when they pick up. Null lets the model open.
  final String? firstMessage;

  /// Facts the agent may use (names, dates, an order number…).
  final String? context;

  /// Who the agent calls for ("Sam Lee"); it says so when asked.
  final String? onBehalfOf;

  /// A Vapi voice: Elliot (default), Clara, Emma, Godfrey, Kai, Layla,
  /// Naina, Neil, Nico, Sagar, Savannah, Sid… or another provider's id
  /// with a custom [VapiClient] request.
  final String voiceId;

  /// `2` (more natural, 40+ languages, auto-detect), `1` or `latest`.
  final String voiceVersion;

  /// A language code such as `es` or `fr`, or null to detect it.
  final String? language;

  /// The LLM behind the agent, e.g. `openai` / `gpt-4.1-mini` or
  /// `anthropic` / `claude-haiku-4-5-20251001`.
  final String modelProvider;
  final String model;

  /// Hangs up after this long. Vapi's default is 600 (10 minutes).
  final int maxDurationSeconds;

  /// Left on an answering machine; null hangs up on voicemail.
  final String? voicemailMessage;
  final String? endCallMessage;

  /// Fields to fill in after the call, name → what it means. They come
  /// back as [VapiCall.structuredData].
  final Map<String, String> collect;

  /// How to write [VapiCall.summary].
  final String? summaryPrompt;

  /// A number the agent may transfer the call to (yours, say).
  final String? transferNumber;
  final bool recordingEnabled;

  /// `off`, `office` and others Vapi supports.
  final String backgroundSound;
  final String? name;

  /// The agent's instructions.
  String get systemPrompt {
    final b = StringBuffer()
      ..writeln('You are a voice assistant making a phone call${onBehalfOf != null ? ' on behalf of $onBehalfOf' : ''}.')
      ..writeln()
      ..writeln('Goal of this call: $goal');
    if (context != null && context!.trim().isNotEmpty) {
      b
        ..writeln()
        ..writeln('What you know: ${context!.trim()}');
    }
    b
      ..writeln()
      ..writeln('How to behave:')
      ..writeln('- Speak naturally and briefly, one or two sentences at a time, as people do on the phone.')
      ..writeln(
          '- If asked, say you are an AI assistant calling${onBehalfOf != null ? ' for $onBehalfOf' : ''}. Never pretend to be human.')
      ..writeln('- Stay on the goal. Do not agree to payments, contracts or anything beyond the goal; say you will pass it on.')
      ..writeln('- Do not share personal details beyond what the goal needs.')
      ..writeln('- If you reach a phone menu, use the keypad (dtmf) tool to get to a person or the right department.')
      ..writeln('- When the goal is done, or clearly can\'t be done, thank them, say goodbye, and end the call.');
    if (transferNumber != null) b.writeln('- If they insist on speaking to a person, transfer the call.');
    return b.toString().trim();
  }

  /// The JSON Schema for [collect].
  Map<String, dynamic>? get collectSchema => collect.isEmpty
      ? null
      : {
          'type': 'object',
          'properties': {
            for (final e in collect.entries) e.key: {'description': e.value, ..._guessType(e.key, e.value)},
          },
        };

  static Map<String, dynamic> _guessType(String name, String description) {
    final s = '$name $description'.toLowerCase();
    if (RegExp(r'^(is_|has_|was_|did_|can_)|\b(true if|yes or no|whether)\b').hasMatch(s)) return {'type': 'boolean'};
    if (RegExp(r'\b(number of|how many|count|price|amount|cost|total)\b').hasMatch(s)) return {'type': 'number'};
    return {'type': 'string'};
  }

  /// The `assistant` object for `POST /call`.
  Map<String, dynamic> toJson() => {
        if (name != null) 'name': name,
        if (firstMessage != null) 'firstMessage': firstMessage,
        'firstMessageMode': firstMessage != null ? 'assistant-speaks-first' : 'assistant-speaks-first-with-model-generated-message',
        'model': {
          'provider': modelProvider,
          'model': model,
          'messages': [
            {'role': 'system', 'content': systemPrompt},
          ],
          'tools': [
            {'type': 'endCall'},
            {'type': 'dtmf'},
            if (transferNumber != null)
              {
                'type': 'transferCall',
                'destinations': [
                  {'type': 'number', 'number': transferNumber},
                ],
              },
          ],
        },
        'voice': {
          'provider': 'vapi',
          'voiceId': voiceId,
          'version': voiceVersion,
          if (language != null) 'language': language,
        },
        'maxDurationSeconds': maxDurationSeconds,
        'backgroundSound': backgroundSound,
        if (voicemailMessage != null) 'voicemailMessage': voicemailMessage,
        if (endCallMessage != null) 'endCallMessage': endCallMessage,
        'artifactPlan': {'recordingEnabled': recordingEnabled},
        'analysisPlan': {
          'summaryPlan': {
            'enabled': true,
            if (summaryPrompt != null)
              'messages': [
                {'role': 'system', 'content': summaryPrompt},
                {'role': 'user', 'content': 'Here is the transcript:\n\n{{transcript}}\n\n'},
              ],
          },
          if (collectSchema != null) 'structuredDataPlan': {'enabled': true, 'schema': collectSchema},
          'successEvaluationPlan': {'enabled': true, 'rubric': 'PassFail'},
        },
      };
}

/// What [VapiClient.createCalls] returns: calls that started and numbers
/// that failed.
class VapiBatch {
  const VapiBatch({this.calls = const [], this.errors = const []});
  final List<VapiCall> calls;
  final List<({String? number, String error})> errors;
}

/// Vapi's REST API: voice agents that make and take phone calls. Get a
/// private key at https://dashboard.vapi.ai (Organization → API Keys).
///
/// ```dart
/// final vapi = VapiClient(apiKey: '…');
/// final call = await vapi.createCall(
///   to: '+14155550100',
///   agent: const VapiVoiceAgent(goal: 'Ask if they deliver on Sundays.', collect: {'delivers_sundays': 'true or false'}),
/// );
/// final done = await vapi.waitForCall(call.id);
/// print(done.summary);
/// ```
class VapiClient {
  VapiClient({this.apiKey, this.baseUrl = 'https://api.vapi.ai', http.Client? httpClient})
      : _net = AiHttp(provider: 'Vapi', client: httpClient);

  String? apiKey;
  final String baseUrl;
  final AiHttp _net;

  Map<String, String> get _headers => {'Authorization': 'Bearer ${apiKey?.trim() ?? ''}'};

  Uri _uri(String path, [Map<String, String>? query]) {
    final u = Uri.parse('$baseUrl$path');
    return query == null || query.isEmpty ? u : u.replace(queryParameters: query);
  }

  Future<Object?> _get(String path, {Map<String, String>? query, CancelToken? cancelToken}) async =>
      _net.json(await _net.get(_uri(path, query), headers: _headers, cancelToken: cancelToken));

  Future<Object?> _post(String path, Object body, {CancelToken? cancelToken}) async =>
      _net.json(await _net.post(_uri(path), headers: _headers, json: body, timeout: const Duration(seconds: 60), cancelToken: cancelToken));

  /// The body of `POST /call` for one or more numbers.
  static Map<String, dynamic> callBody({
    required List<({String number, String? name})> to,
    VapiVoiceAgent? agent,
    String? assistantId,
    String? phoneNumberId,
    Map<String, Object?>? variables,
    DateTime? scheduleAt,
    DateTime? latestAt,
    String? name,
  }) {
    if (agent == null && assistantId == null) throw ArgumentError('Give an agent or an assistantId.');
    if (to.isEmpty) throw ArgumentError('Give a number to call.');
    Map<String, dynamic> customer(({String number, String? name}) c) => {'number': c.number, if (c.name != null) 'name': c.name};
    return {
      if (name != null) 'name': name,
      if (assistantId != null) 'assistantId': assistantId else 'assistant': agent!.toJson(),
      if (variables != null && variables.isNotEmpty) 'assistantOverrides': {'variableValues': variables},
      if (phoneNumberId != null) 'phoneNumberId': phoneNumberId,
      if (to.length == 1) 'customer': customer(to.first) else 'customers': [for (final c in to) customer(c)],
      if (scheduleAt != null)
        'schedulePlan': {
          'earliestAt': scheduleAt.toUtc().toIso8601String(),
          if (latestAt != null) 'latestAt': latestAt.toUtc().toIso8601String(),
        },
    };
  }

  /// Calls [to] (E.164, e.g. `+14155550100`) with [agent], or a saved
  /// assistant by [assistantId]. [phoneNumberId] is the number to call
  /// from (see [listPhoneNumbers]). [scheduleAt] calls later instead.
  Future<VapiCall> createCall({
    required String to,
    String? toName,
    VapiVoiceAgent? agent,
    String? assistantId,
    String? phoneNumberId,
    Map<String, Object?>? variables,
    DateTime? scheduleAt,
    DateTime? latestAt,
    String? name,
    CancelToken? cancelToken,
  }) async {
    final j = await _post(
        '/call',
        callBody(
          to: [(number: to, name: toName)],
          agent: agent,
          assistantId: assistantId,
          phoneNumberId: phoneNumberId,
          variables: variables,
          scheduleAt: scheduleAt,
          latestAt: latestAt,
          name: name,
        ),
        cancelToken: cancelToken);
    return VapiCall.fromJson(j as Map);
  }

  /// Calls several numbers with the same agent at once.
  Future<VapiBatch> createCalls({
    required List<({String number, String? name})> to,
    VapiVoiceAgent? agent,
    String? assistantId,
    String? phoneNumberId,
    DateTime? scheduleAt,
    String? name,
    CancelToken? cancelToken,
  }) async {
    if (to.length == 1) {
      final c = await createCall(
          to: to.first.number,
          toName: to.first.name,
          agent: agent,
          assistantId: assistantId,
          phoneNumberId: phoneNumberId,
          scheduleAt: scheduleAt,
          name: name,
          cancelToken: cancelToken);
      return VapiBatch(calls: [c]);
    }
    final j = await _post(
        '/call', callBody(to: to, agent: agent, assistantId: assistantId, phoneNumberId: phoneNumberId, scheduleAt: scheduleAt, name: name),
        cancelToken: cancelToken) as Map;
    if (j['results'] == null && j['id'] != null) return VapiBatch(calls: [VapiCall.fromJson(j)]);
    return VapiBatch(
      calls: [for (final c in (j['results'] as List? ?? const []).whereType<Map>()) VapiCall.fromJson(c)],
      errors: [
        for (final e in (j['errors'] as List? ?? const []).whereType<Map>())
          (
            number: ((e['customer'] as Map?)?['number']) as String?,
            error: '${e['error'] ?? e['message'] ?? e}',
          ),
      ],
    );
  }

  /// One call, with its transcript, summary and recording once it ends.
  Future<VapiCall> getCall(String id, {CancelToken? cancelToken}) async =>
      VapiCall.fromJson(await _get('/call/${Uri.encodeComponent(id)}', cancelToken: cancelToken) as Map);

  /// Recent calls, newest first.
  Future<List<VapiCall>> listCalls(
      {int limit = 20, DateTime? since, String? assistantId, String? phoneNumberId, CancelToken? cancelToken}) async {
    final j = await _get('/call',
        query: {
          'limit': '${limit.clamp(1, 1000)}',
          if (since != null) 'createdAtGt': since.toUtc().toIso8601String(),
          if (assistantId != null) 'assistantId': assistantId,
          if (phoneNumberId != null) 'phoneNumberId': phoneNumberId,
        },
        cancelToken: cancelToken);
    final list = j is List ? j : (j is Map ? (j['results'] ?? j['data']) as List? : null) ?? const [];
    return [for (final c in list.whereType<Map>()) VapiCall.fromJson(c)];
  }

  /// The call each time it changes, until it has ended and its analysis
  /// has arrived (or [analysisWait] passes after the end).
  Stream<VapiCall> watchCall(
    String id, {
    Duration every = const Duration(seconds: 3),
    Duration timeout = const Duration(minutes: 30),
    Duration analysisWait = const Duration(seconds: 30),
    CancelToken? cancelToken,
  }) async* {
    final deadline = DateTime.now().add(timeout);
    DateTime? endedSeen;
    String? last;
    while (true) {
      if (cancelToken?.isCancelled ?? false) throw const AiCancelledException();
      final c = await getCall(id, cancelToken: cancelToken);
      final sig = '${c.status}|${c.lines.length}|${c.hasAnalysis}|${c.recordingUrl != null}';
      if (sig != last) {
        last = sig;
        yield c;
      }
      if (c.isEnded) {
        endedSeen ??= DateTime.now();
        if (c.hasAnalysis || DateTime.now().difference(endedSeen) >= analysisWait) return;
      }
      if (DateTime.now().isAfter(deadline)) return;
      await Future<void>.delayed(every);
    }
  }

  /// Waits until the call has ended (and its summary arrived), up to
  /// [timeout]; returns the latest state either way.
  Future<VapiCall> waitForCall(
    String id, {
    Duration timeout = const Duration(minutes: 15),
    Duration every = const Duration(seconds: 3),
    void Function(VapiCall call)? onUpdate,
    CancelToken? cancelToken,
  }) async {
    VapiCall? latest;
    await for (final c in watchCall(id, timeout: timeout, every: every, cancelToken: cancelToken)) {
      latest = c;
      onUpdate?.call(c);
    }
    return latest ?? await getCall(id, cancelToken: cancelToken);
  }

  /// Deletes a call's record (not a live call: use [endCall]).
  Future<void> deleteCall(String id, {CancelToken? cancelToken}) async =>
      _net.ensureOk(await _net.delete(_uri('/call/${Uri.encodeComponent(id)}'), headers: _headers, cancelToken: cancelToken));

  /// A fresh, short-lived link to a call's recording. [channel] is `mono`
  /// (both sides), `stereo`, `customer` or `assistant`.
  Future<String> recordingLink(String id, {String channel = 'mono', CancelToken? cancelToken}) async {
    final req = http.Request('GET', _uri('/call/${Uri.encodeComponent(id)}/$channel-recording'))
      ..followRedirects = false
      ..headers.addAll(_headers);
    final r = await _net.sendRequest(req, cancelToken: cancelToken, timeout: const Duration(seconds: 30));
    final location = r.headers['location'];
    if (r.statusCode >= 300 && r.statusCode < 400 && location != null) return location;
    _net.ensureOk(r);
    throw AiException('Vapi has no $channel recording for this call.', provider: 'Vapi');
  }

  /// Numbers in the account to call from.
  Future<List<VapiPhoneNumber>> listPhoneNumbers({int limit = 50, CancelToken? cancelToken}) async {
    final j = await _get('/phone-number', query: {'limit': '$limit'}, cancelToken: cancelToken);
    final list = j is List ? j : (j is Map ? (j['results'] ?? j['data']) as List? : null) ?? const [];
    return [for (final p in list.whereType<Map>()) VapiPhoneNumber.fromJson(p)];
  }

  /// Saved assistants.
  Future<List<VapiAssistant>> listAssistants({int limit = 50, CancelToken? cancelToken}) async {
    final j = await _get('/assistant', query: {'limit': '$limit'}, cancelToken: cancelToken);
    final list = j is List ? j : (j is Map ? (j['results'] ?? j['data']) as List? : null) ?? const [];
    return [for (final a in list.whereType<Map>()) VapiAssistant.fromJson(a)];
  }

  // Live call control: commands POSTed to the call's `monitor.controlUrl`.

  /// Sends a live command to a call in progress. [call] is a [VapiCall]
  /// or a call id. See https://docs.vapi.ai/calls/call-features.
  Future<void> control(Object call, Map<String, dynamic> command, {String? publicKey, CancelToken? cancelToken}) async {
    final c =
        call is VapiCall && call.controlUrl != null ? call : await getCall(call is VapiCall ? call.id : '$call', cancelToken: cancelToken);
    if (c.isEnded) throw AiException('That call has already ended.', provider: 'Vapi');
    final url = c.controlUrl == null ? null : Uri.tryParse(c.controlUrl!);
    if (url == null) throw AiException('This call has no live control (it may not have started yet).', provider: 'Vapi');
    if (url.scheme != 'https' || !(url.host == 'vapi.ai' || url.host.endsWith('.vapi.ai'))) {
      throw AiException('Refusing to send a command to ${url.host}: not a Vapi address.', provider: 'Vapi');
    }
    // The private key is never sent here; only an optional public key.
    _net.ensureOk(await _net.post(url,
        headers: {if (publicKey != null) 'Authorization': 'Bearer $publicKey'},
        json: command,
        timeout: const Duration(seconds: 20),
        cancelToken: cancelToken));
  }

  /// Makes the agent say [text] now (or play an https audio URL).
  Future<void> say(Object call, String text, {bool endCallAfter = false, bool interrupt = false, CancelToken? cancelToken}) => control(
      call,
      {
        'type': 'say',
        'content': text,
        if (endCallAfter) 'endCallAfterSpoken': true,
        if (interrupt) 'interruptAssistantEnabled': true,
      },
      cancelToken: cancelToken);

  /// Gives the agent a new instruction or fact mid-call. With [respond]
  /// false it is used on the agent's next turn, without interrupting.
  Future<void> addNote(Object call, String note, {bool respond = false, CancelToken? cancelToken}) => control(
      call,
      {
        'type': 'add-message',
        'message': {'role': 'system', 'content': note},
        'triggerResponseEnabled': respond,
      },
      cancelToken: cancelToken);

  /// Hangs up.
  Future<void> endCall(Object call, {CancelToken? cancelToken}) => control(call, {'type': 'end-call'}, cancelToken: cancelToken);

  /// Moves the call to [number] (E.164) or a SIP URI, after saying
  /// [message] if given.
  Future<void> transfer(Object call, String number, {String? message, CancelToken? cancelToken}) => control(
      call,
      {
        'type': 'transfer',
        'destination': number.startsWith('sip:') ? {'type': 'sip', 'sipUri': number} : {'type': 'number', 'number': number},
        if (message != null) 'content': message,
      },
      cancelToken: cancelToken);

  /// Mutes or unmutes the agent (`mute-assistant`, `unmute-assistant`)
  /// or the other side (`mute-customer`, `unmute-customer`).
  Future<void> mute(Object call, String control, {CancelToken? cancelToken}) =>
      this.control(call, {'type': 'control', 'control': control}, cancelToken: cancelToken);
}

/// Normalizes a phone number to E.164 (`+` and digits). Returns null when
/// it can't be one. Numbers without `+` get [defaultCountryCode] if given.
String? vapiE164(String input, {String? defaultCountryCode}) {
  final t = input.trim();
  if (t.startsWith('sip:')) return t;
  final plus = t.startsWith('+') || t.startsWith('00');
  var digits = t.replaceAll(RegExp(r'[^0-9]'), '');
  if (t.startsWith('00')) digits = digits.substring(2);
  if (!plus) {
    if (defaultCountryCode == null) return null;
    final cc = defaultCountryCode.replaceAll(RegExp(r'[^0-9]'), '');
    digits = '$cc${digits.startsWith('0') ? digits.substring(1) : digits}';
  }
  if (digits.length < 8 || digits.length > 15) return null;
  return '+$digits';
}

/// Phone calls for agents, made by a Vapi voice agent: call a business or
/// person for the user, collect answers, follow the call, steer it live,
/// and get the summary, transcript and recording.
///
/// Calls cost money and reach real people, so [placeCall] tools ask for
/// approval (`onToolApproval`) before every call by default.
///
/// ```dart
/// final vapi = VapiToolkit(apiKey: '…', phoneNumberId: '…', onBehalfOf: 'Sam');
/// Agent(toolkits: [vapi], onToolApproval: (call) => confirm(call));
/// ```
class VapiToolkit extends Toolkit {
  VapiToolkit({
    String? apiKey,
    this.phoneNumberId,
    this.assistantId,
    this.onBehalfOf,
    this.defaultCountryCode,
    this.voiceId = 'Elliot',
    this.modelProvider = 'openai',
    this.model = 'gpt-4.1-mini',
    this.maxCallMinutes = 10,
    this.maxBatch = 20,
    this.transferNumber,
    this.canCall,
    this.approval = ApprovalPolicy.always,
    http.Client? httpClient,
  }) : client = VapiClient(apiKey: apiKey, httpClient: httpClient);

  final VapiClient client;

  String? get apiKey => client.apiKey;
  set apiKey(String? v) {
    client.apiKey = v;
    _numbers = null;
  }

  /// The number to call from. Null uses the account's first number.
  String? phoneNumberId;

  /// A saved assistant to use instead of building one per call.
  String? assistantId;

  /// Whose behalf calls are made on ("Sam Lee"); the agent says so.
  String? onBehalfOf;

  /// Added to numbers written without `+`, e.g. `1` or `+251`.
  String? defaultCountryCode;

  /// The default Vapi voice and LLM for call agents.
  String voiceId;
  String modelProvider;
  String model;

  /// Longest a call may last.
  int maxCallMinutes;

  /// Most numbers in one `place_phone_calls`.
  int maxBatch;

  /// A number the agent may hand the call to (the user's own, say).
  String? transferNumber;

  /// Your rule for numbers that may be called (a block list, emergency
  /// numbers, a country). Return a reason to refuse, or null to allow.
  String? Function(String e164)? canCall;

  /// When `place_phone_call(s)` and spoken live commands ask first.
  ApprovalPolicy approval;

  List<VapiPhoneNumber>? _numbers;

  @override
  String get id => 'vapi';
  @override
  String get name => 'Vapi phone calls';
  @override
  String get apiKeyUrl => 'https://dashboard.vapi.ai/org/api-keys';
  @override
  bool get isConfigured => apiKey?.trim().isNotEmpty ?? false;

  @override
  String get instructions => 'You can phone people and businesses for the user with place_phone_call: a voice agent makes '
      'the call from your goal and context and reports back. Only call when the user asked for a call, with the exact '
      'number, and put everything the agent needs (names, dates, what to ask, limits) in goal and context; list the '
      'answers you need in collect. Calls take minutes: tell the user it is under way and check it with get_phone_call '
      '(wait=true waits for the end). Never call emergency numbers.';

  @override
  Future<String?> verify() async {
    try {
      requireKey(this, apiKey);
      await client.listPhoneNumbers(limit: 1);
      return null;
    } catch (e) {
      return '$e';
    }
  }

  /// The number calls come from: [phoneNumberId], or the first in the
  /// account.
  Future<String> fromNumberId() async {
    if (phoneNumberId != null && phoneNumberId!.isNotEmpty) return phoneNumberId!;
    final numbers = _numbers ??= await client.listPhoneNumbers();
    final usable = numbers.where((n) => n.status == null || n.status == 'active').toList();
    if (usable.isEmpty) {
      throw AiException('This Vapi account has no phone number to call from. Add one at https://dashboard.vapi.ai/phone-numbers.',
          provider: 'Vapi');
    }
    return usable.first.id;
  }

  /// Checks and normalizes a number the model gave; throws a readable
  /// error when it can't be called. Short numbers (emergency and service
  /// codes like 911, 112, 999) are always refused.
  String checkNumber(String raw) {
    final digits = raw.replaceAll(RegExp(r'[^0-9]'), '');
    if (!raw.trim().startsWith('sip:') && digits.length <= 6) {
      throw AiException('Emergency and short service numbers can\'t be called.', provider: 'Vapi');
    }
    final e164 = vapiE164(raw, defaultCountryCode: defaultCountryCode);
    if (e164 == null) {
      throw AiException('"$raw" is not a full phone number. Give it with the country code, e.g. +14155550100.', provider: 'Vapi');
    }
    final refusal = canCall?.call(e164);
    if (refusal != null) throw AiException(refusal, provider: 'Vapi');
    return e164;
  }

  VapiVoiceAgent _agent(Map<String, dynamic> i) {
    final collect = <String, String>{};
    final c = i['collect'];
    if (c is Map) {
      for (final e in c.entries) {
        collect['${e.key}'] = '${e.value}';
      }
    } else if (c is List) {
      for (final f in c) {
        if (f is Map && f['name'] != null) {
          collect['${f['name']}'] = '${f['description'] ?? f['name']}';
        } else if (f is String && f.trim().isNotEmpty) {
          collect[f.trim()] = f.trim();
        }
      }
    }
    final minutes = ((i['max_minutes'] as num?)?.toInt() ?? maxCallMinutes).clamp(1, maxCallMinutes);
    return VapiVoiceAgent(
      goal: '${i['goal']}',
      context: i['context'] as String?,
      firstMessage: (i['first_message'] as String?)?.trim().isEmpty ?? true ? null : i['first_message'] as String,
      onBehalfOf: onBehalfOf,
      voiceId: (i['voice'] as String?)?.trim().isNotEmpty ?? false ? i['voice'] as String : voiceId,
      language: (i['language'] as String?)?.trim().isEmpty ?? true ? null : i['language'] as String,
      modelProvider: modelProvider,
      model: model,
      maxDurationSeconds: minutes * 60,
      voicemailMessage: i['voicemail_message'] as String?,
      collect: collect,
      transferNumber: transferNumber,
    );
  }

  Map<String, dynamic> _started(VapiCall c) => {
        'id': c.id,
        'status': c.status,
        if (c.customerNumber != null) 'to': c.customerNumber,
      };

  static final _callSchema = <String, Schema>{
    'goal': Schema.string(description: 'What the call must achieve, in plain words, e.g. "Book a table for 4 at 7pm Friday".'),
    'context': Schema.string(description: 'Facts the agent may use: names, dates, order numbers, limits ("don\'t pay more than \$50").'),
    'collect': const Schema({
      'type': 'object',
      'description': 'Answers to bring back, name → meaning, e.g. {"booked": "true if booked", "time": "time agreed"}.',
      'additionalProperties': {'type': 'string'},
    }),
    'first_message': Schema.string(description: 'What to say when they answer. Leave out to let the agent open.'),
    'language': Schema.string(description: 'Language code to speak, e.g. "es". Leave out to match theirs.'),
    'voice': Schema.string(description: 'Vapi voice: Elliot, Clara, Emma, Godfrey, Kai, Layla, Naina, Neil, Nico, Sagar, Savannah, Sid.'),
    'max_minutes': Schema.integer(minimum: 1, maximum: 30),
    'voicemail_message': Schema.string(description: 'A short message to leave on voicemail. Leave out to hang up.'),
    'schedule_at': Schema.string(description: 'ISO date-time to call later instead of now, with the time zone.'),
  };

  @override
  Future<List<Tool>> tools() async => [
        Tool(
          name: 'place_phone_call',
          label: 'Placing a phone call',
          approval: approval,
          description: 'Phones a number for the user. An AI voice agent carries out the goal and reports back with a '
              'summary, the collected answers and the transcript. Returns the call id at once; check it with '
              'get_phone_call. Costs money and reaches a real person: only when the user asked.',
          parameters: Schema.object({
            'to': Schema.string(description: 'The number with country code, e.g. +14155550100.'),
            'to_name': Schema.string(description: 'Who is being called, if known.'),
            ..._callSchema,
          }, required: [
            'to',
            'goal'
          ]),
          execute: (i) async {
            requireKey(this, apiKey);
            final to = checkNumber('${i['to']}');
            final when = DateTime.tryParse('${i['schedule_at'] ?? ''}');
            final call = await client.createCall(
              to: to,
              toName: i['to_name'] as String?,
              agent: assistantId == null ? _agent(i) : null,
              assistantId: assistantId,
              phoneNumberId: await fromNumberId(),
              scheduleAt: when != null && when.isAfter(DateTime.now()) ? when : null,
              name: _title('${i['goal']}'),
              cancelToken: ToolContext.current?.cancelToken,
            );
            return {
              ..._started(call),
              'next': call.isScheduled
                  ? 'Scheduled. Check it later with get_phone_call.'
                  : 'Dialing. Tell the user, then use get_phone_call with wait=true for the result.',
            };
          },
        ),
        Tool(
          name: 'place_phone_calls',
          label: 'Placing phone calls',
          approval: approval,
          description: 'Phones several numbers at once with the same goal (asking shops for a price, restaurants for a '
              'table…). Returns each call id; compare results with get_phone_call.',
          parameters: Schema.object({
            'to': Schema.array(
                const Schema({
                  'type': 'object',
                  'properties': {
                    'number': {'type': 'string'},
                    'name': {'type': 'string'},
                  },
                  'required': ['number'],
                }),
                description: 'Numbers with country code, and who each is.'),
            ..._callSchema,
          }, required: [
            'to',
            'goal'
          ]),
          execute: (i) async {
            requireKey(this, apiKey);
            final raw = (i['to'] as List? ?? const []);
            if (raw.length > maxBatch) return {'error': 'At most $maxBatch numbers at once.'};
            final to = [
              for (final t in raw)
                t is Map ? (number: checkNumber('${t['number']}'), name: t['name'] as String?) : (number: checkNumber('$t'), name: null),
            ];
            final when = DateTime.tryParse('${i['schedule_at'] ?? ''}');
            final batch = await client.createCalls(
              to: to,
              agent: assistantId == null ? _agent(i) : null,
              assistantId: assistantId,
              phoneNumberId: await fromNumberId(),
              scheduleAt: when != null && when.isAfter(DateTime.now()) ? when : null,
              name: _title('${i['goal']}'),
              cancelToken: ToolContext.current?.cancelToken,
            );
            return {
              'calls': [for (final c in batch.calls) _started(c)],
              if (batch.errors.isNotEmpty)
                'failed': [
                  for (final e in batch.errors) {'to': e.number, 'error': e.error}
                ],
            };
          },
        ),
        Tool(
          name: 'get_phone_call',
          label: 'Checking a phone call',
          description: 'A call\'s status, outcome, summary, collected answers, cost and transcript. With wait=true, '
              'waits (up to max_wait_seconds) for the call to end and its summary to arrive.',
          parameters: Schema.object({
            'id': Schema.string(),
            'wait': Schema.boolean(),
            'max_wait_seconds': Schema.integer(minimum: 5, maximum: 900),
            'include_transcript': Schema.boolean(),
          }, required: [
            'id'
          ]),
          execute: (i) async {
            requireKey(this, apiKey);
            final id = '${i['id']}';
            final token = ToolContext.current?.cancelToken;
            final call = i['wait'] == true
                ? await client.waitForCall(id,
                    timeout: Duration(seconds: ((i['max_wait_seconds'] as num?)?.toInt() ?? 300).clamp(5, 900)), cancelToken: token)
                : await client.getCall(id, cancelToken: token);
            return call.toJson(includeTranscript: i['include_transcript'] != false);
          },
        ),
        Tool(
          name: 'list_phone_calls',
          label: 'Listing phone calls',
          description: 'Recent calls made or received through Vapi, newest first, with outcome and summary.',
          parameters: Schema.object({
            'limit': Schema.integer(minimum: 1, maximum: 50),
            'since': Schema.string(description: 'ISO date; only calls after it.'),
          }, required: []),
          execute: (i) async {
            requireKey(this, apiKey);
            final calls = await client.listCalls(
              limit: (i['limit'] as num?)?.toInt() ?? 10,
              since: DateTime.tryParse('${i['since'] ?? ''}'),
              cancelToken: ToolContext.current?.cancelToken,
            );
            return {
              'calls': [for (final c in calls) c.toJson(includeTranscript: false)],
            };
          },
        ),
        Tool(
          name: 'control_phone_call',
          label: 'Steering a phone call',
          approval: ApprovalPolicy.when((i) => i['action'] != 'end' && approval.requires(i)),
          description: 'Steers a call in progress: "say" makes the agent say text now, "note" gives the agent a new '
              'instruction or fact (used on its next turn), "transfer" hands the call to a number, "end" hangs up.',
          parameters: Schema.object({
            'id': Schema.string(),
            'action': Schema.enumOf(['say', 'note', 'transfer', 'end']),
            'text': Schema.string(description: 'What to say (say), the instruction (note), or a line before transferring.'),
            'number': Schema.string(description: 'For transfer: the number to hand the call to.'),
          }, required: [
            'id',
            'action'
          ]),
          execute: (i) async {
            requireKey(this, apiKey);
            final id = '${i['id']}';
            final text = (i['text'] as String?)?.trim();
            final token = ToolContext.current?.cancelToken;
            switch (i['action']) {
              case 'say':
                if (text == null || text.isEmpty) return {'error': 'Give the text to say.'};
                await client.say(id, text, cancelToken: token);
              case 'note':
                if (text == null || text.isEmpty) return {'error': 'Give the instruction.'};
                await client.addNote(id, text, cancelToken: token);
              case 'transfer':
                final n = '${i['number'] ?? transferNumber ?? ''}';
                if (n.isEmpty) return {'error': 'Give the number to transfer to.'};
                await client.transfer(id, checkNumber(n), message: text, cancelToken: token);
              case 'end':
                await client.endCall(id, cancelToken: token);
              default:
                return {'error': 'Unknown action ${i['action']}.'};
            }
            return {'ok': true, 'id': id, 'action': i['action']};
          },
        ),
        Tool(
          name: 'phone_call_recording',
          label: 'Getting a call recording',
          description: 'A fresh link to a finished call\'s recording (expires after a while).',
          parameters: Schema.object({
            'id': Schema.string(),
            'channel': Schema.enumOf(['mono', 'stereo', 'customer', 'assistant']),
          }, required: [
            'id'
          ]),
          execute: (i) async {
            requireKey(this, apiKey);
            final url = await client.recordingLink('${i['id']}',
                channel: (i['channel'] as String?) ?? 'mono', cancelToken: ToolContext.current?.cancelToken);
            return {'url': url};
          },
        ),
        Tool(
          name: 'list_phone_numbers',
          label: 'Listing phone numbers',
          description: 'The numbers in the Vapi account that calls can be made from.',
          execute: (_) async {
            requireKey(this, apiKey);
            final numbers = _numbers = await client.listPhoneNumbers(cancelToken: ToolContext.current?.cancelToken);
            return {
              'numbers': [for (final n in numbers) n.toJson()],
              if (phoneNumberId != null) 'calling_from': phoneNumberId,
            };
          },
        ),
      ];

  static String _title(String goal) {
    final g = goal.trim().replaceAll(RegExp(r'\s+'), ' ');
    return g.length > 40 ? '${g.substring(0, 39)}…' : g;
  }
}
