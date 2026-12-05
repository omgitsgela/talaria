import 'dart:async';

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

  @override
  GwConnectionState get state => GwConnectionState.open;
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
      case 'session.resume':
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
      Map<String, dynamic> snapshotExtra = const {}}) async {
    SharedPreferences.setMockInitialValues({});
    gw = ActivityGateway(reasoningEcho: reasoningEcho);
    gw.snapshotExtra = snapshotExtra;
    store = ChatStore(config: _cfg, client: gw);
    await store.connect();
  }

  setUp(() async => boot());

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
}
