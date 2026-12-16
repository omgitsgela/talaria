import 'dart:async';

// fake_async ships transitively with flutter_test; imported directly for the
// bounded-reconcile timer test without adding a pubspec dependency.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';
import 'package:talaria/src/widgets/activity_panel.dart';

/// Live work that never becomes a transcript row: the task list, delegated
/// subagents, side agents and agent-owned processes, plus the session flag that
/// makes reasoning stream while you watch instead of arriving at the end.
///
/// Gateway side of every claim here:
///   * `tui_gateway/tool_progress.py` publishes `todo.updated` with the WHOLE
///     normalized list (`_normalize_todo_state`) and relays a child's lifecycle
///     onto the PARENT's sid (`_subagent_payload`).
///   * `gateway/session_tui_side.py` answers a /background or /btw side agent
///     ONLY as `background.complete` / `btw.complete`; it never becomes history.
///   * `tui_gateway/session_notifications.py` emits `agent.terminal.output` and
///     `terminal.close` for a process the agent started.
///   * `tui_gateway/session_registry.py::_attach_todo_state` puts the task list
///     on the resume/live snapshot - it is not inside `messages`.
///   * `gateway/local_viewer_events.py` installs the reasoning sink per turn
///     from `show_reasoning(turn)`, and `show_reasoning_config` answers the
///     value the session actually holds.
final _cfg = GatewayConfig(url: 'http://localhost:1');

class ActivityGateway extends GatewayClient {
  ActivityGateway({this.reasoningEcho}) : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final requestsIn = StreamController<ServerRequest>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  /// What `config.set show_reasoning` answers. Null echoes the requested value
  /// (a write that landed). A fixed string simulates a gateway that holds a
  /// different value for the session it resolved.
  final  String? reasoningEcho;

  /// What `config.get show_reasoning` reports the session holds.
  String flagReadValue = '1';

  /// Extra keys merged into every resume/create snapshot.
  Map<String, dynamic> snapshotExtra = const {};

  /// What `prompt.submit` answers for a send. The gateway answers `queued` /
  /// `steered` / `redirected` when a turn is already running
  /// (`busy_input_mode`), which is a different turn boundary from a fresh
  /// `streaming` admission, so the tests have to be able to ask for each.
  String busySubmitStatus = 'accepted';

  /// The `display` word on `config.get reasoning` — the trace-visibility mirror
  /// that a model-config read can move WITHOUT writing the session flag.
  String reasoningDisplayWord = 'show';

  /// When set, `config.set` does not answer until this completes: a real
  /// in-flight request the test can interleave against.
  Completer<void>? holdFlagEcho;

  /// What `process.list` answers. Null = the host has no such verb (`-32601`,
  /// `tui_gateway/rpc_dispatch.py`); a list is the host's own report of the
  /// processes this conversation owns (`tui_gateway/methods_tools.py` ->
  /// `_session_processes`, scoped to the caller's live session).
  List<Map<String, dynamic>>? processRows;

  /// Per-live-sid answers that win over [processRows], so a test can tell
  /// whether a read asked about the conversation on screen or the last one.
  Map<String, List<Map<String, dynamic>>> processRowsBySid = const {};

  /// When true, `process.list` answers a reply WITHOUT the declared
  /// `processes` key — a sparse/older answer that teaches nothing.
  bool processListSparse = false;

  /// Per-live-sid transient failures, so a test can make the read for ONE
  /// conversation fail while another conversation's reads answer normally.
  Map<String, int> processListFailForSid = <String, int>{};

  /// When > 0, the next that many reads fail the way a transport blip does (a
  /// timeout), which is NOT a statement about the verb or the process.
  int processListTransientFailures = 0;

  /// A held `session.resume` reply, so a test can inspect the store while a
  /// conversation is genuinely mid-load rather than guessing at a timing window.
  Completer<void>? resumeHold;

  /// Held `process.list` replies, consumed in call order: real in-flight reads
  /// a test can interleave switches and events against.
  final List<Completer<void>> processListHolds = <Completer<void>>[];
  int processListHoldUsed = 0;

  /// What `slash.exec {command: 'goal status'}` answers. Null = empty output
  /// (no goal line), which the store reads as "unchanged". A goal line sets the
  /// bar; the legacy text path stays the fallback for older gateways.
  String? goalStatusOutput;

  /// Per-live-sid goal-status answers that win over [goalStatusOutput], so a
  /// test can tell whether a read asked about the conversation on screen.
  Map<String, String> goalStatusBySid = const {};

  /// Held `slash.exec goal status` replies, consumed in call order: real
  /// in-flight goal reads a test can interleave switches and events against.
  final List<Completer<void>> goalStatusHolds = <Completer<void>>[];
  int goalStatusHoldUsed = 0;

  GwConnectionState _state = GwConnectionState.open;

  @override
  GwConnectionState get state => _state;

  /// Move the fake's connection state and announce it the way the real client
  /// does, so lifecycle behaviour (what may keep a timer alive) is testable.
  void changeState(GwConnectionState s) {
    _state = s;
    _stateCtl.add(s);
  }
  @override
  Stream<GatewayEvent> get events => pushed.stream;
  @override
  Stream<ServerRequest> get serverRequests => requestsIn.stream;
  @override
  Stream<GwConnectionState> get stateChanges => _stateCtl.stream;

  @override
  Future<void> connect({bool isReconnect = false}) async {
    _stateCtl.add(GwConnectionState.open);
  }

  Map<String, dynamic> _snapshot(String liveId) => {
        'session_id': liveId,
        'stored_session_id': 'stored-1',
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
        ...snapshotExtra,
      };

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  int indexOfMethod(String method) =>
      calls.indexWhere((c) => c.$1 == method);

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {},
      int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));
    switch (method) {
      case 'session.list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.create':
        // A create attaches a NEW runtime: a live sid this app has never held,
        // under a new stored conversation. Sharing this case with resume handed
        // back the CURRENT session's id, which made every assertion about a
        // conversation started in the app vacuous.
        final createHold = resumeHold;
        if (createHold != null) await createHold.future;
        return {..._snapshot('live-3'), 'stored_session_id': 'stored-3'};
      case 'session.resume':
        final hold = resumeHold;
        if (hold != null) await hold.future;
        return _snapshot(params['session_id']?.toString() == 'stored-2'
            ? 'live-2'
            : 'live-1');
      case 'session.active_list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'config.set':
        if (params['key'] == 'show_reasoning') {
          final hold = holdFlagEcho;
          if (hold != null) await hold.future;
          return {
            'value': reasoningEcho ?? (params['value'] ?? '').toString(),
            'scope': 'session',
          };
        }
        return const {'value': ''};
      case 'config.get':
        if (params['key'] == 'reasoning') {
          return {'value': 'medium', 'display': reasoningDisplayWord};
        }
        return {'value': flagReadValue, 'scope': 'session'};
      case 'process.list':
        if (processListSparse) return const <String, dynamic>{};
        if (processListHoldUsed < processListHolds.length) {
          await processListHolds[processListHoldUsed++].future;
        }
        final asked = (params['session_id'] ?? '').toString();
        if ((processListFailForSid[asked] ?? 0) > 0) {
          processListFailForSid[asked] = processListFailForSid[asked]! - 1;
          throw GatewayError('request timed out',
              code: -32000, method: 'process.list');
        }
        if (processListTransientFailures > 0) {
          processListTransientFailures--;
          throw GatewayError('request timed out',
              code: -32000, method: 'process.list');
        }
        final rows = processRowsBySid[asked] ?? processRows;
        if (rows == null) {
          throw GatewayError('unknown method process.list',
              code: -32601, method: 'process.list');
        }
        return {'processes': rows};
      case 'slash.exec':
        if ((params['command'] ?? '').toString() == 'goal status') {
          if (goalStatusHoldUsed < goalStatusHolds.length) {
            await goalStatusHolds[goalStatusHoldUsed++].future;
          }
          final asked = (params['session_id'] ?? '').toString();
          final out = goalStatusBySid[asked] ?? goalStatusOutput ?? '';
          return {'output': out};
        }
        return const <String, dynamic>{};
      case 'prompt.submit':
        return {'status': busySubmitStatus};
      default:
        return const <String, dynamic>{};
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ActivityGateway gw;
  late ChatStore store;
  final created = <ChatStore>[];

  void emit(String type, Map<String, dynamic> data, {String? sid}) =>
      gw.pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  /// Events for the conversation under test arrive on its live sid; the store
  /// gates the transcript and the activity state on that match.
  void emitLive(String type, Map<String, dynamic> data) =>
      emit(type, data, sid: store.activeSessionId);

  /// `calls` is deliberately NOT cleared: the connect-time writes (the
  /// show_reasoning flag, the create/resume snapshot) are part of what these
  /// tests assert. Tests that care about a send's call ORDER clear explicitly.
  Future<void> boot(
      {String? reasoningEcho,
      Map<String, dynamic> snapshotExtra = const {},
      List<Map<String, dynamic>>? processRows,
      bool processListSparse = false,
      Duration? pollInterval,
      Duration? discoveryInterval,
      String? goalStatusOutput}) async {
    SharedPreferences.setMockInitialValues({});
    gw = ActivityGateway(reasoningEcho: reasoningEcho);
    gw.snapshotExtra = snapshotExtra;
    gw.processRows = processRows;
    gw.processListSparse = processListSparse;
    gw.goalStatusOutput = goalStatusOutput;
    store = ChatStore(config: _cfg, client: gw);
    if (pollInterval != null) store.processPollInterval = pollInterval;
    if (discoveryInterval != null) {
      store.processDiscoveryInterval = discoveryInterval;
    }
    created.add(store);
    await store.connect();
  }

  setUp(() async => boot());

  // A process the host reports as running arms a periodic re-ask. A test that
  // leaves it armed keeps the isolate alive after its last expectation, which
  // shows up as the suite hanging on shutdown rather than as a failure. Every
  // store this group makes is torn down here unless the test already did it.
  tearDown(() {
    for (final s in created) {
      if (!s.isDisposed) s.dispose();
    }
    created.clear();
  });

  // ── The task list ────────────────────────────────────────────────────

  group('todo.updated (tool_progress._normalize_todo_state)', () {
    test('a snapshot lands in the conversation, not only in a status line', () {
      emitLive('todo.updated', {
        'revision': 4,
        'todos': [
          {'id': '1', 'content': 'Read the failing test', 'status': 'completed'},
          {'id': '2', 'content': 'Fix the parser', 'status': 'in_progress'},
          {'id': '3', 'content': 'Run the suite', 'status': 'pending'},
        ],
      });
      expect(store.todos.length, 3);
      expect(store.todosSettled, 1);
      expect(store.hasActivity, isTrue);
      expect(store.todos.map((t) => t.status).toList(),
          ['completed', 'in_progress', 'pending']);
    });

    test('the snapshot REPLACES the list; it is not merged', () {
      // The gateway publishes the whole list every time, so a merge would keep
      // rows the host already cancelled.
      emitLive('todo.updated', {
        'revision': 1,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'pending'},
          {'id': '2', 'content': 'B', 'status': 'pending'},
        ],
      });
      emitLive('todo.updated', {
        'revision': 2,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'completed'},
        ],
      });
      expect(store.todos.length, 1);
      expect(store.todosSettled, 1);
    });

    test('an out-of-order replay cannot roll the plan backwards', () {
      // A reconnect replay can redeliver an older snapshot; showing it would
      // un-tick finished work in front of the user.
      emitLive('todo.updated', {
        'revision': 9,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'completed'},
          {'id': '2', 'content': 'B', 'status': 'completed'},
        ],
      });
      emitLive('todo.updated', {
        'revision': 3,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'pending'},
        ],
      });
      expect(store.todos.length, 2);
      expect(store.todosSettled, 2);
    });

    test('a cleared plan does not leave a watermark that hides the next '
        'conversation’s plan', () async {
      // The gateway's real clear is an EMPTY list at a non-zero revision
      // (`_normalize_todo_state` refuses only empty-at-revision-0), so the list
      // can be empty while the watermark sits at N. If the watermark survives
      // the conversation switch, every snapshot of the conversation opened next
      // is rejected until its revision climbs past N.
      emitLive('todo.updated', {
        'revision': 5,
        'todos': [
          {'id': '1', 'content': 'Mine', 'status': 'completed'},
        ],
      });
      emitLive('todo.updated', {'revision': 6, 'todos': const <Object>[]});
      expect(store.todos, isEmpty);
      await store.resumeSession('stored-2');
      expect(store.activeSessionId, 'live-2');
      emitLive('todo.updated', {
        'revision': 2,
        'todos': [
          {'id': '9', 'content': 'The next conversation’s plan', 'status': 'pending'},
        ],
      });
      expect(store.todos.length, 1,
          reason: 'a low revision from a DIFFERENT conversation is not an '
              'out-of-order replay of this one');
    });

    test('a revision-0 replay cannot overwrite a newer plan', () {
      // `_normalize_todo_state` accepts a NON-EMPTY plan at revision 0, and the
      // gateway's own cache keeps a snapshot only when
      // `revision >= cached.revision`. Accepting it here would un-tick finished
      // work in front of the user on a reconnect replay.
      emitLive('todo.updated', {
        'revision': 9,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'completed'},
          {'id': '2', 'content': 'B', 'status': 'completed'},
        ],
      });
      emitLive('todo.updated', {
        'revision': 0,
        'todos': [
          {'id': '1', 'content': 'A', 'status': 'pending'},
        ],
      });
      expect(store.todos.length, 2);
      expect(store.todosSettled, 2);
    });

    test('a plan for ANOTHER conversation does not attach here', () {
      emit('todo.updated', {
        'revision': 2,
        'todos': [
          {'id': '1', 'content': 'someone else’s plan', 'status': 'pending'},
        ],
      }, sid: 'not-this-session');
      expect(store.todos, isEmpty);
    });
  });

  group('the task list survives a reload (session.resume todo_state)', () {
    test('a snapshot carrying todo_state hydrates the plan', () async {
      await boot(snapshotExtra: {
        'todo_state': {
          'revision': 6,
          'todos': [
            {'id': '1', 'content': 'Open item', 'status': 'pending'},
          ],
        },
      });
      expect(store.todos.length, 1,
          reason: 'the plan is NOT part of `messages`; a hydrator that reads '
              'only rows opens a conversation with no plan until the next '
              'todo.updated');
      expect(store.todos.first.content, 'Open item');
    });

    test('switching conversations drops the outgoing plan', () async {
      emitLive('todo.updated', {
        'revision': 4,
        'todos': [
          {'id': '1', 'content': 'Mine', 'status': 'pending'},
        ],
      });
      expect(store.todos.length, 1);
      await store.resumeSession('stored-2');
      expect(store.activeSessionId, 'live-2');
      expect(store.todos, isEmpty,
          reason: 'a plan from the conversation you left is a lie about the '
              'one now on screen');
    });
  });

  // ── Delegated subagents ──────────────────────────────────────────────

  group('subagent.* (tool_progress._subagent_payload, relayed on the parent)',
      () {
    test('start → tool → complete is ONE branch that closes', () {
      emitLive('subagent.start', {
        'subagent_id': 'child-1',
        'goal': 'Audit the merge conflicts',
        'model': 'test-model',
      });
      expect(store.subagents.length, 1);
      expect(store.subagents.first.running, isTrue);
      emitLive('subagent.tool', {
        'subagent_id': 'child-1',
        'tool_name': 'terminal',
        'tool_preview': 'git status',
        'tool_count': 2,
      });
      expect(store.subagents.first.toolName, 'terminal');
      expect(store.subagents.first.toolCount, 2);
      expect(store.subagents.first.running, isTrue);
      emitLive('subagent.complete', {
        'subagent_id': 'child-1',
        'status': 'completed',
        'summary': 'Resolved 4 conflicts.',
        'duration_seconds': 62,
      });
      expect(store.subagents.length, 1,
          reason: 'a completion must not spawn a second card for the same child');
      expect(store.subagents.first.running, isFalse);
      expect(store.subagents.first.summary, 'Resolved 4 conflicts.');
    });

    test('running children sort ahead of finished ones', () {
      emitLive('subagent.complete', {
        'subagent_id': 'child-done',
        'goal': 'Already finished',
        'status': 'completed',
      });
      emitLive('subagent.start', {
        'subagent_id': 'child-live',
        'goal': 'Still working',
      });
      final ordered = store.subagents.map((s) => s.id).toList();
      expect(ordered.first, 'child-live');
      expect(ordered.length, 2);
    });

    test('a gateway that omits identity fields still yields distinct rows', () {
      // Every identity field on this event is optional; a batch of children
      // would otherwise collapse onto one key.
      emitLive('subagent.start', {'task_index': 0, 'goal': 'First'});
      emitLive('subagent.start', {'task_index': 1, 'goal': 'Second'});
      expect(store.subagents.length, 2);
    });

    test('spawn_requested is ACCEPTED, not running', () {
      // `contracts/events.py`: "delegate_task accepted a child goal (before the
      // child starts)". An intent marker must not spin.
      emitLive('subagent.spawn_requested', {
        'subagent_id': 'c-pending',
        'goal': 'Audit the merge conflicts',
      });
      final child = store.subagents.first;
      expect(child.pending, isTrue);
      expect(child.running, isFalse,
          reason: 'motion here claims work the gateway has not started');
      emitLive('subagent.start', {'subagent_id': 'c-pending'});
      expect(store.subagents.first.running, isTrue);
    });

    test('children are keyed by the gateway identity when there is one', () {
      // The live relay always carries `subagent_id` (its own suite asserts it),
      // and `child_session_id` is the fallback. `task_index` is ALWAYS present
      // and defaults to 0, so it must never be the primary key.
      emitLive('subagent.start', {
        'task_index': 0,
        'child_session_id': 'child-a',
        'goal': 'First',
      });
      emitLive('subagent.start', {
        'task_index': 0,
        'child_session_id': 'child-b',
        'goal': 'Second',
      });
      expect(store.subagents.length, 2);
    });

    test('a failed child reads as failed, not as still running', () {
      emitLive('subagent.start', {'subagent_id': 'c', 'goal': 'Doomed'});
      emitLive('subagent.complete', {
        'subagent_id': 'c',
        'status': 'timeout',
        'failure_reason': 'no progress for 120s',
      });
      final child = store.subagents.first;
      expect(child.running, isFalse);
      expect(child.failed, isTrue);
    });
  });

    test('finished children are bounded, not kept for the life of the socket',
        () {
      // A 10-task fan-out per turn over a long connection would otherwise grow
      // the map and the panel without limit.
      for (var i = 0; i < 40; i++) {
        emitLive('subagent.complete', {
          'subagent_id': 'child-$i',
          'goal': 'Task $i',
          'status': 'completed',
        });
      }
      expect(store.subagents.length, lessThanOrEqualTo(24));
      expect(store.subagents.any((s) => s.settled), isTrue,
          reason: 'pruning settles-first; a running child is never evicted');
    });

  // ── Side agents and agent-owned processes ────────────────────────────

  group('background / btw / process events', () {
    test('a /background answer appears as a closed side job', () {
      // `_spawn(... extra=...)` adds `question` for `btw.complete` ONLY
      // (`gateway/session_tui_side.py:224`); a /background answer is
      // `{task_id, text}`. The fake must not invent the field.
      emitLive('background.complete', {
        'task_id': 'bg-9',
        'text': 'Two prompts ran after the turn.',
      });
      expect(store.backgroundTasks.length, 1);
      final job = store.backgroundTasks.first;
      expect(job.kind, 'background');
      expect(job.running, isFalse);
      expect(job.detail, contains('Two prompts ran'));
      expect(store.hasActivity, isTrue);
    });

    test('a /btw answer carries the question it answers', () {
      emitLive('btw.complete', {
        'task_id': 'btw-3',
        'question': 'What landed in the queue?',
        'text': 'Two prompts ran after the turn.',
      });
      final job = store.backgroundTasks.first;
      expect(job.kind, 'btw');
      expect(job.label, contains('queue'));
      expect(job.detail, contains('Two prompts ran'));
    });

    test('a side answer for ANOTHER conversation stays off this panel', () {
      // The notice belongs to whichever conversation asked; the panel row
      // belongs to the one on screen. `chat_store` used to write the row
      // ungated, and the write notifies on its own, so the row landed on
      // whatever conversation the user happened to be reading.
      emit('background.complete', {'task_id': 'b', 'text': 'elsewhere'},
          sid: 'other-session');
      expect(store.backgroundTasks, isEmpty);
    });

    test('a process speaks, then closes: running follows the evidence', () {
      emitLive('agent.terminal.output', {
        'process_id': 'proc-7',
        'chunk': 'compiling 40/212\n',
      });
      final proc = store.backgroundTasks.first;
      expect(proc.kind, 'process');
      expect(proc.running, isTrue,
          reason: 'output is evidence the process is alive');
      emitLive('terminal.close', {'process_id': 'proc-7'});
      final closed = store.backgroundTasks.first;
      expect(closed.running, isFalse,
          reason: 'the app has no further liveness source for it');
      expect(closed.note, contains('tab'),
          reason: 'the executable meaning is "the read-only TAB is dropped, the '
              'process keeps running" (`tui_gateway/session_notifications.py:911`, '
              '`close_terminal_tool` schema). The contract model says "closed", '
              'so a row reading as finished would be a lie in the other '
              'direction');
    });

    test('a process that simply goes quiet stops being shown as alive', () {
      // `tools/process_registry.py` publishes NO exit event: a process that
      // really exits is silent forever. A spinner driven by that silence is
      // motion from a stale intent marker, which the project rules forbid.
      emitLive('message.start', {});
      emitLive('agent.terminal.output', {
        'process_id': 'proc-9',
        'chunk': 'still going\n',
      });
      expect(store.backgroundTasks.first.running, isTrue);
      emitLive('message.complete', {'text': 'turn over'});
      final quiet = store.backgroundTasks.first;
      expect(quiet.running, isFalse);
      expect(quiet.note, isNotEmpty);
    });

    test('process output keeps the tail, not an unbounded log', () {
      for (var i = 0; i < 60; i++) {
        emitLive('agent.terminal.output', {
          'process_id': 'proc-8',
          'chunk': 'line $i of a very chatty build log\n',
        });
      }
      expect(store.backgroundTasks.first.detail.length, lessThanOrEqualTo(240));
      expect(store.backgroundTasks.first.detail, contains('line 59'));
    });

    test('side work for another conversation stays off this one', () {
      emit('agent.terminal.output', {'process_id': 'p', 'chunk': 'x'},
          sid: 'other-session');
      expect(store.backgroundTasks, isEmpty);
    });
  });

  // ── The host's own answer about background processes ───────────────
  //
  // Gateway side: `tui_gateway/methods_tools.py` answers `process.list` for the
  // caller's live session (`live_session=True`); the declared result is
  // `ProcessListResult.processes: list[ProcessEntry]`
  // (`tui_gateway/contracts/tools_commands.py`); `tools/process_registry.py`
  // records an exit (a kill lands as `exit_code: -15`,
  // `completion_reason: "killed"`) and publishes NOTHING when a process begins.
  // An unknown verb is `-32601` (`tui_gateway/rpc_dispatch.py`).
  group('process.list: the panel asks the host, like the desktop does', () {
    test('a process that started while this app was away is there when the '
        'conversation opens', () async {
      // The live frames went to whoever was attached at the time (`write_json`
      // routes a session-scoped event to the ONE transport on that session) and
      // this app attaches through the resume snapshot, not the
      // `session.events.since` ring those frames land in — so asking is the only
      // route to this panel.
      await boot(processRows: [
        {
          'session_id': 'proc_a1b2c3d4e5f6',
          'command':
              'sleep 900; ssh worker.example.invalid systemctl --user is-active emu-watch',
          'status': 'running',
          'uptime_seconds': 420,
          'output_tail': 'packing tree\nunit=active ab=pending',
        }
      ]);
      // Nothing here calls the refresh: opening the conversation has to ask on
      // its own. This only lets the answer land (the pull is unawaited so it
      // can never delay the conversation coming up).
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final row = store.backgroundTasks
          .firstWhere((e) => e.id == 'proc-proc_a1b2c3d4e5f6');
      expect(row.kind, 'process');
      expect(row.running, isTrue,
          reason: 'status is the registry’s own word '
              '(`list_sessions`: "exited" if s.exited else "running")');
      expect(row.label, contains('sleep 900'),
          reason: 'the command is what identifies the work; the generic '
              '"Background process" label was all the live event could give');
      expect(row.detail, 'unit=active ab=pending',
          reason: 'output_tail, last line: the panel is a glance surface');
      expect(
          gw.calls.any((c) =>
              c.$1 == 'process.list' &&
              c.$2['session_id'] == store.activeSessionId),
          isTrue,
          reason: 'the RPC is session-scoped (`live_session=True`), so it must '
              'carry the LIVE sid, not a stored id');
      expect(store.processesDiagnostics, contains('after 1 read'),
          reason: 'the diagnostic line has to show that this app asked. A count '
              'of rows alone could come from one live frame, which is the 1.5.8 '
              'state that looked healthy while the host was never consulted');
    });

    test('a conversation opened later shows the process that started while it '
        'was closed', () async {
      // The other entry point to the same gap: another conversation was attached
      // when the process started, so its live frames went there. Opening this one
      // has to ask — the test never asks on its behalf.
      await boot();
      gw.processRowsBySid = {
        'live-2': [
          {
            'session_id': 'p_late',
            'command':
                'sleep 240; ssh worker.example.invalid systemctl --user is-active emu-watch',
            'status': 'running'
          }
        ]
      };
      await store.resumeSession('stored-2');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_late'),
          reason: 'the resume snapshot carries todo_state but no process list, '
              'so a later-opened conversation is blind unless the app asks');
    });

    test('a process the host reports finished says how it ended', () async {
      await boot(processRows: [
        {
          'session_id': 'p2',
          'command': 'the build',
          'status': 'exited',
          'exit_code': 0,
          'completion_reason': 'exited',
          'output_tail': '212 tests passed',
        }
      ]);
      await store.refreshSessionProcesses();
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p2');
      expect(row.running, isFalse);
      expect(row.failed, isFalse);
      expect(row.note, 'exit 0',
          reason: 'the registry publishes no exit event, so this is the only '
              'honest completion wording available');
      emitLive('terminal.close', {'process_id': 'p2'});
      expect(store.backgroundTasks.firstWhere((e) => e.id == 'proc-p2').note,
          'exit 0',
          reason: 'the registry already said how this ended; a closed read-only '
              'tab cannot overwrite that with a claim of current ownership');
    });

    test('a killed process says so instead of reading as a clean exit',
        () async {
      await boot(processRows: [
        {
          'session_id': 'p3',
          'command': 'the watcher',
          'status': 'exited',
          'exit_code': -15,
          'completion_reason': 'killed',
        }
      ]);
      await store.refreshSessionProcesses();
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p3');
      expect(row.note, 'exit -15 (killed)',
          reason: 'the registry records a kill as -15 / "killed" '
              '(`tools/process_registry.py`)');
      expect(row.failed, isTrue,
          reason: 'a row that reads "killed" must not wear a completion check');
    });

    test('an arbitrary non-zero exit still reads as a failed job', () async {
      await boot(processRows: [
        {'session_id': 'p4', 'command': 'the test', 'status': 'exited',
            'exit_code': 7, 'completion_reason': 'exited'}
      ]);
      await store.refreshSessionProcesses();
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p4');
      expect(row.note, 'exit 7');
      expect(row.failed, isTrue);
    });

    test('one process is one row, whether it arrived by event or by list',
        () async {
      // The live frame keys the process `process_id`; the host's own row keys it
      // `session_id`. Two spellings of one process must not become two rows.
      await boot(processRows: const <Map<String, dynamic>>[]);
      emitLive('agent.terminal.output', {
        'process_id': 'proc_a1b2c3d4e5f6',
        'chunk': 'packing tree\n'
      });
      gw.processRows = [
        {
          'session_id': 'proc_a1b2c3d4e5f6',
          'command': 'sleep 900; ssh worker.example.invalid',
          'status': 'running'
        }
      ];
      await store.refreshSessionProcesses();
      // The attach-time read was still in flight, so this call joined it and was
      // owed a read of its own; let that one land.
      await Future<void>.delayed(const Duration(milliseconds: 10));
final rows = store.backgroundTasks
          .where((e) => e.id == 'proc-proc_a1b2c3d4e5f6')
          .toList();
      expect(rows.length, 1);
      expect(rows.single.label, contains('sleep 900'),
          reason: 'the host’s row adds the command to what the event gave');
    });

    test('the host’s answer is authoritative: unlisted processes go away',
        () async {
      await boot(processRows: const <Map<String, dynamic>>[]);
      emitLive('agent.terminal.output', {'process_id': 'p_old', 'chunk': 'x\n'});
      gw.processRows = const <Map<String, dynamic>>[];
      await store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.where((e) => e.kind == 'process'), isEmpty,
          reason: 'the registry keeps a finished record only briefly, so a row '
              'the host stopped listing is a phantom');
    });

    test('a reply WITHOUT the declared processes key teaches nothing',
        () async {
      // A sparse or older answer must not be read as "nothing is running".
      // Dropping rows on that would erase real work the app was told about.
      await boot(processRows: const <Map<String, dynamic>>[]);
      gw.processListSparse = true;
      emitLive('agent.terminal.output', {'process_id': 'p1', 'chunk': 'x\n'});
      await store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.length, 1);
      expect(store.processesDiagnostics, contains('not answered'),
          reason: 'an answer with no process list leaves the app without a '
              'host report, which is not the same as a host with nothing');
    });

    test('a host with no such verb keeps the event row and says so', () async {
      gw.processRows = null; // the fake answers -32601: no such method
      emitLive('agent.terminal.output', {'process_id': 'p1', 'chunk': 'x\n'});
      await store.refreshSessionProcesses();
      expect(store.backgroundTasks.length, 1,
          reason: 'a missing verb is not evidence that the work stopped');
      expect(store.processesDiagnostics, contains('unsupported'),
          reason: 'Settings must be able to tell "the host has nothing" from '
              '"this app never heard about it"');
    });

    test('a host that stops serving the verb stops being asked', () async {
      // A gateway can lose the verb mid-session (an update, an authority
      // change). The panel keeps the rows it was told about; the re-asking stops.
      await boot(
          pollInterval: const Duration(milliseconds: 40),
          processRows: [
            {'session_id': 'p1', 'command': 'long build', 'status': 'running'}
          ]);
      gw.processRows = null; // the host stops serving it
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(store.processesDiagnostics, contains('unsupported'));
      final at = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(gw.countOf('process.list'), at,
          reason: 'a definitive refusal, not a row that still says running, '
              'decides whether anything keeps asking');
      expect(store.backgroundTasks.firstWhere((e) => e.id == 'proc-p1').running,
          isTrue,
          reason: 'a vanished verb is not evidence the process died');
    });

    test('a read that timed out keeps watching instead of giving up',
        () async {
      await boot(
          pollInterval: const Duration(milliseconds: 40),
          processRows: [
            {'session_id': 'p1', 'command': 'long build', 'status': 'running'}
          ]);
      gw.processListTransientFailures = 1; // one blip, then the host answers
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(store.backgroundTasks.firstWhere((e) => e.id == 'proc-p1').running,
          isTrue,
          reason: 'a timeout says nothing about the process');
      expect(store.processesDiagnostics, contains('listed'),
          reason: 'the next good answer replaces the blip');
      final at = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(gw.countOf('process.list'), greaterThan(at),
          reason: 'one failed read backs the cadence off; it does not end the '
              'watch over a running job');
    });

    test('it keeps asking only while the host says something is running',
        () async {
      await boot(
          pollInterval: const Duration(milliseconds: 40),
          processRows: [
            {'session_id': 'p1', 'command': 'long build', 'status': 'running'}
          ]);
      final before = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), greaterThan(before),
          reason: 'a host-reported running process is worth keeping current');
      gw.processRows = [
        {'session_id': 'p1', 'command': 'long build', 'status': 'exited',
            'exit_code': 0, 'completion_reason': 'exited'}
      ];
      await store.refreshSessionProcesses();
      final settled = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), settled,
          reason: 'a settled conversation must not become background traffic');
    });

    test('a watcher that started silently mid-turn is found while the turn is '
        'still live', () async {
      // The registry publishes nothing when a background process begins, and
      // `sessions.changed` cannot help an empty panel: without a live-turn
      // re-ask, a silent watcher waits until the turn ends.
      await boot(
          pollInterval: const Duration(seconds: 30),
          discoveryInterval: const Duration(milliseconds: 40),
          processRows: const <Map<String, dynamic>>[]);
      final atStart = gw.countOf('process.list');
      emitLive('message.start', {});
      gw.processRows = [
        {
          'session_id': 'p_silent',
          'command': 'sleep 900; ssh worker.example.invalid',
          'status': 'running'
        }
      ];
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), greaterThan(atStart),
          reason: 'a live turn needs discovery, not only the frames it emits');
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_silent'),
          reason: 'found while the user is still watching the turn');
      emitLive('message.complete', {'text': 'turn over'});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final atEnd = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), atEnd,
          reason: 'the turn ending ends the discovery cadence; the host still '
              'reports the watcher, so only the running-row cadence is left');
    });

    test('a host that has never answered this verb is not asked again in the '
        'middle of a turn', () async {
      // Discovery is a question to a host that has proven it tracks processes
      // for this conversation. A reply carrying no `processes` key proves
      // nothing, and holding a timer open through every turn - on a phone, for a
      // verb this host may not even implement - would be a poll on faith. The
      // hydration points that do exist stay: the turn end still asks, asserted
      // below, and that is where this host's row lands.
      await boot(
          processListSparse: true,
          pollInterval: const Duration(seconds: 30),
          discoveryInterval: const Duration(milliseconds: 40));
      final atStart = gw.countOf('process.list');
      expect(atStart, greaterThan(0),
          reason: 'opening the conversation still asked the host');
      emitLive('message.start', {});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), atStart,
          reason: 'a live turn with no host report behind it must not hold a '
              'poll open');
      emitLive('message.complete', {'text': 'turn over'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(gw.countOf('process.list'), greaterThan(atStart),
          reason: 'the turn ending is a real hydration point whatever the host '
              'answers');
    });

    test('a blip on a conversation the user left does not spoil the one on '
        'screen', () async {
      // A's read is in flight while the user switches to B, and A's read then
      // fails the way a transport blip does - and it is A's read that fails, keyed
      // on A's sid, so B's own read answers normally. What this pins is the line
      // the user can read: the conversation on screen is described by its own
      // answer, and a blip from the one that was left behind is not what Settings
      // reports about this one.
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p_a', 'command': 'the watcher', 'status': 'running'},
          ]);
      gw.processRowsBySid = {'live-2': const <Map<String, dynamic>>[]};
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.processesDiagnostics, contains('1 running of 1 listed'));
      gw.processListFailForSid['live-1'] = 1; // ONLY A's read fails
      gw.processListHolds.add(Completer<void>());
      final held = store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await store.resumeSession('stored-2'); // the user leaves mid-read
      gw.processListHolds[0].complete(); // A's read answers - by failing
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.processesDiagnostics, contains('0 running of 0 listed'),
          reason: 'the conversation on screen speaks for itself');
      expect(store.processesDiagnostics, isNot(contains('failure')),
          reason: 'this conversation has not had a read fail; the one that did '
              'is no longer on screen');
      expect(store.backgroundTasks.map((e) => e.id), isNot(contains('proc-p_a')),
          reason: 'and the left conversation\u0027s row does not come along');
    });

    test('the panel belongs to the conversation being left, not to the one '
        'still loading', () async {
      // The switch names the incoming conversation immediately (the loading card
      // resolves its title from the stored id). Until its reply lands, whatever
      // rows are still standing come from the conversation the user left, and
      // they would render under a title they do not belong to.
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p_a', 'command': 'A watcher', 'status': 'running'},
          ]);
      gw.processRowsBySid = {'live-2': const <Map<String, dynamic>>[]};
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_a'));
      gw.resumeHold = Completer<void>(); // the reply is genuinely not in yet
      final opening = store.resumeSession('stored-2');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.loadingSession, isTrue, reason: 'the load is in progress');
      expect(store.backgroundTasks, isEmpty,
          reason: 'another conversation\u0027s command and output line must not '
              'paint under the title of the one being opened');
      gw.resumeHold!.complete();
      await opening;
    });

    test('a row known only from a live frame is still watched', () async {
      // The host's last answer listed nothing, because this app heard about the
      // process from a frame instead. A spinner with nothing scheduled to learn
      // how it ended is the 1.5.8 bug in a new costume.
      await boot(
          pollInterval: const Duration(milliseconds: 60),
          processRows: const <Map<String, dynamic>>[]);
      emitLive('agent.terminal.output',
          {'process_id': 'p_ev', 'chunk': 'working\n'});
      final at = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(gw.countOf('process.list'), greaterThan(at),
          reason: 'the row claims to be running, and the row is the evidence');
    });

    test('a connection that cannot answer stops being asked', () async {
      // Every failed read counts and backs the cadence further out, so a poll
      // firing at a downed transport during a long reconnect episode is a timer
      // that stays alive on the phone for nothing. Coming back has to resume the
      // watch while the evidence still says work is running.
      await boot(
          pollInterval: const Duration(milliseconds: 60),
          processRows: [
            {'session_id': 'p_live', 'command': 'the watcher', 'status': 'running'}
          ]);
      await store.refreshSessionProcesses();
      final at = gw.countOf('process.list');
      gw.changeState(GwConnectionState.reconnecting);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(gw.countOf('process.list'), at,
          reason: 'no read while the socket cannot answer');
      gw.changeState(GwConnectionState.open);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(gw.countOf('process.list'), greaterThan(at),
          reason: 'the host still reports this process running, so the watch '
              'resumes on the socket that came back');
    });

    test('the conversation being opened needs its own read, not the held one',
        () async {
      // A -> B. While A's read is still in flight, opening B must ask about B:
      // joining an in-flight read is keyed to the conversation that asked, and a
      // request for the OLD conversation can never answer for the new one. This
      // is the race the first review flagged, gated at the request level.
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p_a', 'command': 'A watcher', 'status': 'running'},
          ]);
      gw.processRowsBySid = {
        'live-2': [
          {'session_id': 'p_b', 'command': 'B watcher', 'status': 'running'}
        ]
      };
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.processListHolds.add(Completer<void>()); // hold the next read (A's)
      final held = store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = gw.countOf('process.list');
      final opened = store.resumeSession('stored-2');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gw.countOf('process.list'), greaterThan(before),
          reason: 'B must be asked about; joining the read still held for the '
              'conversation the user just left answers nothing for B');
      gw.processListHolds[0].complete();
      await held;
      await opened;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final ids = store.backgroundTasks.map((e) => e.id).toList();
      expect(ids, contains('proc-p_b'));
      expect(ids, isNot(contains('proc-p_a')),
          reason: 'A answer for a conversation the user left never paints '
              'this one');
    });

    test('a row that spoke during a read outlives the answer that began '
        'before it spoke', () async {
      // The answer was already on its way when this app heard from the process,
      // so the answer cannot describe it. A later read - one that began after the
      // row last reported - does remove it, so the row cannot linger forever.
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: const <Map<String, dynamic>>[]);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.processListHolds.add(Completer<void>());
      final held = store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      emitLive('agent.terminal.output',
          {'process_id': 'p_mid', 'chunk': 'spoke once\n'});
      gw.processListHolds[0].complete(); // the answer says: nothing
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_mid'),
          reason: 'the reply began before this row existed; it is not evidence '
              'about it');
      gw.processRows = const <Map<String, dynamic>>[];
      await store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.map((e) => e.id), isNot(contains('proc-p_mid')),
          reason: 'a read that begins after the row last reported IS evidence, '
              'and an unlisted process goes away');
    });

    test('a late output frame cannot turn a process the host says exited back '
        'into a spinner', () async {
      // `tools/process_registry.py` publishes on output and on close: a frame
      // still in flight can arrive after the host reported the exit. The panel
      // would then spin a job the registry says is over, next to a note reading
      // "exit 0".
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {
              'session_id': 'p_x',
              'command': 'the watcher',
              'status': 'exited',
              'exit_code': 0,
              'completion_reason': 'exited'
            }
          ]);
      await store.refreshSessionProcesses();
      final before = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p_x');
      expect(before.running, isFalse);
      emitLive('agent.terminal.output',
          {'process_id': 'p_x', 'chunk': 'late frame\n'});
      final after = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p_x');
      expect(after.running, isFalse,
          reason: 'the host\u0027s own answer says this process exited; a frame '
              'that was already on its way cannot make it live again');
      expect(after.note, 'exit 0');
    });

    test('a side agent that failed reads as failed, not as an answer', () async {
      // The executable handler catches the side agent's exception and publishes
      // the SAME event with the wording 'error: <reason>'
      // (gateway/session_tui_side.py). The payload has no status field
      // (SideAgentCompletePayload: task_id/text/question), so this is the only
      // evidence available - and a row reading 'error: ...' must not wear a check.
      await boot();
      emitLive('btw.complete', {
        'task_id': 't9',
        'question': 'is the unit up?',
        'text': 'error: workspace_unavailable (cwd: /home/user)',
      });
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'side-t9');
      expect(row.running, isFalse);
      expect(row.outcomeKnown, isTrue);
      expect(row.failed, isTrue,
          reason: 'the gateway reported a failure in the same event that '
              'reports success; the wording is the difference');
    });

    test('a silent watcher in the FIRST turn of a chat started in the app is '
        'found while that turn runs', () async {
      // A chat started with "New chat" carries no resume snapshot, and until
      // something answers `process.list` this app has no evidence that the host
      // tracks processes for this runtime at all. Without that answer the
      // discovery cadence has nothing to stand on, and a watcher that never
      // prints stays invisible for the whole first turn. Asserted as behaviour,
      // because which call site asked is not what the user can see.
      await boot(
          processRows: const <Map<String, dynamic>>[],
          pollInterval: const Duration(seconds: 30),
          discoveryInterval: const Duration(milliseconds: 40));
      await store.createSession();
      final sid = store.activeSessionId;
      expect(sid, isNotEmpty);
      gw.processRowsBySid = {
        sid!: [
          {
            'session_id': 'p_first',
            'command': 'sleep 900; ssh worker.example.invalid is-active emu-watch',
            'status': 'running'
          }
        ]
      };
      emitLive('message.start', {});
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_first'),
          reason: 'the first turn of a conversation started here must not be a '
              'blind spot for work the host is running on its behalf');
      emitLive('message.complete', {'text': 'done'});
    });

    test('a request made during a read is owed a read of its own', () async {
      // Joining an in-flight answer is right for the same question and wrong for
      // a newer one: an answer that began before an event cannot describe what
      // that event said.
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p1', 'command': 'long build', 'status': 'running'}
          ]);
      // The attach-time read must have landed first, or it would be the read
      // this test ends up interleaving against.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.processListHolds.add(Completer<void>());
      final first = store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final second = store.refreshSessionProcesses();
      final atHeld = gw.countOf('process.list');
      gw.processListHolds[0].complete();
      await first;
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(gw.countOf('process.list'), greaterThan(atHeld),
          reason: 'the newer request settles with its own answer rather than '
              'being folded into an older read');
    });

    test('an answer for a conversation the user left never paints this one',
        () async {
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'pA', 'command': 'A’s watcher', 'status': 'running'}
          ]);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.processListHolds.add(Completer<void>());
      final held = store.refreshSessionProcesses();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.processRowsBySid = {'live-2': const <Map<String, dynamic>>[]};
      await store.resumeSession('stored-2');
      expect(store.backgroundTasks.where((e) => e.kind == 'process'), isEmpty);
      gw.processListHolds[0].complete(); // A's late answer lands now
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.backgroundTasks.map((e) => e.id), isNot(contains('proc-pA')),
          reason: 'a read for the outgoing conversation must not repaint the '
              'one now on screen');
    });

    test('switching conversations stops asking about the old one', () async {
      await boot(
          pollInterval: const Duration(milliseconds: 40),
          processRows: [
            {'session_id': 'p1', 'command': 'long build', 'status': 'running'}
          ]);
      // B's own answer: this conversation owns nothing.
      gw.processRowsBySid = {'live-2': const <Map<String, dynamic>>[]};
      await store.resumeSession('stored-2');
      expect(store.backgroundTasks, isEmpty,
          reason: 'process rows belong to the conversation that owned them');
      final atSwitch = gw.countOf('process.list');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('process.list'), atSwitch,
          reason: 'the poll dies with the rows it was keeping current');
      expect(
          gw.calls.where((c) => c.$1 == 'process.list').last.$2['session_id'],
          store.activeSessionId,
          reason: 'the last ask must be about the conversation on screen');
    });

    test('a host answer that lists more than this phone renders says how many',
        () async {
      await boot(processRows: [
        for (var i = 0; i < 30; i++)
          {'session_id': 'p$i', 'command': 'job $i', 'status': 'running'}
      ]);
      await store.refreshSessionProcesses();
      expect(store.backgroundTasks.length, lessThanOrEqualTo(24),
          reason: 'a host list is not a licence to grow the panel without end');
      expect(store.processesDiagnostics, contains('+6 not shown'));
    });

    test('a process that ended during the turn reports its exit code when the '
        'turn ends', () async {
      // The registry publishes no exit event, so without asking the turn can
      // only say "this app stopped hearing about it". The host's answer at the
      // turn boundary is what turns that into a real completion.
      await boot(processRows: const <Map<String, dynamic>>[]);
      gw.processRows = [
        {'session_id': 'p9', 'command': 'the build', 'status': 'running'}
      ];
      emitLive('message.start', {});
      emitLive('agent.terminal.output', {'process_id': 'p9', 'chunk': '5/12\n'});
      gw.processRows = [
        {'session_id': 'p9', 'command': 'the build', 'status': 'exited',
            'exit_code': 0, 'completion_reason': 'exited'}
      ];
      emitLive('message.complete', {'text': 'turn over'});
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'proc-p9');
      expect(row.note, 'exit 0',
          reason: 'the host’s answer replaces the app’s own "idle since the '
              'last turn" fallback, not the other way round');
    });

    test('a process the host still reports running at turn end does not freeze '
        'as idle', () async {
      // The turn-end settle is a fallback for a host that never answers. A
      // watcher the registry still lists as running keeps its liveness, which
      // is what the desktop status stack shows too.
      await boot(processRows: const <Map<String, dynamic>>[]);
      gw.processRows = [
        {'session_id': 'pw', 'command': 'watch the run', 'status': 'running'}
      ];
      emitLive('message.start', {});
      emitLive('agent.terminal.output', {'process_id': 'pw', 'chunk': 'tick\n'});
      emitLive('message.complete', {'text': 'turn over'});
      await Future<void>.delayed(const Duration(milliseconds: 25));
      final row = store.backgroundTasks.firstWhere((e) => e.id == 'proc-pw');
      expect(row.running, isTrue);
      expect(row.note, isEmpty,
          reason: 'the host reported it alive, so the stale-liveness note is '
              'no longer true');
    });

    testWidgets('the panel renders a hydrated process, and an exit code',
        (tester) async {
      await boot(processRows: [
        {
          'session_id': 'p1',
          'command': 'sleep 900; ssh worker.example.invalid is-active emu-watch',
          'status': 'exited',
          'exit_code': 0,
          'completion_reason': 'exited',
          'output_tail': 'unit=active',
        }
      ]);
      await store.refreshSessionProcesses();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ActivityPanel(store: store)),
      ));
      expect(find.textContaining('sleep 900'), findsOneWidget);
      expect(find.textContaining('unit=active'), findsOneWidget);
      expect(find.textContaining('exit 0'), findsOneWidget);
      store.dispose();
    });

    testWidgets('the glyph follows the evidence: a bad exit, a clean exit, or '
        'nobody having said how it ended', (tester) async {
      // Three rows whose only difference is what the host could say about their
      // end. The panel must not draw the same glyph for all three.
      await boot(processRows: [
        {'session_id': 'k', 'command': 'the watcher', 'status': 'exited',
            'exit_code': -15, 'completion_reason': 'killed'},
        {'session_id': 'c', 'command': 'the build', 'status': 'exited',
            'exit_code': 0, 'completion_reason': 'exited'},
        {'session_id': 'e', 'command': 'the server', 'status': 'exited'},
      ]);
      await store.refreshSessionProcesses();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ActivityPanel(store: store)),
      ));
      expect(find.byIcon(Icons.error), findsOneWidget,
          reason: 'the row reading "exit -15 (killed)" cannot wear a check');
      expect(find.byIcon(Icons.check_circle), findsOneWidget,
          reason: 'a recorded exit 0 is a completion');
      expect(find.byIcon(Icons.radio_button_unchecked), findsOneWidget,
          reason: '"exited" with no exit code says this job stopped, not that '
              'it ended well');
      expect(find.byType(CircularProgressIndicator), findsNothing,
          reason: 'none of these is running');
      store.dispose();
    });

    testWidgets('a failed side question is drawn as failed, not answered',
        (tester) async {
      await boot();
      emitLive('background.complete', {
        'task_id': 't1',
        'question': 'check the unit',
        'text': 'error: workspace_unavailable (cwd: /home/user)',
      });
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ActivityPanel(store: store)),
      ));
      expect(find.textContaining('check the unit'), findsOneWidget);
      expect(find.byIcon(Icons.error), findsOneWidget,
          reason: 'the gateway publishes a failed side agent in the same event '
              'shape as a successful one; a check would claim a result it never '
              'got');
      expect(find.byIcon(Icons.check_circle), findsNothing);
      store.dispose();
    });
  });

  // ── Live reasoning: the flag must be confirmed on the running runtime ──

  group('show_reasoning is session-RUNTIME state, wired per turn', () {
    test('attach writes the flag and the gateway echo confirms it', () {
      expect(gw.calls.any((c) =>
          c.$1 == 'config.set' &&
          c.$2['key'] == 'show_reasoning' &&
          c.$2['value'] == '1'), isTrue);
      expect(store.reasoningFlagConfirmed, isTrue,
          reason: 'the gateway answered with the value it now holds; a write '
              'nobody confirmed is exactly how a turn ends up with no sink');
    });

    test('a conversation started in the app mirrors the flag on its runtime',
        () async {
      // `createSession` attaches a NEW runtime whose show_reasoning was never
      // written. The gateway's launch default for a WebSocket session is OFF
      // (gateway/local_viewer_events._CONFIG_DEFAULT_SOURCES), so a chat
      // started with "New chat" streamed nothing at all until its rows landed.
      await store.createSession();
      final sid = store.activeSessionId;
      expect(sid, isNotEmpty);
      final writes = gw.calls
          .where((c) =>
              c.$1 == 'config.set' && c.$2['key'] == 'show_reasoning')
          .toList();
      expect(writes.map((c) => c.$2['session_id']), contains(sid),
          reason: 'the flag is session-RUNTIME state: the runtime this '
              'conversation now runs on has to be named');
      expect(store.reasoningFlagConfirmed, isTrue);
    });

    test('switching to a stored conversation mirrors the flag on what it resumed',
        () async {
      await store.resumeSession('stored-2');
      expect(store.activeSessionId, 'live-2');
      final writes = gw.calls
          .where((c) =>
              c.$1 == 'config.set' && c.$2['key'] == 'show_reasoning')
          .toList();
      expect(writes.map((c) => c.$2['session_id']), contains('live-2'),
          reason: 'a resumed runtime inherits nothing from the one you left');
      expect(store.reasoningFlagConfirmed, isTrue);
    });

    test('a refused echo clears the confirmation and the next send re-asserts '
        'the flag BEFORE submitting the prompt', () async {
      await boot(reasoningEcho: '0');
      expect(store.reasoningFlagConfirmed, isFalse);
      final connectWrites = gw.countOf('config.set');
      expect(connectWrites, greaterThanOrEqualTo(1));
      gw.calls.clear();
      await store.send('again');
      final flag = gw.indexOfMethod('config.set');
      final submit = gw.indexOfMethod('prompt.submit');
      expect(submit, greaterThanOrEqualTo(0));
      expect(flag, greaterThanOrEqualTo(0),
          reason: 'the turn must not run on a runtime with no reasoning sink');
      expect(flag, lessThan(submit),
          reason: 'the sink is installed when the turn is wired, so the flag '
              'has to land before the admission');
    });

    test('a confirmed flag is not rewritten on every send', () async {
      expect(store.reasoningFlagConfirmed, isTrue);
      gw.calls.clear();
      await store.send('second');
      expect(gw.countOf('config.set'), 0,
          reason: 'one RPC per turn for something that is already true is '
              'chatter on the request channel');
      // And it must not cost an await either: the admission has to be the first
      // thing the send does. A microtask hop in front of `prompt.submit` moved
      // a `/queue` sent while idle out of the caller's own turn of the event
      // loop and broke round68's wire test.
      expect(gw.calls.first.$1, 'prompt.submit');
    });

    test('a display change that wrote nothing to the runtime re-asserts the flag',
        () async {
      // `refreshReasoningDisplay` moves the local mirror from a `config.get`
      // word WITHOUT writing the session flag. Confirmation therefore has to be
      // about the (runtime, value) pair: a write of '1' confirmed earlier does
      // not vouch for a conversation that now wants '0'.
      expect(store.reasoningFlagConfirmed, isTrue);
      gw.reasoningDisplayWord = 'hide';
      await store.refreshReasoningDisplay();
      expect(store.showReasoning, isFalse);
      expect(store.reasoningFlagConfirmed, isFalse,
          reason: 'what was confirmed was this runtime holding ON; the app now '
              'wants OFF, so nothing is confirmed');
      gw.calls.clear();
      await store.send('after hiding');
      final flag = gw.indexOfMethod('config.set');
      final submit = gw.indexOfMethod('prompt.submit');
      expect(flag, greaterThanOrEqualTo(0));
      expect(gw.calls[flag].$2['value'], '0');
      expect(flag, lessThan(submit));
    });

    test('a flag echo that lands late cannot vouch for a value the app no '
        'longer wants', () async {
      // The write is genuinely in flight (held by a completer), the user's
      // intent moves while it is away, and the echo then answers the OLD value.
      // A bare "the last write was acknowledged" bool would be set true by that
      // echo and the next turn would run without re-asserting the flag — the
      // original no-sink bug, one layer down.
      expect(store.reasoningFlagConfirmed, isTrue);
      final hold = Completer<void>();
      gw.holdFlagEcho = hold;
      final turningOff = store.setReasoningDisplay(false); // writes '0', held
      await pumpEventQueue();
      // A model-config read moves the local mirror back to showing traces,
      // WITHOUT writing the session flag.
      gw.reasoningDisplayWord = 'show';
      await store.refreshReasoningDisplay();
      expect(store.showReasoning, isTrue);
      hold.complete();
      await pumpEventQueue();
      expect(store.reasoningFlagConfirmed, isFalse,
          reason: 'the echo says this runtime holds OFF; the app now wants ON, '
              'so nothing about this runtime is confirmed');
      await turningOff;
      gw.holdFlagEcho = null;
      gw.calls.clear();
      await store.send('after the stale echo');
      final flag = gw.calls.indexWhere((c) =>
          c.$1 == 'config.set' && c.$2['key'] == 'show_reasoning');
      final submit = gw.indexOfMethod('prompt.submit');
      expect(flag, greaterThanOrEqualTo(0),
          reason: 'unconfirmed means the next turn re-asserts the flag; that is '
              'the whole point of tracking it');
      expect(gw.calls[flag].$2['value'], store.showReasoning ? '1' : '0',
          reason: 'the write carries what the app wants NOW, not what the '
              'abandoned write asked for');
      expect(flag, lessThan(submit));
    });

    test('an attach echo confirming the OLD want does not vouch for the new '
        'one', () async {
      // The app switches conversations (the attach writes the flag on the new
      // runtime, held in flight here) while the user hides traces. The echo
      // answers the value the WRITE asked for, which is no longer what the app
      // wants — so this runtime is not confirmed for the next turn.
      final hold = Completer<void>();
      gw.holdFlagEcho = hold;
      final switching = store.resumeSession('stored-2');
      await pumpEventQueue();
      gw.reasoningDisplayWord = 'hide';
      await store.refreshReasoningDisplay();
      expect(store.showReasoning, isFalse);
      hold.complete();
      await pumpEventQueue();
      expect(store.activeSessionId, 'live-2');
      expect(store.reasoningFlagConfirmed, isFalse,
          reason: 'confirmed must mean "this runtime holds what the app wants '
              'NOW", not "some write was acknowledged"');
      await switching;
      gw.holdFlagEcho = null;
      gw.calls.clear();
      await store.send('first turn after switching');
      final flag = gw.calls.indexWhere((c) =>
          c.$1 == 'config.set' && c.$2['key'] == 'show_reasoning');
      expect(flag, greaterThanOrEqualTo(0));
      expect(gw.calls[flag].$2['session_id'], 'live-2');
      expect(gw.calls[flag].$2['value'], store.showReasoning ? '1' : '0');
      expect(flag, lessThan(gw.indexOfMethod('prompt.submit')));
    });

    test('the confirmation names the runtime it was written on', () async {
      expect(store.reasoningFlagRuntimeId, store.activeSessionId);
      await store.resumeSession('stored-2');
      expect(store.activeSessionId, 'live-2');
      expect(store.reasoningFlagRuntimeId, 'live-2',
          reason: 'a resumed runtime inherits nothing from the one you left');
    });

    test('a mid-turn queued send does not zero the RUNNING turn’s counters', () async {
      // The sink is wired per turn, so the counters must follow the turn, not
      // the submit. `/queue` while a turn runs admits a message for LATER;
      // rolling at submit time made the diagnostics describe half a turn.
      emitLive('message.start', {});
      for (var i = 0; i < 3; i++) {
        emitLive('reasoning.delta', {'text': 'thinking $i'});
      }
      gw.busySubmitStatus = 'queued';
      await store.send('queued for later', asQueue: true);
      expect(store.reasoningDeltasThisTurn, 3,
          reason: 'the running turn is still the turn being watched');
      // And when the queued turn actually starts, THAT is the boundary.
      emitLive('message.complete', {'text': 'done'});
      emitLive('message.start', {});
      expect(store.reasoningDeltasThisTurn, 0);
      expect(store.reasoningDeltasLastTurn, 3);
    });

    test('disconnect clears the activity panel and its watermark', () async {
      emitLive('todo.updated', {
        'revision': 4,
        'todos': [
          {'id': '1', 'content': 'Plan of a closed connection', 'status': 'pending'},
        ],
      });
      emitLive('agent.terminal.output', {'process_id': 'p', 'chunk': 'x'});
      expect(store.hasActivity, isTrue);
      await store.disconnect();
      expect(store.hasActivity, isFalse,
          reason: 'a plan from the closed connection above an empty transcript '
              'is a lie, and its revision watermark would also reject the '
              'reconnected gateway’s snapshots');
    });

    test('reasoning deltas are counted, so "no traces live" is diagnosable',
        () {
      emitLive('message.start', {});
      emitLive('reasoning.delta', {'text': 'Considering the parser…'});
      emitLive('reasoning.delta', {'text': 'and the fake gateway.'});
      expect(store.reasoningDeltasThisTurn, 2);
      expect(store.reasoningCharsThisTurn, 'Considering the parser…and the fake gateway.'.length);
      // The turn boundary rolls the counters: the previous turn's numbers stay
      // readable while the next one runs, which is what makes a screenshot of
      // the diagnostics card answer "gateway or app?".
      emitLive('message.complete', {'text': 'done'});
      emitLive('message.start', {});
      expect(store.reasoningDeltasThisTurn, 0);
      expect(store.reasoningDeltasLastTurn, 2);
    });
  });

  // ── The panel itself ─────────────────────────────────────────────────

  group('ActivityPanel', () {
    Future<void> pumpPanel(WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: Column(children: [ActivityPanel(store: store)])),
      ));
    }

    testWidgets('renders the plan, the delegated branch and the side job',
        (tester) async {
      emitLive('todo.updated', {
        'revision': 3,
        'todos': [
          {'id': '1', 'content': 'Read the failing test', 'status': 'completed'},
          {'id': '2', 'content': 'Fix the parser', 'status': 'in_progress'},
        ],
      });
      emitLive('subagent.start', {
        'subagent_id': 'c1',
        'goal': 'Audit the merge conflicts',
      });
      emitLive('background.complete', {
        'task_id': 'bg1',
        'text': 'Checked the forge for new commits.',
      });
      // The turn itself has to be running: motion is gated on evidence that
      // work is happening, not on the presence of a plan.
      emitLive('message.start', {});
      await pumpPanel(tester);
      expect(find.text('Read the failing test'), findsOneWidget);
      expect(find.text('Fix the parser'), findsOneWidget);
      expect(find.text('Audit the merge conflicts'), findsOneWidget);
      expect(find.text('Checked the forge for new commits.'), findsOneWidget);
      expect(find.text('Task list'), findsOneWidget);
      expect(find.text('Delegated'), findsOneWidget);
      expect(find.text('Side work'), findsOneWidget);
      expect(find.textContaining('1/2 tasks'), findsOneWidget);
      // Motion while work is live, so a busy conversation is recognizable.
      expect(find.byType(WorkingPulse), findsOneWidget);
    });

    testWidgets('shows nothing when the conversation has no live work',
        (tester) async {
      await pumpPanel(tester);
      expect(find.byType(InkWell), findsNothing,
          reason: 'the panel is a glance surface; with no live work it must '
              'take no vertical space above the composer');
      expect(find.text('Task list'), findsNothing);
    });

    testWidgets('a collapsed header still says work is happening', (tester) async {
      emitLive('message.start', {});
      emitLive('todo.updated', {
        'revision': 1,
        'todos': [
          {'id': '1', 'content': 'Long-running thing', 'status': 'in_progress'},
        ],
      });
      await pumpPanel(tester);
      await tester.tap(find.byType(InkWell));
      await tester.pump();
      expect(find.text('Long-running thing'), findsNothing);
      expect(find.textContaining('0/1 tasks'), findsOneWidget);
      expect(find.byType(WorkingPulse), findsOneWidget);
    });

    testWidgets('motion follows the live turn and ends with it', (tester) async {
      // Evidence first: a running turn with a running child moves.
      emitLive('message.start', {});
      emitLive('subagent.start', {'subagent_id': 'c', 'goal': 'Work'});
      await pumpPanel(tester);
      expect(find.byType(WorkingPulse), findsOneWidget);

      // Turn over, child still marked in progress by the outgoing plan: the
      // conversation is not working, so nothing may move.
      emitLive('message.complete', {'text': 'done'});
      await tester.pump();
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'a plan left in_progress after its turn is an intent marker, '
              'not evidence of work running');
    });

    testWidgets('an accepted-but-unstarted child does not spin', (tester) async {
      emitLive('message.start', {});
      emitLive('subagent.spawn_requested', {
        'subagent_id': 'c',
        'goal': 'Waiting for its turn',
      });
      await pumpPanel(tester);
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'spawn_requested is the goal being accepted, before the child '
              'starts (tui_gateway/contracts/events.py)');
      expect(find.textContaining('accepted, not started yet'), findsOneWidget);
    });

    testWidgets('a settled child stops moving', (tester) async {
      emitLive('message.start', {});
      emitLive('subagent.start', {'subagent_id': 'c', 'goal': 'Work'});
      emitLive('subagent.complete', {
        'subagent_id': 'c',
        'status': 'completed',
        'summary': 'All done.',
      });
      await pumpPanel(tester);
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'motion behind finished work reads as a hang');
      expect(find.text('All done.'), findsOneWidget);
    });

    testWidgets('a long delegation batch cannot eat the transcript',
        (tester) async {
      emitLive('message.start', {});
      for (var i = 0; i < 12; i++) {
        emitLive('subagent.start', {
          'subagent_id': 'c$i',
          'goal': 'Delegated task number $i',
        });
      }
      await pumpPanel(tester);
      expect(find.textContaining('+6 more'), findsOneWidget,
          reason: 'the panel sits above the composer; unbounded growth resizes '
              'the transcript viewport under a reader parked mid-page');
      expect(tester.takeException(), isNull);
    });
  });

  group('the conversation header', () {
    testWidgets('an in-progress conversation shows a MOVING indicator',
        (tester) async {
      // The request, literally: "the conversation view should have an icon with
      // some kind of movement with a conversation that is in progress". Before
      // this the app bar's working chip was a static sparkle, and the pulse in
      // the activity panel vanished whenever the conversation had no task list,
      // no delegation and no side job — i.e. for an ordinary turn.
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: HomeScreen(storeOverride: store))));
      await tester.pump();
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'an idle conversation must not animate');
      emitLive('message.start', {});
      await tester.pump();
      expect(find.byType(WorkingPulse), findsWidgets,
          reason: 'evidence the turn is running, animated in the view the user '
              'is looking at');
      emitLive('message.complete', {'text': 'done'});
      await tester.pump();
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'the motion ends with the turn, so it never reads as a hang');
    });
  });

  group('WorkingPulse', () {
    testWidgets('it keeps moving', (tester) async {
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: Center(child: WorkingPulse()))));
      double opacityNow() => tester.widget<Opacity>(find.byType(Opacity)).opacity;
      final start = opacityNow();
      await tester.pump(const Duration(milliseconds: 550));
      final later = opacityNow();
      expect(later, isNot(closeTo(start, 0.01)),
          reason: 'the roster dot and the activity header use this to say '
              '"working now"; a static dot is the old, unreadable behaviour');
      // And it keeps ticking rather than running once and stopping.
      await tester.pump(const Duration(milliseconds: 550));
      final again = opacityNow();
      expect(again, isNot(closeTo(later, 0.01)));
    });
  });

  // ── session.control.update: the goal bar follows the host ──────────────
  // The gateway publishes EVERY goal mutation as session.control.update and
  // serializes a cleared goal as goal:null (tui_gateway/contracts/events.py,
  // methods_session_control.py::_safe_goal_snapshot). A goal clear writes
  // state_meta, not the sessions table, so sessions.changed never fires for it:
  // an idle conversation's bar must drop on this event alone.
  group('session.control.update goal authority', () {
    int goalReads() => gw.calls
        .where((c) => c.$1 == 'slash.exec' && c.$2['command'] == 'goal status')
        .length;

    test('A: a cleared goal drops the bar, and a stale in-flight read cannot '
        'revive it', () async {
      await boot(
          goalStatusOutput: '⊙ Goal (active, 1/20 turns): ship the build');
      await store.refreshGoal();
      expect(store.activeGoal?.status, 'active');
      expect(store.activeGoal?.title, 'ship the build');
      // Hold the NEXT goal read genuinely in flight.
      gw.goalStatusHolds.add(Completer<void>());
      final held = store.refreshGoal();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // The host clears the goal and publishes the authoritative event mid-read.
      emitLive('session.control.update', {
        'control': {'goal': null}
      });
      expect(store.activeGoal, isNull,
          reason: 'goal:null is an authoritative clear, not a sparse payload');
      // The held read now answers with the OLD active text.
      gw.goalStatusHolds[0].complete();
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.activeGoal, isNull,
          reason: 'a read that began before the clear cannot resurrect the '
              'older goal when it lands late');
    });

    test('B: a newer control event outranks an older goal read that lands late',
        () async {
      await boot(
          goalStatusOutput: '⊙ Goal (active, 1/20 turns): the old plan');
      await store.refreshGoal();
      expect(store.activeGoal?.title, 'the old plan');
      gw.goalStatusHolds.add(Completer<void>());
      final held = store.refreshGoal(); // will answer with the old text
      await Future<void>.delayed(const Duration(milliseconds: 5));
      emitLive('session.control.update', {
        'control': {
          'goal': {
            'title': 'the new plan',
            'status': 'active',
            'turns_used': 5,
            'max_turns': 20,
          }
        }
      });
      expect(store.activeGoal?.title, 'the new plan');
      expect(store.activeGoal?.detail, '5/20 turns');
      gw.goalStatusHolds[0].complete(); // the old text lands late
      await held;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.activeGoal?.title, 'the new plan',
          reason: 'same-session ordering: the stale read cannot beat the '
              'newer authoritative event');
    });

    test('a sparse control payload without a goal key keeps the current bar',
        () async {
      await boot(goalStatusOutput: '⊙ Goal (active, 1/20 turns): keep me');
      await store.refreshGoal();
      expect(store.activeGoal?.title, 'keep me');
      // A loop/heartbeat-only update carries no goal information.
      emitLive('session.control.update', {
        'control': {'loop': null, 'revision': 'abc'}
      });
      expect(store.activeGoal?.title, 'keep me',
          reason: 'an absent goal key is no information, never a clear');
    });

    test('a done goal stays visible; only an explicit clear drops it', () async {
      await boot();
      emitLive('session.control.update', {
        'control': {
          'goal': {
            'title': 'finished',
            'status': 'done',
            'turns_used': 2,
            'max_turns': 20,
          }
        }
      });
      expect(store.activeGoal?.status, 'done',
          reason: 'round11 keeps a done goal until explicit dismiss');
      emitLive('session.control.update', {
        'control': {'goal': null}
      });
      expect(store.activeGoal, isNull);
    });

    test('F: switching conversations owes the new one its own goal read',
        () async {
      await boot(goalStatusOutput: '⊙ Goal (active, 1/20 turns): A goal');
      // Hold A's goal read in flight.
      gw.goalStatusHolds.add(Completer<void>());
      final heldA = store.refreshGoal();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final before = goalReads();
      expect(before, greaterThanOrEqualTo(1));
      // Switch to B while A's read is still held.
      gw.goalStatusBySid = {'live-2': '⊙ Goal (active, 1/20 turns): B goal'};
      final opened = store.resumeSession('stored-2');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(goalReads(), greaterThan(before),
          reason: 'B must be asked about its own goal; joining A\'s held read '
              'answers nothing for B');
      final lastGoalCall = gw.calls
          .where((c) => c.$1 == 'slash.exec' && c.$2['command'] == 'goal status')
          .last;
      expect(lastGoalCall.$2['session_id'], 'live-2',
          reason: 'the read for the new conversation names the new sid');
      gw.goalStatusHolds[0].complete(); // A's late answer
      await heldA;
      await opened;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.activeGoal?.title, 'B goal',
          reason: 'A\'s stale answer must not paint under B');
    });
  });

  // ── process pushes and the silent registry prune ───────────────────────
  group('process completion push and bounded reconcile', () {
    test('C: a process completion push re-reads the host and drops a dismissed '
        'row', () async {
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p_push', 'command': 'the watcher', 'status': 'running'},
          ]);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_push'));
      final before = gw.countOf('process.list');
      // Gate the next read so the push, not a poll or a turn end, is provably
      // what issued it. The host has already dismissed the row.
      gw.processListHolds.add(Completer<void>());
      gw.processRows = const <Map<String, dynamic>>[];
      emitLive('status.update', {'kind': 'process', 'text': 'process finished'});
      expect(gw.countOf('process.list'), greaterThan(before),
          reason: 'the completion push triggers an authoritative process.list '
              're-read, not just a status line');
      gw.processListHolds[0].complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.where((e) => e.kind == 'process'), isEmpty,
          reason: 'the host no longer lists it; removal-on-omit drops the '
              'phantom row');
    });

    test('D: settled rows reconcile on a bounded timer, observe the prune, '
        'then stop', () {
      fakeAsync((async) {
        SharedPreferences.setMockInitialValues({});
        final fgw = ActivityGateway();
        fgw.processRows = [
          {
            'session_id': 'p_settled',
            'command': 'the build',
            'status': 'exited',
            'exit_code': 0,
            'completion_reason': 'exited',
          },
        ];
        final fstore = ChatStore(config: _cfg, client: fgw);
        created.add(fstore);
        fstore.connect();
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 20));
        async.flushMicrotasks();
        expect(fstore.backgroundTasks.map((e) => e.id), contains('proc-p_settled'));
        // The fast poll is stopped (the row settled); exactly ONE bounded
        // reconcile timer keeps the settled row honest about the host prune.
        expect(async.periodicTimerCount, 1,
            reason: 'one bounded reconcile timer for the settled row');
        final atSettle = fgw.countOf('process.list');
        // No fast idle poll: half the reconcile interval issues no read.
        async.elapse(const Duration(seconds: 30));
        async.flushMicrotasks();
        expect(fgw.countOf('process.list'), atSettle,
            reason: 'no fast idle poll; the reconcile is the only cadence');
        // The host silently prunes the finished row after its TTL.
        fgw.processRows = const <Map<String, dynamic>>[];
        async.elapse(const Duration(seconds: 31)); // cross the 60s boundary
        async.flushMicrotasks();
        expect(fgw.countOf('process.list'), greaterThan(atSettle),
            reason: 'the bounded reconcile re-reads the host');
        expect(fstore.backgroundTasks.where((e) => e.kind == 'process'), isEmpty,
            reason: 'removal-on-omit drops the pruned row');
        expect(async.periodicTimerCount, 0,
            reason: 'the reconcile stops once no process rows remain');
        final atEmpty = fgw.countOf('process.list');
        async.elapse(const Duration(seconds: 120));
        async.flushMicrotasks();
        expect(fgw.countOf('process.list'), atEmpty,
            reason: 'no further asks once the panel is empty');
        fstore.dispose();
        async.flushMicrotasks();
        expect(async.periodicTimerCount, 0);
        expect(async.nonPeriodicTimerCount, 0,
            reason: 'disposal leaves no pending timer');
      });
    });

    test('E: a sparse or failed process answer keeps the rows (over-removal '
        'guard)', () async {
      await boot(
          pollInterval: const Duration(seconds: 30),
          processRows: [
            {'session_id': 'p_keep', 'command': 'the watcher', 'status': 'running'},
          ]);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_keep'));
      // A completion push arrives but the host answer is sparse (no key).
      gw.processListSparse = true;
      emitLive('status.update', {'kind': 'process', 'text': 'finished'});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_keep'),
          reason: 'a sparse answer is no information; it must not erase the row');
      // A transient failure also keeps the row.
      gw.processListSparse = false;
      gw.processListTransientFailures = 1;
      emitLive('status.update', {'kind': 'process', 'text': 'finished again'});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(store.backgroundTasks.map((e) => e.id), contains('proc-p_keep'),
          reason: 'a transport blip is not evidence the work stopped');
    });
  });
}
