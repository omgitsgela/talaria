import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 64: the canonical Hermes gateway enforces a CLOSED param set.
///
/// A gateway updated past 2026-11 answers session verbs through
/// `gateway/session_controls.py::AuthorityConnection.dispatch`, which validates
/// params against `tui_gateway/contracts/canonical_sessions.py` and refuses an
/// unknown or missing key with `4001 invalid_params` BEFORE the handler runs
/// (`Params` is `extra="forbid"` in `contracts/base.py`). Two consequences for
/// this app, both measured against a live gateway:
///
///   * `session.create` no longer accepts `close_on_disconnect`. The sidecar
///     contract (`contracts/sessions.py`) still does, so Desktop and the TUI
///     keep working while the phone's first post-open RPC is refused and the
///     whole connect aborts.
///   * approvals and clarifies ride the EVENT stream as `approval.request` /
///     `clarify.request` with `prompt_id` + `execution_generation`
///     (`gateway/session_pending_controls.py::register`), and are answered by
///     `approval.respond {session_id, prompt_id, execution_generation, choice}`
///     / `clarify.respond {session_id, prompt_id, execution_generation,
///     answer}` — the handler compares `set(params)` exactly. The older
///     `request_id` shape is the sidecar's, served only by a pre-canonical
///     gateway.
///   * `session.interrupt` is generation-fenced
///     (`gateway/session_authority.py::interrupt` raises `stale_generation`
///     unless the generation matches the live handle), so a bare
///     `{session_id}` Stop is refused.
///
/// The app must speak BOTH shapes and pick by what the gateway actually sent.
final _cfg = GatewayConfig(url: 'http://localhost:1');

const _canonicalApprovalPrompt = {
  'kind': 'approval',
  'prompt_id': 'req-canonical-1',
  'execution_generation': 41,
  'command': 'rm -rf /tmp/x',
  'description': 'deletes a directory',
  'choices': ['once', 'deny'],
};

const _canonicalClarifyPrompt = {
  'kind': 'clarify',
  'prompt_id': 'clr-canonical-1',
  'execution_generation': 41,
  'question': 'Which folder?',
  'choices': <String>[],
  'multi_select': false,
};

class R64Gateway extends GatewayClient {
  R64Gateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  /// What the next snapshot reports as the live execution generation.
  int generation = 41;

  /// Prompts the snapshot replays (the canonical resume path).
  List<Map<String, dynamic>> snapshotPrompts = const [];

  /// When set, `session.interrupt` fails with this code/reason.
  String? interruptRefusal;
  int interruptRefusalsLeft = 0;

  @override
  GwConnectionState get state => GwConnectionState.open;
  @override
  Stream<GatewayEvent> get events => pushed.stream;
  @override
  Stream<GwConnectionState> get stateChanges => _stateCtl.stream;
  @override
  Future<void> connect({bool isReconnect = false}) async {
    _stateCtl.add(GwConnectionState.open);
  }

  Map<String, dynamic> _snapshot(String liveId) => {
        'session_id': liveId,
        'stored_session_id': 'stored-1',
        'messages': const <Map<String, dynamic>>[],
        'message_count': 0,
        'running': false,
        'authority_epoch': 3,
        'revision': 0,
        'last_sequence': 7,
        'execution_generation': generation,
        'pending': const <Object>[],
        'prompts': snapshotPrompts,
        'info': {'model': 'test-model', 'yolo': false},
      };

  Map<String, dynamic>? lastParams(String method) {
    for (final c in calls.reversed) {
      if (c.$1 == method) return c.$2;
    }
    return null;
  }

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));
    switch (method) {
      case 'session.list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.create':
        return _snapshot('live-1');
      case 'session.resume':
        return _snapshot('live-2');
      case 'session.interrupt':
        if (interruptRefusal != null && interruptRefusalsLeft > 0) {
          interruptRefusalsLeft--;
          throw GatewayError(interruptRefusal!,
              code: 4001, data: {'reason': interruptRefusal});
        }
        return {'session_id': params['session_id'] ?? ''};
      case 'approval.respond':
      case 'clarify.respond':
        return {
          'status': 'resolved',
          'prompt_id': params['prompt_id'] ?? params['request_id'] ?? '',
        };
      case 'session.active_list':
        return {'sessions': const <Map<String, dynamic>>[]};
      case 'session.usage':
        return {'context_used': 1000, 'context_max': 128000};
      default:
        return const <String, dynamic>{};
    }
  }

  void emit(String type, Map<String, dynamic> data, {String? sid}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late R64Gateway gw;
  late ChatStore store;

  void emit(String type, Map<String, dynamic> data, {String? sid}) =>
      gw.pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    gw = R64Gateway();
    store = ChatStore(config: _cfg, client: gw);
    await store.connect();
    gw.calls.clear();
  });

  group('session.create against a canonical gateway', () {
    test('sends no key the canonical closed set refuses', () async {
      // 'close_on_disconnect' is legal on the sidecar contract and illegal on
      // the canonical one, where it answers 4001 invalid_params and aborts the
      // whole connect.
      await store.connect();
      final params = gw.lastParams('session.create');
      expect(params, isNotNull, reason: 'connect must still create a session');
      expect(params!['close_on_disconnect'], isNull,
          reason: 'the canonical gateway refuses the key: the phone cannot '
              'sign in at all when it is sent');
    });
  });

  group('approvals and clarifies published as canonical prompts', () {
    test('an approval is answered with prompt_id + execution_generation',
        () async {
      await store.resumeSession('stored-1');
      emit('approval.request', _canonicalApprovalPrompt, sid: 'live-2');
      expect(store.pendingRequest, isNotNull,
          reason: 'a prompt the user cannot see leaves the agent parked');
      await store.respondApproval(approved: true);
      final params = gw.lastParams('approval.respond')!;
      expect(params.keys.toSet(),
          {'session_id', 'prompt_id', 'execution_generation', 'choice'},
          reason: 'the canonical handler compares set(params) exactly');
      expect(params['prompt_id'], 'req-canonical-1');
      expect(params['execution_generation'], 41);
      expect(params['choice'], 'once');
    });

    test('a clarify is answered with prompt_id + execution_generation',
        () async {
      await store.resumeSession('stored-1');
      emit('clarify.request', _canonicalClarifyPrompt, sid: 'live-2');
      await store.respondApproval(approved: true, choice: 'notes/');
      final params = gw.lastParams('clarify.respond')!;
      expect(params.keys.toSet(),
          {'session_id', 'prompt_id', 'execution_generation', 'answer'});
      expect(params['prompt_id'], 'clr-canonical-1');
      expect(params['execution_generation'], 41);
      expect(params['answer'], 'notes/');
    });

    test('a legacy request_id prompt is still answered the legacy way',
        () async {
      // A pre-canonical gateway publishes the sidecar shape; the app must not
      // lose the ability to answer it.
      await store.resumeSession('stored-1');
      emit('approval.request', {
        'request_id': 'req-legacy-1',
        'command': 'ls',
        'choices': ['once', 'deny'],
      }, sid: 'live-2');
      await store.respondApproval(approved: false);
      final params = gw.lastParams('approval.respond')!;
      expect(params['request_id'], 'req-legacy-1');
      expect(params['prompt_id'], isNull);
      expect(params['choice'], 'deny');
    });

    test('a canonical resume re-arms the prompt the snapshot replays',
        () async {
      gw.snapshotPrompts = [
        {..._canonicalApprovalPrompt},
      ];
      await store.resumeSession('stored-1');
      expect(store.pendingRequest, isNotNull,
          reason: 'the snapshot is the only chance to learn a parked prompt '
              'exists after a reconnect');
      final params = store.pendingRequest!.payload;
      expect(params['prompt_id'], 'req-canonical-1');
      // The resume reconciliation must not retire a prompt that arrives in
      // `prompts` rather than in the legacy `open_requests` list.
      expect(store.pendingValueRequests, isEmpty);
    });

    test('approval.cancelled withdraws the canonical card', () async {
      await store.resumeSession('stored-1');
      emit('approval.request', _canonicalApprovalPrompt, sid: 'live-2');
      expect(store.pendingRequest, isNotNull);
      emit('approval.cancelled', {
        'request_ids': ['req-canonical-1'],
        'cancelled_count': 1,
        'reason': 'expired',
      }, sid: 'live-2');
      expect(store.pendingRequest, isNull,
          reason: 'a card that cannot be answered must not sit on screen');
    });

    test('a cancel naming a different prompt leaves this card alone',
        () async {
      await store.resumeSession('stored-1');
      emit('approval.request', _canonicalApprovalPrompt, sid: 'live-2');
      emit('approval.cancelled', {
        'request_ids': ['some-other-prompt'],
        'cancelled_count': 1,
      }, sid: 'live-2');
      expect(store.pendingRequest, isNotNull);
    });

    test('dismiss sends the canonical key set', () async {
      await store.resumeSession('stored-1');
      emit('clarify.request', _canonicalClarifyPrompt, sid: 'live-2');
      await store.dismissPendingRequest();
      final params = gw.lastParams('clarify.respond')!;
      expect(params.keys.toSet(),
          {'session_id', 'prompt_id', 'execution_generation', 'answer'});
      expect(params['answer'], '');
    });
  });

  group('session.interrupt is generation-fenced', () {
    test('carries the generation the snapshot reported', () async {
      gw.generation = 41;
      await store.resumeSession('stored-1');
      await store.interrupt();
      final params = gw.lastParams('session.interrupt')!;
      expect(params['execution_generation'], 41,
          reason: 'the authority refuses a Stop whose generation does not '
              'match the live handle');
    });

    test('a stale_generation refusal refreshes and retries exactly once',
        () async {
      gw.interruptRefusal = 'stale_generation';
      gw.interruptRefusalsLeft = 1;
      await store.resumeSession('stored-1');
      gw.generation = 58; // the gateway moved on: the fresh snapshot says so
      final ok = await store.interrupt();
      expect(ok, isTrue);
      expect(gw.countOf('session.interrupt'), 2);
      final retried = gw.calls
          .where((c) => c.$1 == 'session.interrupt')
          .last
          .$2;
      expect(retried['execution_generation'], 58,
          reason: 'the retry must use the refreshed generation, not the one '
              'the gateway just called stale');
      expect(gw.countOf('session.interrupt'), 2,
          reason: 'one refresh-and-retry, never an unbounded loop');
    });
  });

  group('a refused call explains itself', () {
    test('the gateway names the offending key and the app shows it', () {
      final e = GatewayError('invalid_params',
          code: 4001,
          data: {
            'reason': 'invalid_params',
            'fields': ['close_on_disconnect']
          });
      expect(e.toString(), contains('close_on_disconnect'),
          reason: 'the server named the exact key; hiding it turns a one-line '
              'diagnosis into a mystery meat error banner');
    });
  });
}
