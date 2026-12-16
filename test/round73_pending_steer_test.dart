import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/models/models.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';
import 'package:talaria/src/widgets/pending_steer_strip.dart';

/// Round 73, Task B: an accepted steer is invisible everywhere else.
///
/// Verified: a canonical `session.steer` creates NO admission row and publishes
/// no pending rows (`gateway/session_busy_controls.py` correct(); the authority's
/// `pending_steers` is an in-memory latch). There is no withdraw/cancel/edit verb.
/// The steer is applied mid-turn with no push event and only lands in history as
/// a user row (`display_kind:'steer'`) at the post-turn refresh. So the app must
/// show an ACK-driven, display-only strip that clears at the turn boundary.
///
/// Every assertion here is GEOMETRY (rects relative to the composer field) or
/// store state: presence-in-tree alone proves nothing about what the user sees.
final _cfg = GatewayConfig(url: 'http://localhost:1');

/// A canonical authority that can hold the steer ACK in flight, report a busy
/// mode, and replay the accepted steer as a history row once the turn ends.
class SteerGateway extends GatewayClient {
  SteerGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  bool running = true;
  int generation = 3;
  String busyMode = 'steer';

  /// Gate the correction reply so a test can hold the ACK in flight.
  Completer<Map<String, dynamic>>? controlGate;

  /// Answer the correction as a plain rejection (no delivered receipt): the
  /// app must fall back to the editable queue, not the steer strip.
  bool controlRejected = false;

  /// The gateway does not serve the correction verb.
  bool controlUnsupported = false;

  /// Per-conversation transcripts. An accepted steer is appended to the OWNING
  /// conversation's rows as a user row, exactly as the gateway persists it; a
  /// different conversation must never replay another conversation's steer.
  final Map<String, List<Map<String, dynamic>>> _history = {
    'stored-1': [
      {'role': 'user', 'content': 'hello', 'row_id': 1, 'timestamp': 1.0},
    ],
  };
  String activeStored = 'stored-1';

  List<Map<String, dynamic>> _rowsFor(String stored) =>
      _history.putIfAbsent(stored, () => <Map<String, dynamic>>[]);

  /// Steers accepted mid-turn but not yet replayed into history. They land as
  /// user rows only when the turn ends (see [emit] on message.complete).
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
      if (key == 'busy') return {'key': 'busy', 'value': busyMode};
      return {'key': key, 'value': '1', 'display': 'show'};
    }

    if (method == 'session.steer' || method == 'session.redirect') {
      if (controlUnsupported) throw _unknown(method);
      final gate = controlGate;
      if (gate != null) {
        controlGate = null;
        return gate.future;
      }
      if (controlRejected) {
        return {'status': 'rejected', 'execution_generation': generation};
      }
      // Acceptance: the turn took the steer, but it is NOT in history yet. The
      // gateway persists it and only replays it as a user row at the post-turn
      // refresh, with no live event mid-turn. Hold it until the turn ends.
      _acceptedSteers.putIfAbsent(activeStored, () => <String>[]).add(
          params['text'].toString());
      return {
        'status': method == 'session.steer' ? 'queued' : 'redirected',
        'text': params['text'],
        'execution_generation': generation,
        'authority_epoch': 7,
      };
    }

    if (method == 'prompt.submit') {
      return {
        'status': running ? 'queued' : 'streaming',
        'admission_id': 'adm-1',
      };
    }

    if (method == 'session.resume') {
      activeStored = params['session_id']?.toString() ?? 'stored-1';
      return _snapshot(activeStored);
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
            {'id': 'live-stored-1', 'session_key': 'stored-1', 'status': 'working'}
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

  void emit(String type, Map<String, dynamic> data,
      {String sid = 'live-stored-1'}) {
    if (type == 'message.complete') {
      // The turn ended: the gateway now persists the accepted steers as user
      // history rows, which the post-turn refresh replays.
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

  group('the strip the user actually sees', () {
    testWidgets('(1) absent while the ACK is gated, above the composer once queued',
        (tester) async {
      await open(tester);
      final gate = Completer<Map<String, dynamic>>();
      gw.controlGate = gate;

      final sending = store.send('focus on the parser');
      await tester.pump();
      // The ACK has not landed: nothing may claim the steer is in the turn.
      expect(find.text('focus on the parser'), findsNothing);
      expect(find.text('Steering the running turn'), findsNothing);

      gate.complete({
        'status': 'queued',
        'text': 'focus on the parser',
        'execution_generation': 3,
      });
      await sending;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final stripText = find.text('focus on the parser');
      expect(stripText, findsOne);
      final band = tester.getRect(stripText);
      final composer = composerRect(tester);
      expect(band.bottom, lessThanOrEqualTo(composer.top),
          reason: 'the steer band sits ABOVE the composer field, not over it');
    });

    testWidgets('(2) it is a pending steer, not a queued prompt', (tester) async {
      await open(tester);
      expect(await store.send('steer me'), isTrue);
      await tester.pump();
      expect(store.pendingSteers.map((s) => s.text), contains('steer me'));
      expect(store.queuedPrompts.map((q) => q.text), isNot(contains('steer me')),
          reason: 'an accepted steer is not the editable queue');
    });

    testWidgets('(3) the steer section sits above the queue section',
        (tester) async {
      await open(tester);
      expect(await store.send('steer first'), isTrue);
      await store.execSlashDispatch('/queue and hold this');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final steerHeader = find.text('Steering the running turn');
      final queueHeader = find.text('Queued for the next turn');
      expect(steerHeader, findsOne);
      expect(queueHeader, findsOne);
      expect(tester.getTopLeft(steerHeader).dy,
          lessThan(tester.getTopLeft(queueHeader).dy),
          reason: 'steer band is above the queue band in the composer column');
    });

    testWidgets('(4) the turn boundary clears it; history shows exactly one row',
        (tester) async {
      await open(tester);
      expect(await store.send('land in history'), isTrue);
      await tester.pump();
      expect(find.text('land in history'), findsOne); // the strip

      gw.running = false;
      gw.emit('message.complete', {});
      await tester.pump();
      expect(store.pendingSteers, isEmpty,
          reason: 'the turn ended: the steer is no longer pending');
      expect(find.text('Steering the running turn'), findsNothing);

      // The gateway fires sessions.changed when the steer lands in the DB; the
      // debounced history pull then replays it as the one transcript row.
      gw.emit('sessions.changed', {});
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('land in history'), findsOne,
          reason: 'exactly ONE visible instance: the transcript row, not strip');
      expect(tester.getRect(find.text('land in history')).top,
          lessThan(composerRect(tester).top),
          reason: 'the surviving instance is in the transcript, above composer');
    });

    testWidgets('(5) interrupt mode shares the strip and clears at the boundary',
        (tester) async {
      await open(tester);
      gw.busyMode = 'interrupt';
      await store.refreshBusyInputMode();
      await tester.pump();
      expect(await store.send('redirect the turn'), isTrue);
      await tester.pump();
      expect(gw.countOf('session.redirect'), 1);
      expect(store.pendingSteers.map((s) => s.text), contains('redirect the turn'),
          reason: 'one strip covers both correction verbs');
      expect(find.text('redirect the turn'), findsOne);

      gw.running = false;
      gw.emit('message.complete', {});
      await tester.pump();
      expect(store.pendingSteers, isEmpty);
      expect(find.text('Steering the running turn'), findsNothing);
    });

    testWidgets('(6) a refused steer falls to the queue, never the steer strip',
        (tester) async {
      await open(tester);
      gw.controlRejected = true;
      expect(await store.send('cannot steer'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(store.pendingSteers, isEmpty);
      expect(store.queuedPrompts.map((q) => q.text), contains('cannot steer'));
      expect(find.text('Steering the running turn'), findsNothing);
      final queueText = find.text('cannot steer');
      expect(queueText, findsOne);
      expect(tester.getRect(queueText).bottom,
          lessThanOrEqualTo(composerRect(tester).top),
          reason: 'the fallback is the editable queue band above the composer');
    });

    testWidgets('(7) switching hides it, returning shows it, idle resume drops it',
        (tester) async {
      await open(tester);
      expect(await store.send('belongs to stored-1'), isTrue);
      await tester.pump();
      expect(find.text('belongs to stored-1'), findsOne);

      // Switch away: ownership filter hides the other conversation's steer.
      await store.resumeSession('stored-2');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('belongs to stored-1'), findsNothing);

      // Switch back while the turn still runs: it shows again.
      await store.resumeSession('stored-1');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('belongs to stored-1'), findsOne);

      // A resume that reports the turn idle drops the pending steer.
      gw.running = false;
      await store.resumeSession('stored-1');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(store.pendingSteers, isEmpty);
      expect(find.text('belongs to stored-1'), findsNothing);
    });

    testWidgets('(8) display-only: no action buttons, Send stays hittable',
        (tester) async {
      await open(tester);
      expect(await store.send('no actions here'), isTrue);
      await tester.pump();
      expect(find.text('Steering the running turn'), findsOne,
          reason: 'the strip is actually showing the accepted steer');
      expect(
          find.descendant(
              of: find.byType(PendingSteerStrip),
              matching: find.byType(IconButton)),
          findsNothing,
          reason: 'a steer cannot be withdrawn/edited: zero action controls');
      expect(find.byIcon(Icons.arrow_upward_rounded).hitTestable(), findsOne,
          reason: 'the composer Send button is not covered by the strip');
    });
  });

  group('the model', () {
    test('PendingSteer carries identity, text, owning session and generation',
        () {
      final s = PendingSteer(
          id: 'ps1', text: 'focus', sessionId: 'stored-1', generation: 3);
      expect(s.id, 'ps1');
      expect(s.text, 'focus');
      expect(s.sessionId, 'stored-1');
      expect(s.generation, 3);
    });
  });
}