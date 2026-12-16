import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 73, Task A: the app applies the global /busy mode CLIENT-side on a
/// canonical gateway.
///
/// Verified root cause: the canonical `prompt.submit` ALWAYS admits mid-turn
/// text to the FIFO with status `queued` (`gateway/session_controls.py`
/// submission() hard-codes intent 'queue'; `session_authority.py` has no
/// busy-mode awareness). The /busy mode (interrupt|queue|steer) is applied by
/// the CLIENT via `session.steer` / `session.redirect` (the TUI-26 contract,
/// `gateway/session_busy_controls.py` correct()), exactly like Hermes Desktop
/// (`ui-tui/src/app/submissionCore.ts`). A legacy sidecar still applies the
/// mode server-side, so the app must leave that path as a bare submit.
final _cfg = GatewayConfig(url: 'http://localhost:1');

/// A faithful canonical authority for busy-mode routing. It fences the two
/// correction verbs on `execution_generation`, answers `config.get key=busy`,
/// and records every outbound call so a test can prove which verb carried the
/// text (and that it was delivered exactly once).
class BusyGateway extends GatewayClient {
  BusyGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  // ── the server's own state ─────────────────────────────────────────
  bool canonical = true;
  bool running = true;

  /// What a resume snapshot reports as `execution_generation`.
  int generation = 3;

  /// What the correction verbs fence against. A mismatch is `stale_generation`.
  int steerFence = 3;

  /// The value `config.get key=busy` reports for the session.
  String busyMode = 'steer';

  /// A legacy host does not serve `config.get key=busy` (-32601).
  bool busyUnsupported = false;

  /// Gate the busy-mode read so a test can race it against the turn ending.
  Completer<Map<String, dynamic>>? busyGate;

  /// Gate the correction reply so a test can hold the ACK in flight.
  Completer<Map<String, dynamic>>? controlGate;

  /// The gateway does not serve the correction verb (a sidecar / old owner).
  bool controlUnsupported = false;

  /// Answer the correction as a plain rejection (no `delivered` receipt): the
  /// text MAY already have been followed, so the app must not replay it.
  bool controlRejected = false;

  /// With [controlRejected], attach `delivered:false` at the same generation:
  /// the safe-to-re-admit receipt.
  bool controlDeliveredFalse = false;

  List<Map<String, dynamic>> historyRows = [
    {'role': 'user', 'content': 'hello', 'row_id': 1, 'timestamp': 1.0},
  ];

  final GwConnectionState _state = GwConnectionState.open;
  @override
  GwConnectionState get state => _state;
  @override
  Stream<GatewayEvent> get events => pushed.stream;
  @override
  Stream<ServerRequest> get serverRequests => const Stream.empty();
  @override
  Stream<GwConnectionState> get stateChanges => _stateCtl.stream;
  @override
  Future<void> connect({bool isReconnect = false}) async {
    _stateCtl.add(GwConnectionState.open);
  }

  Map<String, dynamic> _snapshot() => {
        'session_id': 'live-1',
        'stored_session_id': 'stored-1',
        if (canonical) 'subscription_id': 'sub-1',
        if (canonical) 'authority_epoch': 7,
        'revision': 7,
        'execution_generation': generation,
        'running': running,
        'message_count': historyRows.length,
        'messages': historyRows.map((r) => Map<String, dynamic>.from(r)).toList(),
        'pending': const <Map<String, dynamic>>[],
        'info': {'model': 'test-model', 'yolo': false},
      };

  GatewayError _refusal(String reason, String method) => GatewayError(reason,
      code: 4001, data: {'reason': reason}, method: method);

  GatewayError _unknown(String method) => GatewayError(
      'unknown method: $method',
      code: -32601,
      data: {'reason': 'unknown_method'},
      method: method);

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));

    if (method == 'config.get') {
      final key = params['key'];
      if (key == 'busy') {
        if (busyUnsupported) throw _unknown(method);
        final gate = busyGate;
        if (gate != null) {
          busyGate = null;
          return gate.future;
        }
        return {'key': 'busy', 'value': busyMode};
      }
      return {'key': key, 'value': '1', 'display': 'show'};
    }

    if (method == 'session.steer' || method == 'session.redirect') {
      if (controlUnsupported) throw _unknown(method);
      if (params['execution_generation'] != steerFence) {
        throw _refusal('stale_generation', method);
      }
      final gate = controlGate;
      if (gate != null) {
        controlGate = null;
        return gate.future;
      }
      if (controlRejected) {
        return {
          'status': 'rejected',
          'execution_generation': steerFence,
          if (controlDeliveredFalse) 'delivered': false,
        };
      }
      return {
        'status': method == 'session.steer' ? 'queued' : 'redirected',
        'text': params['text'],
        'execution_generation': steerFence,
        'authority_epoch': 7,
      };
    }

    if (method == 'prompt.submit') {
      final queued = params['queued'] == true;
      return {
        'status': (running || queued) ? 'queued' : 'streaming',
        'admission_id': 'adm-1',
      };
    }

    return switch (method) {
      'session.resume' || 'session.create' => _snapshot(),
      'session.history' => {
          'messages':
              historyRows.map((r) => Map<String, dynamic>.from(r)).toList(),
        },
      'session.active_list' => {
          'sessions': [
            {'id': 'live-1', 'session_key': 'stored-1', 'status': 'working'}
          ]
        },
      'session.list' => {
          'sessions': [
            {
              'session_id': 'stored-1',
              'id': 'stored-1',
              'title': 'Busy mode',
              'source': 'local',
              'started_at': 1.0,
              'message_count': historyRows.length,
              'running': running,
              'last_active_at': 2.0,
            }
          ],
          'scope': canonical ? 'stored' : 'live',
          'next_cursor': null,
        },
      'session.detach' => {'detached': true},
      'session.stats' => {'context_used': 1, 'context_max': 2},
      'config.set' => {'key': params['key'], 'value': params['value']},
      'slash.exec' => {'type': 'exec', 'output': '', 'notice': ''},
      _ => <String, dynamic>{},
    };
  }

  void emit(String type, Map<String, dynamic> data, {String sid = 'live-1'}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  int countOf(String method) => calls.where((c) => c.$1 == method).length;
  List<Map<String, dynamic>> callsOf(String method) =>
      calls.where((c) => c.$1 == method).map((c) => c.$2).toList();
  Map<String, dynamic> lastCall(String method) =>
      calls.lastWhere((c) => c.$1 == method).$2;

  @override
  Future<void> dispose() async {
    await pushed.close();
    await _stateCtl.close();
  }
}

Future<ChatStore> _open(WidgetTester tester, BusyGateway gw) async {
  SharedPreferences.setMockInitialValues({});
  final store = ChatStore(config: _cfg, client: gw);
  addTearDown(store.dispose);
  await store.connect();
  await store.resumeSession('stored-1');
  // Let the fire-and-forget busy-mode read settle before the test sends.
  await tester.pump(const Duration(milliseconds: 60));
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('T1 steer mode routes session.steer, never prompt.submit',
      (tester) async {
    final gw = BusyGateway()..busyMode = 'steer';
    final store = await _open(tester, gw);

    expect(await store.send('steer this'), isTrue);

    expect(gw.countOf('session.steer'), 1);
    expect(gw.countOf('session.redirect'), 0);
    expect(gw.countOf('prompt.submit'), 0,
        reason: 'a steer-mode mid-turn send is a correction, not an admission');
    final steer = gw.lastCall('session.steer');
    expect(steer['text'], 'steer this');
    expect(steer['session_id'], 'live-1');
    expect(steer['execution_generation'], 3);
    expect(steer.keys.toSet(), {'session_id', 'text', 'execution_generation'},
        reason: 'controls are text-only: no submission_id, no attachments');
  });

  testWidgets('T2 interrupt mode routes session.redirect', (tester) async {
    final gw = BusyGateway()..busyMode = 'interrupt';
    final store = await _open(tester, gw);

    expect(await store.send('redirect this'), isTrue);

    expect(gw.countOf('session.redirect'), 1);
    expect(gw.countOf('session.steer'), 0);
    expect(gw.countOf('prompt.submit'), 0);
    final redirect = gw.lastCall('session.redirect');
    expect(redirect['text'], 'redirect this');
    expect(redirect['execution_generation'], 3);
  });

  testWidgets('T3 queue mode stays a plain prompt.submit', (tester) async {
    final gw = BusyGateway()..busyMode = 'queue';
    final store = await _open(tester, gw);

    expect(await store.send('queue this'), isTrue);

    expect(gw.countOf('prompt.submit'), 1);
    expect(gw.countOf('session.steer'), 0);
    expect(gw.countOf('session.redirect'), 0);
    expect(gw.lastCall('prompt.submit')['text'], 'queue this');
  });

  testWidgets('T4 mode-read racing the turn end never controls a dead turn',
      (tester) async {
    final gw = BusyGateway()..busyMode = 'steer';
    // Hold the busy-mode read in flight across the whole turn. Keep a local
    // handle: the fake consumes (nulls) gw.busyGate when the read picks it up.
    final gate = Completer<Map<String, dynamic>>();
    gw.busyGate = gate;
    final store = await _open(tester, gw);
    expect(gw.countOf('config.get'), greaterThanOrEqualTo(1));

    // The turn ends while the mode read is still outstanding.
    gw.running = false;
    gw.generation = 4;
    gw.emit('message.complete', {});
    await tester.pump(const Duration(milliseconds: 60));

    // Only now does the mode read land (steer). The send that follows must be
    // a fresh admission, not a correction against the dead generation.
    gate.complete({'key': 'busy', 'value': 'steer'});
    await tester.pump(const Duration(milliseconds: 60));

    expect(await store.send('after the turn'), isTrue);
    expect(gw.countOf('session.steer'), 0,
        reason: 'never a control against a dead generation');
    expect(gw.countOf('session.redirect'), 0);
    expect(gw.countOf('prompt.submit'), 1, reason: 'exactly-once delivery');
    expect(gw.lastCall('prompt.submit')['text'], 'after the turn');
  });

  testWidgets('T5 stale_generation -> one re-resume then steer at the new gen',
      (tester) async {
    final gw = BusyGateway()
      ..busyMode = 'steer'
      ..generation = 3
      ..steerFence = 4;
    final store = await _open(tester, gw);
    expect(gw.countOf('session.resume'), 1);

    // The live generation advanced; the re-resume must report the new one.
    gw.generation = 4;
    expect(await store.send('correct this'), isTrue);

    final steers = gw.callsOf('session.steer');
    expect(steers.length, 2, reason: 'one refused attempt, one accepted retry');
    expect(steers[0]['execution_generation'], 3);
    expect(steers[1]['execution_generation'], 4);
    expect(gw.countOf('session.resume'), 2, reason: 'exactly one re-resume');
    expect(gw.countOf('prompt.submit'), 0, reason: 'text delivered once, via steer');
  });

  testWidgets('T6 rejected+delivered:false re-admits via prompt.submit once',
      (tester) async {
    final gw = BusyGateway()
      ..busyMode = 'steer'
      ..controlRejected = true
      ..controlDeliveredFalse = true;
    final store = await _open(tester, gw);

    expect(await store.send('re-admit me'), isTrue);

    expect(gw.countOf('session.steer'), 1);
    expect(gw.countOf('prompt.submit'), 1,
        reason: 'the safe receipt re-admits the SAME text, never drops it');
    final submit = gw.lastCall('prompt.submit');
    expect(submit['text'], 're-admit me');
    expect(submit['submission_id'], isA<String>());
    expect((submit['submission_id'] as String).isNotEmpty, isTrue);
  });

  testWidgets('T7 /queue under steer mode holds client-side, drains queued:true',
      (tester) async {
    final gw = BusyGateway()..busyMode = 'steer';
    final store = await _open(tester, gw);

    await store.execSlashDispatch('/queue hold this');
    await tester.pump(const Duration(milliseconds: 60));

    expect(gw.countOf('prompt.submit'), 0, reason: '/queue is held, not sent');
    expect(gw.countOf('session.steer'), 0,
        reason: '/queue must not be routed as a live correction');
    expect(store.queuedPrompts.map((p) => p.text), contains('hold this'));

    // The turn ends: the held prompt drains as a forced-queue admission.
    gw.running = false;
    gw.emit('message.complete', {});
    await tester.pump(const Duration(milliseconds: 400));

    expect(gw.countOf('prompt.submit'), 1);
    final submit = gw.lastCall('prompt.submit');
    expect(submit['queued'], true);
    expect(submit['text'], 'hold this');
  });

  testWidgets('T8 legacy sidecar stays a bare prompt.submit', (tester) async {
    final gw = BusyGateway()
      ..canonical = false
      ..busyUnsupported = true
      ..busyMode = 'steer';
    final store = await _open(tester, gw);

    expect(await store.send('legacy mid-turn'), isTrue);

    expect(gw.countOf('prompt.submit'), 1);
    expect(gw.countOf('session.steer'), 0,
        reason: 'the sidecar applies the mode server-side');
    expect(gw.countOf('session.redirect'), 0);
    expect(gw.lastCall('prompt.submit').containsKey('submission_id'), isFalse);
  });
}