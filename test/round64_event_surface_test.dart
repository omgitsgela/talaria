import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 64 (second half): the gateway's EVENT registry vs what this phone
/// actually reacts to.
///
/// `tui_gateway/contracts/events.py` is the authoritative registry: 65 events,
/// each with a closed payload model. Cross-checking it against the store's
/// handler left a shortlist of events that are NOT desktop-only plumbing and
/// whose absence is a real user-visible hole on a phone. Each test below names
/// the gateway code that fires the event, and what the user would otherwise
/// never learn.
///
/// Deliberately NOT handled (and asserted nowhere, by design): skin.changed,
/// tip.show, pane.reveal, preview.*, pet.*, moa.*, browser.progress,
/// voice.partial/status/interrupted, wake.detected,
/// cron/platforms/projects/pairing.changed, groups.changed,
/// bot_relay.outbox.pending, onboarding.ended, setup.ready, free_tier.challenge,
/// reaction, message.reaction, review.summary, agent.print, session.control.update,
/// session.resume_progress, skills.changed. They drive desktop surfaces this app
/// does not have, or (skills.changed) a command catalog this app keeps locally.
///
/// `agent.terminal.output` / `terminal.close` USED to be on that list. They are
/// now handled, because they are the only evidence that a process the agent
/// started is alive, and the conversation window shows it
/// (see `conversation_activity_and_reasoning_test.dart`).
final _cfg = GatewayConfig(url: 'http://localhost:1');

class R64bGateway extends GatewayClient {
  R64bGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final requestsIn = StreamController<ServerRequest>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  /// Result frames the store sent back for server->client requests.
  final answers = <(Object, Map<String, dynamic>)>[];

  /// Error frames (a decline carries NOT_SHOWN_CODE).
  final declines = <(Object, int, String)>[];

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

  @override
  void respondToServerRequest(Object id, Map<String, dynamic> result) =>
      answers.add((id, result));

  @override
  void respondErrorToServerRequest(Object id, int code, String message) =>
      declines.add((id, code, message));

  Map<String, dynamic> _snapshot(String liveId) => {
        'session_id': liveId,
        'stored_session_id': 'stored-1',
        'messages': const <Map<String, dynamic>>[],
        'message_count': 0,
        'running': false,
        'authority_epoch': 3,
        'revision': 0,
        'last_sequence': 7,
        'execution_generation': 41,
        'pending': const <Object>[],
        'info': {'model': 'test-model', 'yolo': false},
      };

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));
    switch (method) {
      case 'session.list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.create':
      case 'session.resume':
        return _snapshot('live-1');
      case 'session.active_list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.usage':
        return {'context_used': 1000, 'context_max': 128000};
      default:
        return const <String, dynamic>{};
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late R64bGateway gw;
  late ChatStore store;

  /// Everything the store pushed at the user's eyes (SnackBar text). The
  /// transcript's gray status pill was REMOVED from this app, so a store that
  /// only updates `_statusLine` is invisible: the notices stream is the real
  /// surface, and these tests assert the surface, not the bookkeeping.
  late List<String> snacked;

  void emit(String type, Map<String, dynamic> data, {String? sid}) =>
      gw.pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    gw = R64bGateway();
    store = ChatStore(config: _cfg, client: gw);
    await store.connect();
    snacked = <String>[];
    store.notices.listen(snacked.add);
    gw.calls.clear();
  });

  group('session.reclaimed (session_lifecycle._announce_session_reclaimed)',
      () {
    test('the reclaimed live id stops being treated as live', () async {
      // The backend took the session (idle_timeout | lru_evict |
      // ws_orphan_reap). Everything the app sends next would name a dead
      // runtime id, and the app's rule elsewhere is that a detached id is no
      // longer evidence of a live session.
      final live = store.activeSessionId;
      expect(live, isNotNull);
      expect(store.verifiedLiveSessionIdForTest, isNotNull);
      emit('session.reclaimed', {
        'session_id': live,
        'stored_session_id': store.activeStoredSessionId ?? 'stored-1',
        'reason': 'idle_timeout',
      });
      expect(store.verifiedLiveSessionIdForTest, isNull,
          reason: 'sending to a reclaimed runtime id cannot work; the store '
              'must fall back to its resume/re-create path');
      expect(snacked.any((t) => t.contains('idle')), isTrue,
          reason: 'a conversation that silently stops responding reads as a bug');
    });

    test('a reclaim for ANOTHER session leaves this one alone', () async {
      final live = store.activeSessionId;
      emit('session.reclaimed', {
        'session_id': 'some-other-live-id',
        'stored_session_id': 'stored-9',
        'reason': 'lru_evict',
      }, sid: 'some-other-live-id');
      expect(store.verifiedLiveSessionIdForTest, live);
      expect(store.statusLine, isEmpty);
    });
  });

  group('notification.show / notification.clear (run_turn_progress.AgentNotice)',
      () {
    test('a keyed notice surfaces and is withdrawn by its key', () async {
      // e.g. the low-disk auto-prune question and the slow-build notice. A
      // phone with no handler shows nothing at all.
      emit('notification.show', {
        'text': 'Disk almost full on the gateway host',
        'level': 'warn',
        'kind': 'sticky',
        'key': 'disk-prune',
      });
      expect(store.notifications.map((n) => n.key), contains('disk-prune'));
      expect(snacked.any((t) => t.contains('Disk almost full')), isTrue,
          reason: 'the notice has to reach the user, not just the state map');
      emit('notification.clear', {'key': 'disk-prune'});
      expect(store.notifications.map((n) => n.key), isNot(contains('disk-prune')),
          reason: 'a stale notice that cannot be withdrawn becomes a permanent '
              'lie on screen');
      expect(store.statusLine, isEmpty);
    });

    test('an edit re-publishing the same key replaces, not stacks', () async {
      emit('notification.show',
          {'text': 'Building…', 'level': 'info', 'kind': 'sticky', 'key': 'build'});
      emit('notification.show', {
        'text': 'Build finished',
        'level': 'success',
        'kind': 'sticky',
        'key': 'build'
      });
      final keys = store.notifications.map((n) => n.key).toList();
      expect(keys.where((k) => k == 'build').length, 1,
          reason: 'the contract says an edit RE-PUBLISHES the same key');
      expect(store.statusLine, 'Build finished');
      // An identical re-publish is a keep-alive, not new information: the user
      // already saw it, and snacking every re-send would toast on every tick.
      emit('notification.show', {
        'text': 'Build finished',
        'level': 'success',
        'kind': 'sticky',
        'key': 'build'
      });
      expect(snacked.where((t) => t == 'Build finished').length, 1);
    });

    test('a notice never overwrites a prompt the user must answer', () async {
      emit('clarify.request', {
        'prompt_id': 'clr-1',
        'kind': 'clarify',
        'execution_generation': 41,
        'question': 'Which folder?',
        'choices': <String>[],
        'multi_select': false,
      }, sid: store.activeSessionId);
      expect(store.statusLine, 'Waiting for your input…');
      emit('notification.show',
          {'text': 'Disk almost full', 'level': 'warn', 'kind': 'sticky', 'key': 'disk'});
      expect(store.pendingRequest, isNotNull,
          reason: 'the card is what the user answers; it must survive a notice');
      expect(store.statusLine, 'Waiting for your input…',
          reason: 'an informational notice must not bury the one thing that '
              'needs an answer');
      expect(store.notifications.map((n) => n.key), contains('disk'));
    });
  });

  group('reasoning.available (tool_progress._progress_reasoning)', () {
    test('a completed reasoning block lands in the trace', () async {
      // Non-streaming providers emit NO reasoning.delta: the whole block
      // arrives here. Without a handler their thinking is invisible while the
      // Settings toggle says reasoning is on.
      emit('message.start', {}, sid: store.activeSessionId);
      emit('reasoning.available', {'text': 'Checking the config first.'},
          sid: store.activeSessionId);
      final last = store.messages.last;
      expect(last.effectiveReasoning, contains('Checking the config first.'));
    });
  });

  group('side-agent answers (/background, /btw)', () {
    test('a finished background task is announced, not swallowed', () async {
      // gateway/session_tui_side.py: the answer arrives ONLY as this event —
      // it never enters the transcript, so a phone with no handler loses the
      // result the user asked for.
      final before = store.messages.length;
      emit('background.complete', {
        'task_id': 'bg-1',
        'text': '3 rows matched; the newest is from Tuesday.'
      }, sid: store.activeSessionId);
      expect(store.messages.length, before,
          reason: 'the side-agent answer is not session history; inventing a '
              'transcript row would vanish on the next history pull and read as '
              'a phantom message');
      expect(snacked.any((t) => t.contains('3 rows matched')), isTrue,
          reason: 'this event is the ONLY place the answer appears');
      expect(store.notifications.map((n) => n.key), contains('side-bg-1'));
    });
  });

  group('billing.step_up.verification (methods_session billing device flow)', () {
    test('the device-flow URL and code reach the user', () async {
      // A billing scope step-up parks until someone opens the URL. On a phone
      // with no handler there is no URL, no code, and no way to know why
      // nothing is happening.
      emit('billing.step_up.verification', {
        'verification_url': 'https://account.example/device',
        'user_code': 'ABCD-1234',
      }, sid: store.activeSessionId);
      expect(snacked.any((t) => t.contains('ABCD-1234')), isTrue,
          reason: 'the code is useless if it never reaches the screen');
      expect(store.billingStepUp?.userCode, 'ABCD-1234');
      expect(store.billingStepUp?.verificationUrl,
          'https://account.example/device');
    });
  });

  group('server->client requests this phone cannot serve', () {
    test('a desktop-only verb is DECLINED, not answered with a fake value',
        () async {
      // preview/terminal/window reads, the tour, the theme cards and the setup
      // beat belong to the renderer that shows the chat. Replying {'value': ''}
      // tells the agent the buffer really was empty, or that a `preview.act`
      // click landed: a fabricated success the agent then reasons and acts on.
      // NOT_SHOWN_CODE is the honest answer, and it lets the gateway resolve at
      // once when every attached client has declined (server_requests.py).
      const desktopOnly = [
        'preview.read',
        'preview.act',
        'terminal.read',
        'window.read',
        'tour',
        'theme.apply',
        'theme.pick',
        'setup_beat',
      ];
      for (final verb in desktopOnly) {
        gw.requestsIn.add(ServerRequest(
          id: 'srq-$verb',
          method: verb,
          params: {'prompt': 'x'},
          sessionId: store.activeSessionId,
        ));
      }
      expect(gw.declines.length, desktopOnly.length,
          reason: 'each one must answer, or the agent waits out the deadline');
      expect(gw.declines.map((d) => d.$2).toSet(), {4404});
      expect(gw.answers, isEmpty,
          reason: 'an empty value is a lie about a surface this app does not '
              'have');
    });

    test('a prompt the phone DOES serve is never declined', () async {
      gw.requestsIn.add(ServerRequest(
        id: 'srq-appr',
        method: 'approval',
        params: {
          'request_id': 'r1',
          'command': 'rm -rf /tmp/x',
          'choices': ['once', 'deny'],
        },
        sessionId: store.activeSessionId,
      ));
      gw.requestsIn.add(ServerRequest(
        id: 'srq-sudo',
        method: 'sudo',
        params: {'prompt': 'sudo needs a password'},
        sessionId: store.activeSessionId,
      ));
      expect(gw.declines, isEmpty);
      expect(gw.answers, isEmpty,
          reason: 'these wait for the user, not for a reflex answer');
      expect(store.pendingRequest, isNotNull,
          reason: 'the approval card has to reach the screen');
    });

    test('a verb newer than this build is still answered promptly', () async {
      gw.requestsIn.add(ServerRequest(
        id: 'srq-future',
        method: 'some.future_read',
        sessionId: store.activeSessionId,
      ));
      expect(gw.answers.length, 1,
          reason: 'an unknown verb must not park the agent until its timeout');
      expect(gw.declines, isEmpty,
          reason: '4404 claims "no window here shows this chat"; that is not '
              'what happened with an unknown verb');
    });
  });
}
