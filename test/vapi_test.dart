import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omni_ai/omni_ai.dart';

/// A finished call, trimmed from the shape `GET /call/{id}` returns.
Map<String, dynamic> _endedCall() => {
      'id': 'call_1',
      'orgId': 'org',
      'type': 'outboundPhoneCall',
      'status': 'ended',
      'endedReason': 'customer-ended-call',
      'createdAt': '2026-11-15T10:00:00.000Z',
      'startedAt': '2026-11-15T10:00:05.000Z',
      'endedAt': '2026-11-15T10:02:10.000Z',
      'cost': 0.1834,
      'customer': {'number': '+14155550100', 'name': 'Luigi\'s'},
      'monitor': {'controlUrl': 'https://phone-call-websocket.aws-us-west-2-backend-production1.vapi.ai/call_1/control'},
      'artifact': {
        'transcript': 'AI: Hi!\nUser: Hello.',
        'presignedMonoUrl': 'https://storage.vapi.ai/rec.wav?sig=1',
        'messages': [
          {'role': 'system', 'message': 'You are a caller.'},
          {'role': 'bot', 'message': 'Hi, I am calling to book a table.', 'secondsFromStart': 1.2},
          {'role': 'user', 'message': 'Sure, for how many?', 'secondsFromStart': 3.4},
          {'role': 'tool_calls', 'toolCalls': []},
        ],
      },
      'analysis': {
        'summary': 'Booked a table for 4 at 7pm.',
        'structuredData': {'booked': true, 'time': '7pm'},
        'successEvaluation': 'true',
      },
    };

void main() {
  group('VapiCall', () {
    test('reads status, outcome, transcript lines, analysis and recording', () {
      final c = VapiCall.fromJson(_endedCall());
      expect(c.isEnded, isTrue);
      expect(c.outcome, 'They hung up');
      expect(c.duration, const Duration(minutes: 2, seconds: 5));
      expect(c.lines.map((l) => l.role), ['assistant', 'user']);
      expect(c.summary, contains('Booked'));
      expect((c.structuredData as Map)['booked'], true);
      expect(c.recordingUrl, startsWith('https://storage.vapi.ai/'));
      final j = c.toJson();
      expect(j['collected'], {'booked': true, 'time': '7pm'});
      expect(j['duration_seconds'], 125);
      expect(j['cost_usd'], 0.1834);
      expect(j.containsKey('note'), isFalse);
    });

    test('notes when the analysis has not arrived', () {
      final j = VapiCall.fromJson({'id': 'x', 'status': 'ended'}).toJson();
      expect(j['note'], contains('summary'));
    });
  });

  group('VapiVoiceAgent', () {
    test('builds a transient assistant with tools, analysis and schema', () {
      const agent = VapiVoiceAgent(
        goal: 'Book a table for 4.',
        context: 'Name: Sam',
        onBehalfOf: 'Sam',
        transferNumber: '+14155550199',
        collect: {'booked': 'true if a table was booked', 'party_size': 'how many people', 'time': 'time agreed'},
      );
      final j = agent.toJson();
      final model = j['model'] as Map;
      expect(model['provider'], 'openai');
      final system = ((model['messages'] as List).first as Map)['content'] as String;
      expect(system, contains('Book a table for 4.'));
      expect(system, contains('Never pretend to be human'));
      expect(system, contains('on behalf of Sam'));
      final tools = [for (final t in model['tools'] as List) (t as Map)['type']];
      expect(tools, containsAll(['endCall', 'dtmf', 'transferCall']));
      expect((j['voice'] as Map)['voiceId'], 'Elliot');
      final props = ((j['analysisPlan'] as Map)['structuredDataPlan'] as Map)['schema']['properties'] as Map;
      expect(props['booked']['type'], 'boolean');
      expect(props['party_size']['type'], 'number');
      expect(props['time']['type'], 'string');
      expect(j['firstMessageMode'], 'assistant-speaks-first-with-model-generated-message');
    });
  });

  group('vapiE164', () {
    test('normalizes', () {
      expect(vapiE164('+1 (415) 555-0100'), '+14155550100');
      expect(vapiE164('0014155550100'), '+14155550100');
      expect(vapiE164('0911234567', defaultCountryCode: '+251'), '+251911234567');
      expect(vapiE164('4155550100'), isNull);
      expect(vapiE164('sip:bob@example.com'), 'sip:bob@example.com');
    });
  });

  group('VapiClient', () {
    test('createCall posts one customer; createCalls posts customers and reads errors', () async {
      final bodies = <Map>[];
      final client = VapiClient(
        apiKey: 'sk',
        httpClient: MockClient((r) async {
          expect(r.headers['Authorization'], 'Bearer sk');
          final b = jsonDecode(r.body) as Map;
          bodies.add(b);
          if (b['customers'] != null) {
            return http.Response(
                jsonEncode({
                  'results': [
                    {
                      'id': 'a',
                      'status': 'queued',
                      'customer': {'number': '+14155550100'}
                    },
                  ],
                  'errors': [
                    {
                      'customer': {'number': '+14155550101'},
                      'error': 'Invalid number'
                    },
                  ],
                }),
                201);
          }
          return http.Response(jsonEncode({'id': 'c1', 'status': 'queued'}), 201);
        }),
      );
      final when = DateTime.utc(2030, 1, 1, 9);
      final c = await client.createCall(
          to: '+14155550100', agent: const VapiVoiceAgent(goal: 'Hi'), phoneNumberId: 'pn', scheduleAt: when, variables: {'x': 1});
      expect(c.id, 'c1');
      expect(bodies.first['customer'], {'number': '+14155550100'});
      expect(bodies.first['phoneNumberId'], 'pn');
      expect(bodies.first['schedulePlan'], {'earliestAt': '2030-01-01T09:00:00.000Z'});
      expect(bodies.first['assistantOverrides'], {
        'variableValues': {'x': 1}
      });
      expect(bodies.first['assistant'], isA<Map>());

      final batch = await client.createCalls(
          to: [(number: '+14155550100', name: 'A'), (number: '+14155550101', name: null)], assistantId: 'as1', phoneNumberId: 'pn');
      expect(bodies.last['customers'], [
        {'number': '+14155550100', 'name': 'A'},
        {'number': '+14155550101'},
      ]);
      expect(bodies.last['assistantId'], 'as1');
      expect(batch.calls.single.id, 'a');
      expect(batch.errors.single.number, '+14155550101');
    });

    test('control posts to the Vapi control URL without the private key', () async {
      late http.Request sent;
      final client = VapiClient(
        apiKey: 'private',
        httpClient: MockClient((r) async {
          if (r.method == 'GET') return http.Response(jsonEncode({..._endedCall(), 'status': 'in-progress'}), 200);
          sent = r;
          return http.Response('{"status":"ok"}', 200);
        }),
      );
      await client.say('call_1', 'One moment please.');
      expect(sent.url.host, endsWith('.vapi.ai'));
      expect(sent.headers.containsKey('Authorization'), isFalse);
      expect(jsonDecode(sent.body), {'type': 'say', 'content': 'One moment please.'});
      await client.transfer('call_1', '+14155550199', message: 'Connecting you.');
      expect(jsonDecode(sent.body)['destination'], {'type': 'number', 'number': '+14155550199'});
    });

    test('control refuses non-Vapi hosts and ended calls', () async {
      final evil = VapiClient(
          apiKey: 'k',
          httpClient: MockClient((r) async => http.Response(
              jsonEncode({
                'id': 'c',
                'status': 'in-progress',
                'monitor': {'controlUrl': 'https://evil.example.com/control'},
              }),
              200)));
      expect(() => evil.endCall('c'), throwsA(isA<AiException>()));
      final ended = VapiClient(apiKey: 'k', httpClient: MockClient((r) async => http.Response(jsonEncode(_endedCall()), 200)));
      expect(() => ended.endCall('call_1'), throwsA(isA<AiException>()));
    });

    test('recordingLink returns the redirect target', () async {
      final client = VapiClient(
          apiKey: 'k',
          httpClient: MockClient((r) async {
            expect(r.url.path, '/call/c1/stereo-recording');
            return http.Response('', 302, headers: {'location': 'https://signed.example/rec.wav'});
          }));
      expect(await client.recordingLink('c1', channel: 'stereo'), 'https://signed.example/rec.wav');
    });

    test('waitForCall polls until ended with analysis', () async {
      var n = 0;
      final client = VapiClient(
          apiKey: 'k',
          httpClient: MockClient((r) async {
            n++;
            final status = n < 3 ? 'in-progress' : 'ended';
            return http.Response(jsonEncode(n < 3 ? {'id': 'c', 'status': status} : _endedCall()), 200);
          }));
      final seen = <String>[];
      final c = await client.waitForCall('c', every: Duration.zero, onUpdate: (c) => seen.add(c.status));
      expect(c.summary, isNotNull);
      expect(seen, ['in-progress', 'ended']);
    });
  });

  group('VapiToolkit', () {
    test('refuses emergency and partial numbers, honors canCall', () {
      final t = VapiToolkit(apiKey: 'k', canCall: (n) => n.startsWith('+1900') ? 'Premium numbers are blocked.' : null);
      for (final n in ['911', '112', '999', '+1 911']) {
        expect(() => t.checkNumber(n), throwsA(isA<AiException>()), reason: n);
      }
      expect(() => t.checkNumber('4155550100'), throwsA(isA<AiException>()));
      expect(() => t.checkNumber('+19005550100'), throwsA(predicate((e) => '$e'.contains('Premium'))));
      expect(t.checkNumber('+1 415 555 0100'), '+14155550100');
      t.defaultCountryCode = '1';
      expect(t.checkNumber('415 555 0100'), '+14155550100');
    });

    test('place_phone_call asks approval, picks the first active number, sends the goal', () async {
      final posted = <Map>[];
      final t = VapiToolkit(
        apiKey: 'k',
        onBehalfOf: 'Sam',
        httpClient: MockClient((r) async {
          if (r.url.path == '/phone-number') {
            return http.Response(
                jsonEncode([
                  {'id': 'pn_off', 'number': '+1', 'status': 'inactive'},
                  {'id': 'pn_1', 'number': '+14155550000', 'provider': 'twilio', 'status': 'active'},
                ]),
                200);
          }
          posted.add(jsonDecode(r.body) as Map);
          return http.Response(
              jsonEncode({
                'id': 'c9',
                'status': 'queued',
                'customer': {'number': '+14155550100'}
              }),
              201);
        }),
      );
      final tools = {for (final x in await t.tools()) x.name: x};
      expect(
          tools.keys,
          containsAll([
            'place_phone_call',
            'place_phone_calls',
            'get_phone_call',
            'list_phone_calls',
            'control_phone_call',
            'phone_call_recording',
            'list_phone_numbers'
          ]));
      expect(tools['place_phone_call']!.approval.kind, 'always');
      expect(tools['get_phone_call']!.needsApproval, isFalse);
      final control = tools['control_phone_call']!.approval;
      expect(control.requires({'action': 'end'}), isFalse);
      expect(control.requires({'action': 'say'}), isTrue);

      final out = await tools['place_phone_call']!.execute!({
        'to': '+1 (415) 555-0100',
        'goal': 'Book a table for 4 at 7pm Friday',
        'collect': {'booked': 'true if booked'},
        'max_minutes': 99,
      }) as Map;
      expect(out['id'], 'c9');
      final body = posted.single;
      expect(body['phoneNumberId'], 'pn_1');
      expect(body['customer'], {'number': '+14155550100'});
      expect(body['assistant']['maxDurationSeconds'], 600);
      expect('${body['assistant']['model']['messages']}', contains('on behalf of Sam'));
    });

    test('is part of OmniAI and its settings', () async {
      final ai = OmniAI(keyStore: MemoryKeyStore(), loadSavedKeys: false, vapiKey: 'v');
      expect(ai.vapi.isConfigured, isTrue);
      expect(ai.apiKey('vapi'), 'v');
      expect(ai.toolkits.map((t) => t.id), contains('vapi'));
      expect(ai.services.map((s) => s.id), contains('vapi'));
      await ai.setApiKey('vapi', 'w', persist: false);
      expect(ai.vapi.client.apiKey, 'w');
      ai.dispose();
    });
  });

  group('credits', () {
    test('OpenRouter reads account credits', () async {
      final ai = OmniAI(
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        openRouterKey: 'or',
        httpClient: MockClient((r) async {
          expect(r.url.path, '/api/v1/credits');
          return http.Response(
              jsonEncode({
                'data': {'total_credits': 20, 'total_usage': 7.5}
              }),
              200);
        }),
      );
      final c = await ai.credits('openrouter');
      expect(c.balance, 12.5);
      expect(c.total, 20);
      expect(c.used, 7.5);
      expect(c.source, 'account');
      expect('$c', 'openrouter: \$12.50 left');
      ai.dispose();
    });

    test('OpenRouter falls back to the key limit when credits are forbidden', () async {
      final ai = OmniAI(
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        openRouterKey: 'or',
        httpClient: MockClient((r) async {
          if (r.url.path.endsWith('/credits')) return http.Response('{"error":{"message":"Forbidden"}}', 403);
          return http.Response(
              jsonEncode({
                'data': {'limit': 10, 'usage': 4, 'limit_remaining': 6}
              }),
              200);
        }),
      );
      final c = await ai.credits('openrouter');
      expect(c.source, 'key');
      expect(c.balance, 6);
      expect(c.limit, 10);
      ai.dispose();
    });

    test('Vercel AI Gateway credits; other providers say they have none', () async {
      final ai = OmniAI(
        keyStore: MemoryKeyStore(),
        loadSavedKeys: false,
        gatewayKey: 'g',
        httpClient: MockClient((r) async => http.Response(jsonEncode({'balance': '95.50', 'total_used': '4.50'}), 200)),
      );
      final c = await ai.credits('gateway');
      expect(c.balance, 95.5);
      expect(c.used, 4.5);
      expect(() => ai.credits('google'), throwsA(isA<UnsupportedFeatureException>()));
      ai.dispose();
    });
  });
}
