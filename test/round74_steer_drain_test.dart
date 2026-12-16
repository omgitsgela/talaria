import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 74 regression suite: the strip and the queue must drain on EVERY
/// authoritative turn end, not only inside `_finishTurn`'s `if (_streaming)`.
///
/// The shipped round73 suite only proves the HAPPY path: `message.complete`
/// arrives while `_streaming` is still true, so `_finishTurn` clears the strip.
/// These tests drive the paths a phone actually hits: the terminal event is
/// lost (session frames route to whichever transport was attached) or arrives
/// AFTER the streaming flag was already repaired by the idle reconcile. The
/// strip (and the client queue) must still drain on authoritative idle
/// evidence. P1-P5 failed on main@731bdd6 before the round74 fix; C1 is the
/// green control that bounds the bug to the lost/reordered-terminal paths.
/// P6 isolates the `_finishTurn` ungating (a NON-reconcile flag repair) and
/// P7 isolates the clear predicate's parity with the ownership getter (the
/// legacy sidecar's empty-wildcard entries); both also failed pre-fix.
final _cfg = GatewayConfig(url: 'http://localhost:1');

class SteerGateway extends GatewayClient {
  SteerGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  bool running = true;
  int generation = 3;
  String busyMode = 'steer';

  /// Legacy sidecar mode: no authority snapshot keys (so the store stays
  /// non-canonical), create answers a draft with no stored key, and a
  /// mid-turn prompt.submit is applied server-side and answered `steered`.
  bool legacy = false;

  /// What `session.active_list` reports for the live runtime. The authoritative
  /// idle verdict that `reconcileActiveTurnStatus` consumes.
  String activeStatus = 'working';

  final Map<String, List<Map<String, dynamic>>> _history = {
    'stored-1': [
      {'role': 'user', 'content': 'hello', 'row_id': 1, 'timestamp': 1.0},
    ],
  };
  String activeStored = 'stored-1';
  List<Map<String, dynamic>> _rowsFor(String stored) =>
      _history.putIfAbsent(stored, () => <Map<String, dynamic>>[]);

  final Map<String, List<String>> _acceptedSteers = {};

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

  Map<String, dynamic> _snapshot(String stored) {
    final rows = _rowsFor(stored);
    return {
      'session_id': 'live-$stored',
      'stored_session_id': stored,
      'subscription_id': 'sub-1',
      'authority_epoch': 7,
      'revision': 7,
      'execution_generation': generation,
      'running': running,
      'message_count': rows.length,
      'messages': rows.map((r) => Map<String, dynamic>.from(r)).toList(),
      'pending': const <Map<String, dynamic>>[],
      'info': {'model': 'test-model', 'yolo': false},
    };
  }

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));

    if (method == 'config.get') {
      final key = params['key'];
      if (key == 'busy') return {'key': 'busy', 'value': busyMode};
      return {'key': key, 'value': '1', 'display': 'show'};
    }

    if (method == 'session.steer' || method == 'session.redirect') {
      _acceptedSteers
          .putIfAbsent(activeStored, () => <String>[])
          .add(params['text'].toString());
      return {
        'status': method == 'session.steer' ? 'queued' : 'redirected',
        'text': params['text'],
        'execution_generation': generation,
        'authority_epoch': 7,
      };
    }

    if (method == 'prompt.submit') {
      if (legacy) {
        if (running) {
          return {'status': busyMode == 'steer' ? 'steered' : 'queued'};
        }
        running = true;
        return {'status': 'streaming'};
      }
      return {
        'status': running ? 'queued' : 'streaming',
        'admission_id': 'adm-1',
      };
    }

    if (method == 'session.resume') {
      activeStored = params['session_id']?.toString() ?? 'stored-1';
      final snap = _snapshot(activeStored);
      if (legacy) {
        snap.remove('subscription_id');
        snap.remove('authority_epoch');
        snap.remove('stored_session_id');
      }
      return snap;
    }

    if (method == 'session.create' && legacy) {
      // A sidecar draft: live runtime id, but no stored key and no authority
      // snapshot keys, so the store keeps `_activeStoredSessionId == null`.
      return {
        'session_id': 'live-draft',
        'execution_generation': generation,
        'running': false,
        'messages': const <Map<String, dynamic>>[],
        'pending': const <Map<String, dynamic>>[],
        'info': {'model': 'test-model', 'yolo': false},
      };
    }

    return switch (method) {
      'session.create' => _snapshot('stored-1'),
      'session.history' => {
          'messages': _rowsFor(activeStored)
              .map((r) => Map<String, dynamic>.from(r))
              .toList(),
        },
      'session.active_list' => {
          'sessions': [
            {
              'id': 'live-stored-1',
              'session_key': 'stored-1',
              'status': activeStatus,
            }
          ]
        },
      'session.list' => {
          'sessions': [
            {
              'session_id': 'stored-1',
              'id': 'stored-1',
              'title': 'Steer',
              'source': 'local',
              'started_at': 1.0,
              'message_count': _rowsFor('stored-1').length,
              'running': running,
              'last_active_at': 2.0,
            }
          ],
          'scope': 'stored',
          'next_cursor': null,
        },
      'session.detach' => {'detached': true},
      'session.stats' => {'context_used': 1, 'context_max': 2},
      'config.set' => {'key': params['key'], 'value': params['value']},
      'slash.exec' => {'type': 'exec', 'output': '', 'notice': ''},
      _ => <String, dynamic>{},
    };
  }

  /// The host ended the turn and flushed the accepted steers to the DB, but the
  /// phone NEVER receives `message.complete` (socket dropped / overflow / the
  /// frame went to another attached transport). The only evidence left is the
  /// authoritative idle status + the `sessions.changed` the DB write triggers.
  void endTurnOnHostOnly() {
    running = false;
    activeStatus = 'idle';
    final pending = _acceptedSteers.remove(activeStored) ?? const <String>[];
    final rows = _rowsFor(activeStored);
    for (final text in pending) {
      rows.add({
        'role': 'user',
        'content': text,
        'display_kind': 'steer',
        'row_id': rows.length + 1,
        'timestamp': 2.0,
      });
    }
  }

  void emit(String type, Map<String, dynamic> data,
      {String sid = 'live-stored-1'}) {
    if (type == 'message.complete') {
      final pending = _acceptedSteers.remove(activeStored) ?? const <String>[];
      final rows = _rowsFor(activeStored);
      for (final text in pending) {
        rows.add({
          'role': 'user',
          'content': text,
          'display_kind': 'steer',
          'row_id': rows.length + 1,
          'timestamp': 2.0,
        });
      }
    }
    pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));
  }

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  /// Drive the connection-state stream (a socket blip repairs the store's
  /// optimistic streaming flag via `_onState(reconnecting)`).
  void emitState(GwConnectionState s) => _stateCtl.add(s);

  @override
  Future<void> dispose() async {
    await pushed.close();
    await _stateCtl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SteerGateway gw;
  late ChatStore store;
  final created = <ChatStore>[];

  tearDown(() {
    for (final s in created) {
      s.dispose();
    }
    created.clear();
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1260, 2700);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    gw = SteerGateway();
    store = ChatStore(config: _cfg, client: gw);
    created.add(store);
    await store.connect();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: HomeScreen(storeOverride: store))));
    await tester.pump();
    await store.resumeSession('stored-1');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
  }

  Rect composerRect(WidgetTester tester) =>
      tester.getRect(find.byType(TextField));

  /// Open a brand-new draft on a LEGACY sidecar: no stored session key, no
  /// authority snapshot, so mid-turn steers store the empty wildcard id.
  Future<void> openLegacyDraft(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1260, 2700);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    gw = SteerGateway()..legacy = true;
    store = ChatStore(config: _cfg, client: gw);
    created.add(store);
    await store.connect();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: HomeScreen(storeOverride: store))));
    await tester.pump();
    await store.createSession();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
  }

  group('lost / reordered terminal event (the phone case)', () {
    testWidgets(
        'P1 reconcile-idle repairs streaming but MUST also drain the steer strip',
        (tester) async {
      await open(tester);
      expect(await store.send('focus on the parser'), isTrue);
      await tester.pump();
      expect(store.pendingSteers.map((s) => s.text),
          contains('focus on the parser'));
      expect(store.streaming, isTrue);

      // Turn ends on the host; the terminal event never reaches this client.
      gw.endTurnOnHostOnly();
      store.resetStatusPollThrottleForTest();
      await store.reconcileActiveTurnStatus();
      await tester.pump();

      // The repair path DID its streaming job...
      expect(store.streaming, isFalse,
          reason: 'reconcile saw authoritative idle and repaired the flag');
      // ...so it must also retire the pending steer. Failed pre-fix: the
      // reconcile sealed the transcript but never cleared the strip.
      expect(store.pendingSteers, isEmpty,
          reason: 'an idle verdict means the accepted steer is no longer pending');
      expect(find.text('Steering the running turn'), findsNothing);
    });

    testWidgets(
        'P2 a replayed message.complete AFTER reconcile-idle must still drain',
        (tester) async {
      await open(tester);
      expect(await store.send('late complete'), isTrue);
      await tester.pump();
      expect(store.pendingSteers, isNotEmpty);

      // Ordering gate: reconcile runs FIRST and clears the streaming flag.
      gw.endTurnOnHostOnly();
      store.resetStatusPollThrottleForTest();
      await store.reconcileActiveTurnStatus();
      await tester.pump();
      expect(store.streaming, isFalse);

      // NOW the replayed terminal event lands. Pre-fix, _finishTurn's clear
      // was gated on _streaming, which is already false, so it was skipped.
      gw.emit('message.complete', {});
      await tester.pump();
      expect(store.pendingSteers, isEmpty,
          reason: 'the turn boundary must drain the strip even when the '
              'streaming flag was already repaired');
      expect(find.text('Steering the running turn'), findsNothing);
    });

    testWidgets(
        'P3 sessions.changed (the real device trigger) must drain the strip',
        (tester) async {
      await open(tester);
      expect(await store.send('db write trigger'), isTrue);
      await tester.pump();
      expect(store.pendingSteers, isNotEmpty);

      // The applied steer row flushed -> message_count bump -> sessions.changed.
      gw.endTurnOnHostOnly();
      store.resetStatusPollThrottleForTest();
      gw.emit('sessions.changed', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 60));

      expect(store.streaming, isFalse);
      expect(store.pendingSteers, isEmpty,
          reason: 'the idle reconcile driven by sessions.changed must drain');
      // History now carries the steer row; with the strip stuck the text shows
      // TWICE. After the fix exactly one instance (the transcript row) remains.
      expect(find.text('db write trigger'), findsOne,
          reason: 'exactly one visible instance: transcript row, not strip+row');
      expect(tester.getRect(find.text('db write trigger')).top,
          lessThan(composerRect(tester).top),
          reason: 'the surviving instance is in the transcript, above composer');
    });

    testWidgets(
        'P4 the client queue must ALSO drain on a lost terminal event',
        (tester) async {
      await open(tester);
      // Queue a follow-up while the turn runs.
      await store.execSlashDispatch('/queue run after this');
      await tester.pump();
      expect(store.queuedPrompts.map((q) => q.text),
          contains('run after this'));

      // Turn ends on the host only; no message.complete reaches this client.
      gw.endTurnOnHostOnly();
      store.resetStatusPollThrottleForTest();
      await store.reconcileActiveTurnStatus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      // Pre-fix the drain lived only in _finishTurn's if(_streaming); the
      // reconcile never drained, so the queued message was stranded.
      expect(store.queuedPrompts, isEmpty,
          reason: 'an idle turn end must drain the client queue even when the '
              'terminal event was lost');
      // The drain sends the follow-up, it does not discard it: the host saw
      // exactly one submit (the drained text) and the next turn is running.
      expect(gw.countOf('prompt.submit'), 1);
      expect(store.streaming, isTrue,
          reason: 'the drained follow-up started the next turn');
    });

    testWidgets(
        'P5 stuck strip + replayed history row = the SAME text shown twice',
        (tester) async {
      await open(tester);
      expect(await store.send('double show'), isTrue);
      await tester.pump();
      // At send time the canonical busy route adds NO optimistic transcript row
      // (it returns before the optimistic add), so the strip is the only trace.
      expect(find.text('double show'), findsOne,
          reason: 'send time shows exactly one instance: the strip band');
      expect(tester.getRect(find.text('double show')).bottom,
          lessThanOrEqualTo(composerRect(tester).top),
          reason: 'the send-time instance is the strip band above the composer');

      // Turn ends on the host; the steer row is now durable in history.
      gw.endTurnOnHostOnly();
      store.resetStatusPollThrottleForTest();
      await store.reconcileActiveTurnStatus();
      await tester.pump();
      // Pull history (allowed now that streaming is false) -> the steer row
      // merges into the transcript while the strip is still stuck.
      gw.emit('sessions.changed', {});
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 60));

      // Pre-fix: transcript row + stuck strip = two visible instances.
      expect(find.text('double show'), findsOne,
          reason: 'after the turn the text must appear exactly once (the '
              'transcript row); a stuck strip doubles it');
      expect(tester.getRect(find.text('double show')).top,
          lessThan(composerRect(tester).top),
          reason: 'the surviving instance is in the transcript, above composer');
    });

    testWidgets(
        'P6 a replayed complete after a NON-reconcile flag repair must drain',
        (tester) async {
      await open(tester);
      expect(await store.send('reconnect repair'), isTrue);
      await tester.pump();
      await store.execSlashDispatch('/queue after the repair');
      await tester.pump();
      expect(store.pendingSteers, isNotEmpty);
      expect(store.queuedPrompts.map((q) => q.text),
          contains('after the repair'));

      // The socket blips: _onState(reconnecting) repairs the optimistic flag
      // with no strip/queue cleanup (a real production repair path that is
      // NOT the idle reconcile). The host turn ends while the socket is down.
      gw.endTurnOnHostOnly();
      gw.emitState(GwConnectionState.reconnecting);
      await tester.pump();
      expect(store.streaming, isFalse);
      expect(store.pendingSteers, isNotEmpty,
          reason: 'the reconnect repair alone does not retire the strip');

      // The replayed terminal event lands AFTER that repair. Pre-fix,
      // _finishTurn's clear/drain sat inside if(_streaming) and skipped,
      // stranding both the strip and the queued follow-up.
      gw.emit('message.complete', {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(store.pendingSteers, isEmpty,
          reason: 'a replayed terminal event must clear the strip even when '
              'another path already repaired the streaming flag');
      expect(store.queuedPrompts, isEmpty,
          reason: 'a replayed terminal event must drain the queue too');
      expect(find.text('Steering the running turn'), findsNothing);
    });

    testWidgets(
        'P7 legacy wildcard steer entries retire on the turn boundary too',
        (tester) async {
      await openLegacyDraft(tester);
      expect(await store.send('start the turn'), isTrue);
      await tester.pump();
      expect(store.streaming, isTrue);
      // The sidecar applies /busy server-side and answers steered. The draft
      // has no stored key yet, so the entry stores the empty wildcard id.
      expect(await store.send('legacy steer'), isTrue);
      await tester.pump();
      expect(store.pendingSteers.map((s) => s.text), contains('legacy steer'),
          reason: 'the wildcard entry is owned by the active draft and visible');

      // Happy-path terminal event while streaming is still true: the clear
      // runs, but pre-fix it matched ids by strict equality, so the wildcard
      // entry ('' != null) survived forever.
      gw.running = false;
      gw.emit('message.complete', {}, sid: 'live-draft');
      await tester.pump();
      expect(store.pendingSteers, isEmpty,
          reason: 'the clear must remove by the ownership predicate so '
              'legacy wildcard entries retire with the turn');
    });
  });

  group('control: the happy path still works (bounds the bug)', () {
    testWidgets('C1 message.complete while streaming drains the strip',
        (tester) async {
      await open(tester);
      expect(await store.send('happy path'), isTrue);
      await tester.pump();
      expect(store.pendingSteers, isNotEmpty);

      gw.running = false;
      gw.emit('message.complete', {});
      await tester.pump();
      expect(store.pendingSteers, isEmpty);
      expect(find.text('Steering the running turn'), findsNothing);
    });
  });
}
