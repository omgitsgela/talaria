import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Records EVERY outbound RPC the store makes while a realistic session is
/// driven end to end, and writes them to `build/outbound_probes.json`.
///
/// Why this exists: the gateway refuses a payload whose keys OR VALUES violate
/// its declared model, with `4001 invalid_params`, before any handler runs
/// (`tui_gateway/contracts/registry.py::canonical_param_problems`). The
/// key-name guard (`test/contract_parity_test.dart`) reads the source, so it
/// cannot see a call whose params are built in a variable, and it cannot see a
/// VALUE at all — a null in a required field is a refusal it would never catch.
/// This probe records what the app actually sends, and
/// `scripts/audit_outbound_params.py` validates those payloads against the live
/// gateway contract (run it with the gateway's interpreter).
///
/// The file lives in `build/` (never committed): it is a capture of this app's
/// traffic, and the fixtures inside it use example hosts only.
final _cfg = GatewayConfig(url: 'http://example.internal:9119');

class ProbeGateway extends GatewayClient {
  ProbeGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final probes = <Map<String, dynamic>>[];

  @override
  GwConnectionState get state => GwConnectionState.open;
  @override
  Stream<GatewayEvent> get events => pushed.stream;
  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Future<void> connect({bool isReconnect = false}) async {}

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    // jsonEncode round trip == what actually goes on the wire (Dart-only values
    // would have thrown already in the real client).
    probes.add({
      'method': method,
      'params': jsonDecode(jsonEncode(params)),
    });
    return switch (method) {
      'session.create' => {
          'session_id': 'probe-live',
          'stored_session_id': 'probe-stored',
          'execution_generation': 1,
        },
      'session.resume' => {
          'session_id': 'probe-live',
          'stored_session_id': 'probe-stored',
          'messages': const <Map<String, dynamic>>[],
          'message_count': 0,
          'execution_generation': 2,
        },
      'session.list' => {'sessions': const <Map<String, dynamic>>[]},
      'session.active_list' => {'sessions': const <Map<String, dynamic>>[]},
      'session.history' => {'messages': const <Map<String, dynamic>>[]},
      'prompt.submit' => {'status': 'streaming'},
      'session.usage' => {'context_used': 1, 'context_max': 2},
      'session.context_breakdown' => const <String, dynamic>{},
      'model.options' => {'models': const <Map<String, dynamic>>[]},
      'profiles.list' => {'profiles': const <Map<String, dynamic>>[]},
      'config.get' => {'value': null},
      'config.set' => {'ok': true},
      'slash.exec' => {'output': ''},
      'complete.slash' => {'completions': const <String>[]},
      'image.attach_bytes' => {'ref': '@image:/tmp/probe.png'},
      'image.detach' => {'ok': true},
      'system.battery' => {'level': 0.5, 'plugged': false},
      _ => const <String, dynamic>{},
    };
  }

  void emit(String type, Map<String, dynamic> data,
          {String sid = 'probe-live'}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  @override
  Future<void> dispose() async {
    await pushed.close();
  }
}

void main() {
  test('capture every outbound payload a driven session produces', () async {
    SharedPreferences.setMockInitialValues({});
    final gw = ProbeGateway();
    final store = ChatStore(config: _cfg, client: gw);

    await store.connect();
    await store.resumeSession('probe-stored');

    // Reading: the two durable pulls a reader triggers.
    gw.emit('sessions.changed', {});
    await Future<void>.delayed(const Duration(milliseconds: 1200));

    // A turn of prose with reasoning: usage + turn-status reconciliation fire
    // inside the turn, not just from the user's thumb.
    gw.emit('message.start', {});
    gw.emit('reasoning.delta', {'text': 'checking the build'});
    gw.emit('message.delta', {'text': 'The build is fine.'});
    gw.emit('message.interim', {
      'text': 'The build is fine.',
      'already_streamed': true,
    });
    gw.emit('message.complete', {
      'text': 'The build is fine.',
      'usage': {'context_used': 10, 'context_max': 100},
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Sending, queueing and stopping.
    await store.send('probe message');
    store.enqueuePrompt('queued probe');
    await store.sendQueuedPromptNow(store.queuedPrompts.first.id);
    await store.interrupt();

    // A canonical approval and a legacy one (the two vocabularies).
    gw.emit('approval.request', {
      'prompt_id': 'p-canonical',
      'execution_generation': 3,
      'command': 'rm -rf /tmp/probe',
      'choices': ['once', 'never'],
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await store.respondApproval(approved: true);
    gw.emit('approval.request', {
      'request_id': 'r-legacy',
      'command': 'sudo reboot',
      'choices': ['once', 'never'],
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await store.respondApproval(approved: false);

    // A canonical clarify and a legacy batch clarify.
    gw.emit('clarify.request', {
      'prompt_id': 'c-canonical',
      'execution_generation': 4,
      'question': 'Which pack should I emit?',
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await store.respondApproval(approved: true, choice: 'dev');
    gw.emit('clarify.request', {
      'request_id': 'c-legacy',
      'questions': [
        {'question_id': 'q1', 'question': 'First?'},
        {'question_id': 'q2', 'question': 'Second?'}
      ],
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await store.respondApproval(approved: true, choice: 'yes', questionId: 'q1');

    // Settings / roster / session actions that all ride the same transport.
    await store.loadModels();
    await store.setModel('gpt-probe');
    await store.refreshReasoningDisplay();
    await store.refreshGoal();
    await store.dismissGoal();
    await store.loadContextBreakdown();
    await store.pollBattery();
    await store.setTitle('probe-stored', 'renamed probe');
    await store.setHidden('probe-stored', true);
    await store.compressSession(storedId: 'probe-stored');
    await store.deleteSession('probe-stored');

    final out = File('build/outbound_probes.json');
    out.parent.createSync(recursive: true);
    out.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(gw.probes));

    // Fail loudly if the capture is empty: a silent no-op probe is how a guard
    // stops protecting anything.
    expect(gw.probes.length, greaterThan(10),
        reason: 'the drive produced almost no outbound traffic — the probe is '
            'not exercising the app');
    expect(gw.probes.map((p) => p['method']).toSet(), containsAll(<String>{
      'session.create',
      'session.resume',
      'session.history',
      'prompt.submit',
      'session.interrupt',
      'approval.respond',
      'clarify.respond',
    }));

    store.dispose();
  });
}
