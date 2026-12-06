import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';
import 'package:talaria/src/widgets/activity_panel.dart';

/// Round 69: a delegated child must survive a conversation switch.
///
/// Reported from the device: start a delegation, the panel shows the child
/// running at the bottom of the conversation; switch to another conversation
/// and come back, and the Delegated section is gone for good.
///
/// Gateway side of every claim here:
///   * a child's lifecycle is relayed onto the PARENT session's sid as
///     `subagent.spawn_requested` / `.start` / `.tool` / `.thinking` /
///     `.complete` (`tui_gateway/tool_progress.py`, `_subagent_payload`), and
///     `write_json` (`tui_gateway/server.py`) routes a session-scoped frame to
///     the ONE transport attached at that moment. A viewer that switched away,
///     or a phone the OS reaped, cannot get those frames back.
///   * the resume snapshot carries the task list (`todo_state`) and nothing
///     else about live work (`tui_gateway/session_registry.py::_attach_todo_state`,
///     `tui_gateway/contracts/canonical_sessions.py::CanonicalSnapshot`) — there
///     is no child list on it.
///   * the host's own roster is the read that fixes that: `subagent.list`
///     (`tui_gateway/methods_subagents.py`, declared `SessionParams` ->
///     `SubagentListResult`) answers `subagents` (live children owned by this
///     session, projected through `_SUBAGENT_SNAPSHOT_FIELDS`) plus
///     `delegations`, the durable rows for FAILED async tasks
///     (`tools/async_delegation.py::failed_delegations_for_session`), which the
///     live roster forgets entirely.
///   * the Hermes desktop does the same thing rather than trusting the relay:
///     `ui-tui/src/app/useMainApp.ts` polls `subagent.list` alongside
///     `process.list` and gates the answer on the sid it asked about
///     (`ui-tui/src/app/agentRoster.ts::applyAgentSnapshot`).

final _cfg = GatewayConfig(url: 'http://localhost:1');

class DelegationGateway extends GatewayClient {
  DelegationGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _requests = StreamController<ServerRequest>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  /// What `subagent.list` answers for any conversation. Null = the host has no
  /// such verb (`-32601`, `tui_gateway/rpc_dispatch.py`).
  List<Map<String, dynamic>>? subagentRows = const <Map<String, dynamic>>[];

  /// `delegations` rows in the same reply (`SubagentListResult.delegations`).
  List<Map<String, dynamic>> delegations = const <Map<String, dynamic>>[];

  /// Per-live-sid answers that win over [subagentRows], so a test can tell
  /// whether a read asked about the conversation on screen or the last one.
  Map<String, List<Map<String, dynamic>>> subagentRowsBySid = const {};

  /// When true, `subagent.list` answers a reply with NO declared `subagents`
  /// key: a sparse/older answer that teaches nothing.
  bool subagentListSparse = false;

  /// Held `subagent.list` replies, consumed in call order: real in-flight reads
  /// a test can interleave a switch against.
  final List<Completer<void>> subagentHolds = <Completer<void>>[];
  int _holdUsed = 0;

  /// A held `session.resume` reply, so a test can look at the store while a
  /// conversation is genuinely mid-load.
  Completer<void>? resumeHold;

  GwConnectionState _state = GwConnectionState.open;

  @override
  GwConnectionState get state => _state;

  void changeState(GwConnectionState s) {
    _state = s;
    _stateCtl.add(s);
  }

  @override
  Stream<GatewayEvent> get events => pushed.stream;
  @override
  Stream<ServerRequest> get serverRequests => _requests.stream;
  @override
  Stream<GwConnectionState> get stateChanges => _stateCtl.stream;

  @override
  Future<void> connect({bool isReconnect = false}) async {
    _stateCtl.add(GwConnectionState.open);
  }

  Map<String, dynamic> _snapshot(String liveId, String storedId) => {
        'session_id': liveId,
        'stored_session_id': storedId,
        'subscription_id': 'sub-1',
        'authority_epoch': 3,
        'revision': 0,
        'execution_generation': 41,
        'replay_epoch': 1,
        'last_sequence': 7,
        'messages': const <Map<String, dynamic>>[],
        'message_count': 0,
        'running': false,
        'pending': const <Object>[],
        'info': {'model': 'test-model', 'yolo': false},
      };

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {},
      int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));
    switch (method) {
      case 'session.list':
      case 'session.active_list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.create':
        return _snapshot('live-3', 'stored-3');
      case 'session.resume':
        final hold = resumeHold;
        if (hold != null) await hold.future;
        final stored = (params['session_id'] ?? '').toString();
        return _snapshot(stored == 'stored-2' ? 'live-2' : 'live-1', stored);
      case 'config.set':
        return const {'value': ''};
      case 'config.get':
        return const {'value': '1', 'display': 'show'};
      case 'subagent.list':
        if (subagentListSparse) return const <String, dynamic>{};
        if (_holdUsed < subagentHolds.length) {
          await subagentHolds[_holdUsed++].future;
        }
        final asked = (params['session_id'] ?? '').toString();
        final rows = subagentRowsBySid[asked] ?? subagentRows;
        if (rows == null) {
          throw GatewayError('unknown method subagent.list',
              code: -32601, method: 'subagent.list');
        }
        return {
          'subagents': rows,
          'delegations': delegations,
        };
      case 'prompt.submit':
        return const {'status': 'accepted'};
      default:
        return const <String, dynamic>{};
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DelegationGateway gw;
  late ChatStore store;
  final created = <ChatStore>[];

  void emit(String type, Map<String, dynamic> data, {String? sid}) =>
      gw.pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  void emitLive(String type, Map<String, dynamic> data) =>
      emit(type, data, sid: store.activeSessionId);

  Future<void> boot(
      {List<Map<String, dynamic>>? subagentRows,
      bool refuseVerb = false,
      bool sparse = false,
      bool withSettle = true,
      Duration? pollInterval}) async {
    SharedPreferences.setMockInitialValues({});
    gw = DelegationGateway();
    if (subagentRows != null) gw.subagentRows = subagentRows;
    // `subagentRows: null` cannot be passed through a nullable parameter, so the
    // refusal is its own flag: the host answers `-32601` (`rpc_dispatch.py`).
    if (refuseVerb) gw.subagentRows = null;
    gw.subagentListSparse = sparse;
    store = ChatStore(config: _cfg, client: gw);
    if (pollInterval != null) store.subagentPollInterval = pollInterval;
    created.add(store);
    await store.connect();
    // Let the attach-time reads land, like a real open conversation does. A
    // testWidgets zone runs on the fake clock, where a real `Future.delayed`
    // never completes, so the widget test asks for no settle (its emits are on a
    // sync broadcast controller and land immediately).
    if (withSettle) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async => boot());

  /// Every store made here is torn down, so a poll left armed cannot hold the
  /// isolate open past the last expectation.
  tearDown(() {
    for (final s in created) {
      if (!s.isDisposed) s.dispose();
    }
    created.clear();
  });

  group('subagent.list: the panel asks the host, like the desktop does', () {
    test('opening a conversation asks the host for its children, by LIVE sid',
        () async {
      await store.resumeSession('stored-1');
      final asked = gw.calls
          .where((c) => c.$1 == 'subagent.list')
          .map((c) => (c.$2['session_id'] ?? '').toString())
          .toList();
      expect(asked, contains('live-1'),
          reason: 'the child roster is not on the resume snapshot, so a viewer '
              'that only replays events is blind after a switch');
      expect(asked.any((s) => s.startsWith('stored')), isFalse,
          reason: 'the verb is session-scoped on the RUNTIME sid '
              '(`_current_session_steer_authority`); the stored key 4001s');
    });

    test('a child that kept running while the user was away is back on screen',
        () async {
      // The reported bug, end to end: A has a child running; go to B; come back.
      gw.subagentRowsBySid = {
        'live-1': [
          {
            'subagent_id': 'child-7',
            'goal': 'Audit the failing suite',
            'status': 'running',
            'tool_count': 4,
            'last_tool': 'terminal',
            'model': 'test-child-model',
            'started_at': 1764900000.0,
          }
        ],
        'live-2': const <Map<String, dynamic>>[],
      };
      await store.resumeSession('stored-1');
      expect(store.subagents.map((s) => s.id), contains('child-7'),
          reason: 'opening A shows its child');
      await store.resumeSession('stored-2');
      expect(store.subagents, isEmpty,
          reason: 'B has none, and A\'s must not follow the user across');
      await store.resumeSession('stored-1');
      final row = store.subagents.firstWhere((s) => s.id == 'child-7');
      expect(row.goal, 'Audit the failing suite');
      expect(row.running, isTrue,
          reason: 'the host still lists it as running');
      expect(row.toolCount, 4);
      expect(row.toolName, 'terminal');
      expect(row.model, 'test-child-model');
    });

    test('the row is rebuilt from the host answer alone, with no live event',
        () async {
      // A phone that was closed overnight never received the relay frames; the
      // host answer is the only source, so every field has to come from it.
      await boot(subagentRows: const [
        {
          'subagent_id': 'child-cold',
          'goal': 'Read the linked thread',
          'status': 'running',
          'depth': 1,
          'started_at': 1764900000.0,
        }
      ]);
      final row = store.subagents.firstWhere((s) => s.id == 'child-cold');
      expect(row.goal, 'Read the linked thread');
      expect(row.running, isTrue);
      expect(row.startedAt.millisecondsSinceEpoch, 1764900000 * 1000,
          reason: 'started_at is Unix SECONDS on the wire (SubagentSnapshot)');
    });

    test('an answer for a conversation the user left paints nothing',
        () async {
      gw.subagentRows = const [
        {'subagent_id': 'child-a', 'goal': 'A child', 'status': 'running'}
      ];
      gw.subagentRowsBySid = {'live-2': const <Map<String, dynamic>>[]};
      gw.subagentHolds.add(Completer<void>());
      final held = store.refreshSessionSubagents(); // A's read, in flight
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await store.resumeSession('stored-2'); // the user leaves mid-read
      gw.subagentHolds[0].complete(); // A's answer arrives late
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.subagents, isEmpty,
          reason: 'A\'s child must not paint under B\'s title');
      expect(store.subagentsDiagnostics, contains('0 running of 0 listed'),
          reason: 'the conversation on screen speaks for itself');
    });

    test('one child is one row whether it arrived by event or by list',
        () async {
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      emitLive('subagent.start', {
        'subagent_id': 'child-9',
        'goal': 'Check the release notes',
        'status': 'running',
      });
      gw.subagentRows = const [
        {
          'subagent_id': 'child-9',
          'goal': 'Check the release notes',
          'status': 'running',
          'tool_count': 3,
          'last_tool': 'web_search',
        }
      ];
      await store.refreshSessionSubagents();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final rows = store.subagents.where((s) => s.id == 'child-9').toList();
      expect(rows.length, 1,
          reason: 'the relay and the roster name the same child (`subagent_id`)');
      expect(rows.single.toolCount, 3,
          reason: 'the host row adds the tool count the event never carried');
      expect(rows.single.toolName, 'web_search');
    });

    test('a live row the host stopped listing stops claiming to run, without '
        'claiming a completion', () async {
      // The live roster forgets a child once it ends, and the terminal frame
      // went to whoever was attached then. "The host no longer tracks it" is
      // evidence the work is over; it is NOT evidence the child succeeded.
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      emitLive('subagent.start', {
        'subagent_id': 'child-gone',
        'goal': 'Tidy the changelog',
        'status': 'running',
      });
      gw.subagentRows = const <Map<String, dynamic>>[];
      await store.refreshSessionSubagents();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final row = store.subagents.firstWhere((s) => s.id == 'child-gone');
      expect(row.running, isFalse,
          reason: 'a spinner the host contradicts is a lie');
      expect(row.settled, isFalse,
          reason: 'nothing said it completed, so it must not wear a check');
      expect(row.outcomeKnown, isFalse);
      expect(row.note, isNotEmpty);
    });

    test('a child that spoke during the read window is not settled by that '
        'answer', () async {
      // The reply describes the moment the read BEGAN. A frame that arrived
      // after it is newer evidence about a live child.
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      gw.subagentHolds.add(Completer<void>());
      final held = store.refreshSessionSubagents();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      emitLive('subagent.tool', {
        'subagent_id': 'child-late',
        'goal': 'Still working',
        'status': 'running',
        'tool_name': 'read_file',
      });
      gw.subagentHolds[0].complete();
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final row = store.subagents.firstWhere((s) => s.id == 'child-late');
      expect(row.running, isTrue,
          reason: 'the answer began before the child last spoke, so it cannot '
              'describe it');
    });

    test('a host with no such verb keeps the event row and says so', () async {
      await boot(refuseVerb: true);
      emitLive('subagent.start', {
        'subagent_id': 'child-x',
        'goal': 'Live relay only',
        'status': 'running',
      });
      expect(store.subagents.map((s) => s.id), contains('child-x'),
          reason: 'a missing verb is not evidence that the work stopped');
      expect(store.subagentsDiagnostics, contains('unsupported'));
      final at = gw.countOf('subagent.list');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(gw.countOf('subagent.list'), at,
          reason: 'a refused verb gets no further automatic asks');
    });

    test('a reply without the declared subagents key teaches nothing',
        () async {
      await boot(subagentRows: const <Map<String, dynamic>>[], sparse: true);
      emitLive('subagent.start', {
        'subagent_id': 'child-keep',
        'goal': 'Keep me',
        'status': 'running',
      });
      await store.refreshSessionSubagents();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.subagents.map((s) => s.id), contains('child-keep'),
          reason: 'a sparse answer is not a statement that nothing is running');
      expect(store.subagentsDiagnostics, contains('not answered'));
    });

    test('a failed delegation comes back from the durable store', () async {
      // The live roster forgets an ended child; `delegations` is the durable
      // read of the ones that failed (`tools/async_delegation.py`), so a child
      // that died while this app was away still shows up, as a failure.
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      gw.delegations = const [
        {
          'delegation_id': 'dlg-1',
          'task_index': 1,
          'status': 'failed',
          'goal': 'Summarise the incident thread',
          'error': 'child timed out',
        }
      ];
      await store.refreshSessionSubagents();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final row = store.subagents.firstWhere((s) => s.id == 'dlg-1-1');
      expect(row.failed, isTrue);
      expect(row.running, isFalse);
      expect(row.goal, 'Summarise the incident thread');
      expect(row.summary, contains('child timed out'),
          reason: 'the row has to say why it failed, not just that it did');
    });

    test('the re-ask runs while a child is running and stops when it settles',
        () async {
      await boot(
          pollInterval: const Duration(milliseconds: 60),
          subagentRows: const [
            {'subagent_id': 'child-run', 'goal': 'Long child', 'status': 'running'}
          ]);
      final at = gw.countOf('subagent.list');
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(gw.countOf('subagent.list'), greaterThan(at),
          reason: 'the host says this child is running; the panel must be able '
              'to learn when it stops');
      gw.subagentRows = const [
        {'subagent_id': 'child-run', 'goal': 'Long child', 'status': 'completed'}
      ];
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(store.subagents.firstWhere((s) => s.id == 'child-run').settled,
          isTrue);
      final settled = gw.countOf('subagent.list');
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(gw.countOf('subagent.list'), settled,
          reason: 'nothing is running, so nothing is being asked about');
    });

    test('the turn ending re-asks the host', () async {
      // An async delegation child keeps running past its parent's turn, so the
      // turn boundary is a hydration point whatever the roster said before.
      await boot(
          pollInterval: const Duration(seconds: 30),
          subagentRows: const <Map<String, dynamic>>[]);
      emitLive('message.start', {});
      gw.subagentRows = const [
        {'subagent_id': 'child-async', 'goal': 'Async child', 'status': 'running'}
      ];
      final at = gw.countOf('subagent.list');
      emitLive('message.complete', {'text': 'turn over'});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(gw.countOf('subagent.list'), greaterThan(at),
          reason: 'the turn end is a real hydration point whatever the roster '
              'said earlier in the turn');
      expect(store.subagents.map((s) => s.id), contains('child-async'));
    });

    test('a connection that cannot answer stops being asked', () async {
      await boot(
          pollInterval: const Duration(milliseconds: 60),
          subagentRows: const [
            {'subagent_id': 'child-net', 'goal': 'Net child', 'status': 'running'}
          ]);
      final at = gw.countOf('subagent.list');
      gw.changeState(GwConnectionState.reconnecting);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(gw.countOf('subagent.list'), at,
          reason: 'no read while the socket cannot answer');
      gw.changeState(GwConnectionState.open);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(gw.countOf('subagent.list'), greaterThan(at),
          reason: 'the host still lists a running child, so the watch resumes');
      gw.subagentRows = const [
        {'subagent_id': 'child-net', 'goal': 'Net child', 'status': 'completed'}
      ];
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(store.subagents.firstWhere((s) => s.id == 'child-net').settled,
          isTrue);
      store.dispose(); // nothing may still be scheduled behind a disposed store
    });

    testWidgets('the panel draws no spinner and no check for a child nobody '
        'reported an outcome for', (tester) async {
      // The glyph is the claim: a child the host stopped tracking without ever
      // publishing a terminal status has an unknown outcome.
      await boot(subagentRows: const <Map<String, dynamic>>[],
          withSettle: false);
      emitLive('subagent.start', {
        'subagent_id': 'child-quiet',
        'goal': 'Quieted child',
        'status': 'running',
      });
      gw.subagentRows = const <Map<String, dynamic>>[];
      await store.refreshSessionSubagents();
      await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: ActivityPanel(store: store))));
      expect(find.text('1 delegated task'), findsOne);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byIcon(Icons.check_circle), findsNothing,
          reason: 'losing the source is not the same as finishing');
      expect(find.byIcon(Icons.radio_button_unchecked), findsOne);
      store.dispose(); // a settle still being confirmed owns a timer
    });
  });
}
