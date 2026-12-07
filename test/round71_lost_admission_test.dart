import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/models/models.dart';
import 'package:talaria/src/store/chat_store.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/widgets/activity_panel.dart';
import 'package:talaria/src/widgets/lost_turn_card.dart';

/// Round 71: a conversation paused by a gateway restart must say so, and the
/// phone must be able to un-pause it.
///
/// Reported from the device: the gateway restarted while a turn was in flight,
/// and the conversation never continued. Every later message sat there, and the
/// conversation could only be resumed by discarding the message in Hermes
/// Desktop. The phone had no way to clear it.
///
/// Gateway side of every claim here (all read from the running gateway's tree):
///   * boot flips a turn that its dead owner had claimed to `unknown` and never
///     replays it: `UPDATE session_admissions SET status='unknown' WHERE
///     status='started' AND owner_epoch!=?`
///     (`persistence/sqlite/authority/_admission_store.py::recover_session_inputs`).
///   * the drain refuses the WHOLE FIFO while any row is unknown — `if
///     any(row['status'] == 'unknown' for row in pending): raise
///     AuthorityRefusal('unknown_execution')`
///     (`gateway/session_authority.py`, in the drain's claim read). That is why
///     everything behind it waits, and why the recovery sweep says the drain
///     "pauses on it until its user's Discard"
///     (`gateway/session_local_recovery.py`).
///   * a NEW `prompt.submit` is still admitted: the unknown check lives in the
///     drain's claim, not in submit, so the sender gets a success receipt with
///     `status: 'queued'` and then silence
///     (`gateway/session_controls.py::submit` -> `session_authority.py`).
///   * only `prompt.resolve_unknown` clears the row. `prompt.cancel` on an
///     unknown row is itself refused `unknown_execution`
///     (`_admission_store.py::cancel_session_input`).
///   * the rows are on the resume snapshot under `pending`
///     (`tui_gateway/contracts/canonical_sessions.py::CanonicalSnapshot`) and on
///     every `session.info` event frame (`session_authority.py::_publish_pending`
///     publishes `pending`, `running`, `revision`, `execution_generation`).
///   * Hermes Desktop's discard (`ui-tui/src/hooks/useQueue.ts::cancelServerRow`)
///     calls `prompt.resolve_unknown {session_id, admission_id,
///     execution_generation}` when status=='unknown' and `prompt.cancel
///     {session_id, admission_id}` otherwise.
///   * `session.active_list` cannot express this state: `_status()`
///     (`gateway/session_active_list.py`) returns only working|waiting|starting|
///     idle, and a paused FIFO with rows queued behind the lost one reports
///     `starting` — which this app projects into a working pill.
///
/// Two field traps, both from the gateway's own code, encoded below:
///   * `pending[].authority_epoch` is the DEAD owner's epoch (the recovery sweep
///     does not rewrite it), so a snapshot with `authority_epoch: 3` legitimately
///     carries a lost row stamped `2`. Filtering pending rows by epoch equality
///     hides exactly the row that needs discarding.
///   * `pending[].execution_generation` is the ADMISSION's fence (stamped at
///     claim), not the snapshot's `execution_generation`. `resolve_unknown`
///     fences on the row's own value, so the app must send the row's.

final _cfg = GatewayConfig(url: 'http://localhost:1');

const lostId = 'adm-lost';

/// A small faithful authority gateway: it OWNS its `pending` list, answers the
/// two retire verbs against that list, and computes `session.active_list`
/// status from it the way `session_active_list.py::_status` does. No test here
/// can pass by hardcoding a status string.
class AuthorityGateway extends GatewayClient {
  AuthorityGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  GwConnectionState _state = GwConnectionState.open;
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

  void changeStateForTest(GwConnectionState s) {
    _state = s;
    _stateCtl.add(s);
  }

  // ── the server's own state ─────────────────────────────────────────
  List<Map<String, dynamic>> pending = <Map<String, dynamic>>[];
  bool running = false;
  int epoch = 3;
  int generation = 41;
  int _sequence = 5;

  /// The host has no retire verbs at all (an older owner, or the sidecar half):
  /// `-32601` (`tui_gateway/rpc_dispatch.py`).
  bool refuseDiscardVerbs = false;

  /// One-shot refusals consumed by the next retire call, so a test can drive
  /// `stale_generation` and then watch what the app does next.
  final List<String> refusals = <String>[];

  /// A snapshot with NO `pending` key: teaches nothing, must not clear.
  bool omitPending = false;

  Map<String, dynamic> lostRow({
    String id = lostId,
    Object? generation = 9,
    Object? authorityEpoch = 2,
    String text = 'summarize the linked thread',
  }) =>
      {
        'admission_id': id,
        'ref': {'profile_id': 'default', 'session_id': 'live-1'},
        'sequence': 4,
        'status': 'unknown',
        'outcome': null,
        'authority_epoch': authorityEpoch,
        'execution_generation': generation,
        'input_id': 'in-4',
        'text': text,
        'controls': null,
        'steering': false,
      };

  Map<String, dynamic> queuedRow(String id, String text) => {
        'admission_id': id,
        'sequence': ++_sequence,
        'status': 'queued',
        'outcome': null,
        'authority_epoch': epoch,
        'execution_generation': null,
        'input_id': 'in-$_sequence',
        'text': text,
        'controls': null,
        'steering': false,
      };

  /// `session_active_list.py::_status`, read literally.
  String get activeStatus {
    if (running) return 'working';
    return pending.any((r) => r['status'] == 'queued') ? 'starting' : 'idle';
  }

  Map<String, dynamic> _snapshot(String liveId, String storedId) => {
        'session_id': liveId,
        'stored_session_id': storedId,
        'subscription_id': 'sub-1',
        'authority_epoch': epoch,
        'revision': 12,
        'execution_generation': generation,
        'replay_epoch': 1,
        'last_sequence': 7,
        'messages': const <Map<String, dynamic>>[],
        'message_count': 0,
        'running': running,
        if (!omitPending) 'pending': pending.map((r) => Map<String, dynamic>.from(r)).toList(),
        'info': {'model': 'test-model', 'yolo': false},
      };

  Map<String, dynamic> _statusReply(Map<String, dynamic> row, String status,
          Object? outcome) =>
      {
        'admission_id': row['admission_id'],
        'ref': {'profile_id': 'default', 'session_id': 'live-1'},
        'sequence': row['sequence'],
        'status': status,
        'outcome': outcome,
        'authority_epoch': epoch,
        'execution_generation': row['execution_generation'],
      };

  GatewayError _refusal(String reason, String method) =>
      GatewayError(reason, code: 4001, data: {'reason': reason}, method: method);

  /// Publish a `session.info` frame the way `_publish_pending` does.
  void publishPending({String sid = 'live-1', bool withPending = true}) {
    pushed.add(GatewayEvent(
      type: 'session.info',
      sessionId: sid,
      payload: {
        'stored_session_id': sid == 'live-1' ? 'stored-1' : sid,
        if (withPending)
          'pending': pending.map((r) => Map<String, dynamic>.from(r)).toList(),
        'authority_epoch': epoch,
        'desktop_protocol': 'canonical',
        'running': running,
        'execution_generation': generation,
        'revision': 12,
      },
    ));
  }

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  Map<String, dynamic>? lastCall(String method) {
    for (final c in calls.reversed) {
      if (c.$1 == method) return c.$2;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {},
      int timeoutMs = 120000]) async {
    calls.add((method, Map<String, dynamic>.from(params)));
    switch (method) {
      case 'session.create':
        return _snapshot('live-1', 'stored-1');
      case 'session.resume':
        return _snapshot('live-1', (params['session_id'] ?? '').toString());
      case 'session.list':
      case 'session.active_list':
        return {
          'sessions': [
            {
              'session_id': 'live-1',
              'id': 'live-1',
              'session_key': 'stored-1',
              'status': activeStatus,
            }
          ],
        };
      case 'prompt.submit':
        final id = 'adm-${++_sequence}';
        // The gateway admits a submit even while the FIFO is paused on an
        // unknown row; it refuses at the DRAIN. So this returns success.
        pending = [...pending, queuedRow(id, (params['text'] ?? '').toString())];
        return {'status': 'queued', 'admission_id': id};
      case 'prompt.cancel':
        if (refuseDiscardVerbs) {
          throw GatewayError('unknown method prompt.cancel',
              code: -32601, method: method);
        }
        final id = (params['admission_id'] ?? '').toString();
        final row = pending.where((r) => r['admission_id'] == id).toList();
        if (row.isEmpty) throw _refusal('not_found', method);
        // `_admission_store.py::cancel_session_input`: an unknown row is NOT
        // cancellable, it must be resolved.
        if (row.first['status'] == 'unknown') {
          throw _refusal('unknown_execution', method);
        }
        pending = pending.where((r) => r['admission_id'] != id).toList();
        return _statusReply(row.first, 'terminal', 'cancelled');
      case 'prompt.resolve_unknown':
        if (refuseDiscardVerbs) {
          throw GatewayError('unknown method prompt.resolve_unknown',
              code: -32601, method: method);
        }
        // `session_controls.py::resolve_unknown` — a CLOSED contract.
        if (params.keys.toSet().difference({
              'session_id',
              'admission_id',
              'execution_generation'
            }).isNotEmpty ||
            !params.containsKey('admission_id') ||
            !params.containsKey('execution_generation')) {
          throw GatewayError('invalid_params',
              code: 4001,
              data: {'reason': 'invalid_params', 'fields': sortedKeys(params)},
              method: method);
        }
        if (refusals.isNotEmpty) {
          throw _refusal(refusals.removeAt(0), method);
        }
        final id = (params['admission_id'] ?? '').toString();
        final row = pending.where((r) => r['admission_id'] == id).toList();
        if (row.isEmpty) throw _refusal('not_found', method);
        final asked = params['execution_generation'];
        if (row.first['status'] != 'unknown' ||
            row.first['execution_generation'] != asked) {
          throw _refusal('stale_generation', method);
        }
        pending = pending.where((r) => r['admission_id'] != id).toList();
        return _statusReply(row.first, 'terminal', 'interrupted');
      case 'config.get':
        return const {'value': '1', 'display': 'show'};
      case 'config.set':
        return const {'value': ''};
      default:
        return const <String, dynamic>{};
    }
  }
}

List<String> sortedKeys(Map<String, dynamic> p) =>
    p.keys.toList()..sort();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AuthorityGateway gw;
  late ChatStore store;
  final created = <ChatStore>[];

  Future<void> boot(
      {List<Map<String, dynamic>>? pending,
      bool omitPending = false,
      bool refuseVerbs = false}) async {
    SharedPreferences.setMockInitialValues({});
    gw = AuthorityGateway();
    if (pending != null) gw.pending = pending;
    gw.omitPending = omitPending;
    gw.refuseDiscardVerbs = refuseVerbs;
    store = ChatStore(config: _cfg, client: gw);
    created.add(store);
    await store.connect();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  setUp(() async => boot());

  tearDown(() {
    for (final s in created) {
      if (!s.isDisposed) s.dispose();
    }
    created.clear();
  });

  final stalled = <Map<String, dynamic>>[
    {'admission_id': lostId, 'status': 'unknown', 'execution_generation': 9,
     'authority_epoch': 2, 'text': 'summarize the linked thread',
     'input_id': 'in-4', 'sequence': 4},
  ];

  group('detection: the snapshot and every session.info name the blockage', () {
    test('a resume whose pending holds an unknown row arms the pause', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'a lost turn at the head of the FIFO blocks everything '
              'behind it; the app must know that from the snapshot');
      expect(store.lostAdmission?.admissionId, lostId);
      expect(store.lostAdmission?.executionGeneration, 9,
          reason: 'the fence is the ADMISSION generation, not the snapshot\'s '
              '41 (`_admission_store` stamps it at claim)');
      expect(store.serverPending.length, 1);
    });

    test('an empty pending list means nothing is blocked', () async {
      await boot(pending: const []);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isFalse);
      expect(store.serverPending, isEmpty);
    });

    test('a read with NO pending key teaches nothing and must not clear',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      gw.omitPending = true;
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'absence is not evidence of emptiness; a partial or older '
              'answer must never hide the only escape control');
    });

    test('a session.info frame clears it when the row is gone, and is silent '
        'when the frame carries no pending key', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      // Another client discarded it: the next published frame has no rows.
      gw.pending = [];
      gw.publishPending();
      expect(store.pausedOnLostTurn, isFalse,
          reason: 'a committed empty list IS evidence; the blockage is over');
      // A model pick publishes session.info without `pending`.
      gw.pending = stalled;
      gw.publishPending(withPending: false);
      expect(store.pausedOnLostTurn, isFalse,
          reason: 'that frame says nothing about admissions');
    });

    test('a frame for another conversation changes nothing here', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.publishPending(sid: 'live-9');
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'the pause belongs to the conversation that has the lost row');
      expect(store.serverPending.single.admissionId, lostId);
    });

    test('a lost row stamped with the dead owner epoch still arms the pause',
        () async {
      // `recover_session_inputs` never rewrites `authority_epoch`, so the lost
      // row legitimately carries the PREVIOUS epoch.
      await boot(pending: [
        {...stalled.first, 'authority_epoch': 2},
      ]);
      await store.resumeSession('stored-1');
      expect(store.lostAdmission?.authorityEpoch, 2);
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'epoch equality against the snapshot would hide exactly the '
              'row that needs discarding');
    });

    test('queued rows behind it are counted, not mistaken for the blockage',
        () async {
      await boot(pending: [
        stalled.first,
        {'admission_id': 'adm-after', 'status': 'queued', 'sequence': 6,
         'text': 'and then send it to michael', 'input_id': 'in-6'},
      ]);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      expect(store.serverPending.length, 2);
      expect(store.queuedBehindLostTurn, 1,
          reason: 'the card says how many of the user\'s own messages are '
              'waiting, and they are the queued rows');
    });

    test('switching conversations drops it; switching back re-arms it',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      gw.pending = [];
      await store.resumeSession('stored-2');
      expect(store.pausedOnLostTurn, isFalse,
          reason: 'one conversation\'s dead turn must not follow the user');
      gw.pending = stalled;
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
    });

    test('the create reply is a resume snapshot too, so it is read the same way',
        () async {
      await boot(pending: stalled);
      // `session.create` returns the resume snapshot
      // (`session_controls.py`); a draft opened onto a stalled conversation has
      // to be recognised there as well.
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'connect() answered session.create, not session.resume');
    });

    test('a malformed pending value never clears a known blockage', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      gw.pending = [];
      gw.pushed.add(GatewayEvent(
          type: 'session.info',
          sessionId: 'live-1',
          payload: {'pending': 'nope', 'running': false}));
      expect(store.pausedOnLostTurn, isTrue);
    });
  });

  group('the working indicator stops claiming a turn that cannot run', () {
    Future<void> reconcile() async {
      store.resetStatusPollThrottleForTest();
      await store.reconcileActiveTurnStatus();
    }

    test('active_list says starting for a paused FIFO, and that is not working',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.pending = [...stalled, {'admission_id': 'adm-after', 'status': 'queued',
        'sequence': 6, 'text': 'later', 'input_id': 'in-6'}];
      expect(gw.activeStatus, 'starting',
          reason: 'session_active_list.py reports starting because a queued '
              'row exists; it cannot express the pause');
      await reconcile();
      expect(store.streaming, isFalse,
          reason: 'nothing will run until the lost turn is discarded, so a '
              'working pill and a WorkingPulse are a lie');
      expect(store.statusLine, isNot(contains('Starting')));
    });

    test('a genuinely starting turn is still shown as working', () async {
      // Guard against over-fixing: queued rows with no lost row ahead of them
      // are a normal queue.
      await boot(pending: const [
        {'admission_id': 'adm-q', 'status': 'queued', 'sequence': 6,
         'text': 'later', 'input_id': 'in-6'},
      ]);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isFalse);
      await reconcile();
      expect(store.streaming, isTrue);
    });

    test('a live turn is working even while a lost row is still on the list',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.running = true;
      gw.pending = [...stalled, {'admission_id': 'adm-live', 'status': 'started',
        'sequence': 7, 'execution_generation': 42, 'text': 'a new turn',
        'input_id': 'in-7'}];
      await reconcile();
      expect(store.streaming, isTrue,
          reason: 'evidence of a running turn outranks the pause; the card '
              'stays armed, the pill is not turned off');
      expect(store.pausedOnLostTurn, isTrue);
    });

    test('sending into a paused conversation does not claim it will run',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      final ok = await store.send('and then summarize it');
      expect(ok, isTrue,
          reason: 'the gateway admits the submit; refusing it would be a '
              'false refusal');
      expect(store.streaming, isFalse,
          reason: 'it is queued behind a row that can never settle');
      expect(store.statusLine, contains('lost'),
          reason: 'the honest wording names the blockage instead of promising '
              'the queue will move');
      expect(store.statusLine, isNot(contains('when the current turn finishes')));
    });

    test("the app's own queue is not poured into a dead FIFO", () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      store.enqueuePrompt('hold this');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(gw.countOf('prompt.submit'), 0,
          reason: 'submitting while paused only buries the text further');
      expect(store.queuedPrompts.length, 1);
    });

    test('the conversation state is stalled, neither working nor idle',
        () async {
      // Both the connection pill and the drawer dot resolve through this one
      // getter, so this is where "it looks busy" is decided.
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.activeSessionState, 'stalled',
          reason: 'a spinner over a conversation that cannot run is the exact '
              'state that made this bug unreadable on the phone');
      gw.running = true;
      gw.pending = [
        ...stalled,
        {'admission_id': 'adm-live', 'status': 'started', 'sequence': 7,
         'execution_generation': 42, 'text': 'a new turn', 'input_id': 'in-7'},
      ];
      // The host republishes its admission list when it claims a turn
      // (`session_authority.py::_publish_pending`), so this app learns of the
      // live turn the same way the real one does.
      gw.publishPending();
      await reconcile();
      expect(store.streaming, isTrue);
      expect(store.activeSessionState, 'working',
          reason: 'once a turn is actually running, the pause is not a lie to '
              'paint over');
    });

    test('a live turn outranks an admission list that has not caught up',
        () async {
      // The list is the host's answer and it can lag the relay. Hiding a
      // running turn behind a stale copy would trade one wrong indicator for
      // another, which is the over-fix this rule guards against.
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      expect(store.activeSessionState, 'stalled');
      gw.running = true;
      gw.pending = [
        ...stalled,
        {'admission_id': 'adm-live', 'status': 'started', 'sequence': 7,
         'execution_generation': 42, 'text': 'a new turn', 'input_id': 'in-7'},
      ];
      await reconcile();
      expect(store.streaming, isTrue,
          reason: 'active_list says working, and that outranks the list this '
              'app is still holding');
      expect(store.activeSessionState, 'working');
    });

    test('the drawer dot for a paused conversation is not a working spinner',
        () async {
      await boot(pending: [
        stalled.first,
        {'admission_id': 'adm-after', 'status': 'queued', 'sequence': 6,
         'text': 'later', 'input_id': 'in-6'},
      ]);
      await store.resumeSession('stored-1');
      expect(gw.activeStatus, 'starting');
      await reconcile();
      expect(store.sessionDotState('stored-1'), 'stalled',
          reason: 'active_list cannot express the pause, so the dot would '
              'otherwise render this conversation as busy');
    });
  });

  group('retire: the phone can discard the lost turn', () {
    test('the discard sends exactly the contract param set, with the ROW fence',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      final ok = await store.discardLostAdmission();
      expect(ok, isTrue);
      final sent = gw.lastCall('prompt.resolve_unknown')!;
      expect(sent.keys.toSet(), {'session_id', 'admission_id', 'execution_generation'},
          reason: 'closed contract: `session_controls.py::resolve_unknown` '
              'refuses any extra or missing key with invalid_params');
      expect(sent['session_id'], 'live-1',
          reason: 'the live sid; the stored key is refused');
      expect(sent['admission_id'], lostId);
      expect(sent['execution_generation'], 9,
          reason: 'the row generation, never the snapshot execution_generation '
              'of 41');
    });

    test('success clears the card and pulls the transcript back', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      final before = gw.countOf('session.history');
      expect(await store.discardLostAdmission(), isTrue);
      expect(store.pausedOnLostTurn, isFalse);
      expect(store.lostAdmission, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gw.countOf('session.history'), greaterThan(before),
          reason: 'resolving writes an assistant boundary row saying the turn '
              'was lost (`_admission_owner.py`); the user should see it');
    });

    test('stale_generation is retried once against a fresh resume, then stops',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.refusals.add('stale_generation');
      gw.refusals.add('stale_generation');
      final ok = await store.discardLostAdmission();
      expect(ok, isFalse);
      expect(gw.countOf('prompt.resolve_unknown'), 2,
          reason: 'one retry with the value a fresh resume revealed, and no '
              'more; mirroring interrupt()');
      expect(gw.countOf('session.resume'), greaterThanOrEqualTo(2),
          reason: 'the retry must re-read the fence, not reuse it');
      expect(store.pausedOnLostTurn, isTrue,
          reason: 'the escape control stays on screen');
    });

    test('not_found clears the card without retrying', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.refusals.add('not_found');
      final ok = await store.discardLostAdmission();
      expect(ok, isFalse);
      expect(gw.countOf('prompt.resolve_unknown'), 1);
      expect(store.pausedOnLostTurn, isFalse,
          reason: 'the row is gone; keeping a Discard button for a row that '
              'does not exist is its own kind of lie');
    });

    test('a host without the verb keeps the card and says where to go instead',
        () async {
      await boot(pending: stalled, refuseVerbs: true);
      await store.resumeSession('stored-1');
      final ok = await store.discardLostAdmission();
      expect(ok, isFalse);
      expect(gw.countOf('prompt.resolve_unknown'), 1,
          reason: 'no retry against a refusal that cannot change');
      expect(store.pausedOnLostTurn, isTrue);
      expect(
          store.notifications.any((n) =>
              n.text.toLowerCase().contains('desktop') ||
              n.detail.toLowerCase().contains('desktop')),
          isTrue,
          reason: 'the user still needs to know where the control is');
    });

    test('a double tap sends one request', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      final a = store.discardLostAdmission();
      final b = store.discardLostAdmission();
      final results = await Future.wait([a, b]);
      expect(results.where((r) => r).length, lessThanOrEqualTo(1));
      expect(gw.countOf('prompt.resolve_unknown'), 1);
    });

    test('a lost row with no fence is never sent, and says why', () async {
      await boot(pending: [
        {...stalled.first, 'execution_generation': null},
      ]);
      await store.resumeSession('stored-1');
      expect(store.pausedOnLostTurn, isTrue);
      final ok = await store.discardLostAdmission();
      expect(ok, isFalse);
      expect(gw.countOf('prompt.resolve_unknown'), 0,
          reason: 'the handler fences on an int generation; sending null or a '
              'guess wastes a refusal and teaches nothing');
      expect(store.notifications, isNotEmpty);
    });

    test('nothing discards automatically, however many times it is seen',
        () async {
      await boot(pending: stalled);
      for (var i = 0; i < 3; i++) {
        await store.resumeSession('stored-1');
      }
      gw.publishPending();
      await store.send('anything');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gw.countOf('prompt.resolve_unknown'), 0,
          reason: 'the gateway and the ACP client both require an operator to '
              'acknowledge a lost turn; this app must never do it silently');
      expect(store.pausedOnLostTurn, isTrue);
    });

    test('a queued follower is cancelled with prompt.cancel alone, and an '
        'unknown_execution answer re-triages rather than being shown', () async {
      await boot(pending: [
        stalled.first,
        {'admission_id': 'adm-after', 'status': 'queued', 'sequence': 6,
         'text': 'later', 'input_id': 'in-6'},
      ]);
      await store.resumeSession('stored-1');
      // The row went unknown under us between the read and the tap.
      gw.pending = [
        stalled.first,
        {...gw.pending[1], 'status': 'unknown', 'execution_generation': 11},
      ];
      final ok = await store.cancelServerAdmission('adm-after');
      expect(ok, isTrue,
          reason: 'the app re-triaged to resolve_unknown with the fresh fence');
      final sent = gw.lastCall('prompt.resolve_unknown')!;
      expect(sent['admission_id'], 'adm-after');
      expect(sent['execution_generation'], 11);
      expect(store.statusLine, isNot(contains('unknown_execution')),
          reason: 'the gateway\'s reason word is not a user-facing message');
    });

    test('cancelling a queued row sends only session_id and admission_id',
        () async {
      await boot(pending: const [
        {'admission_id': 'adm-q', 'status': 'queued', 'sequence': 6,
         'text': 'later', 'input_id': 'in-6'},
      ]);
      await store.resumeSession('stored-1');
      final ok = await store.cancelServerAdmission('adm-q');
      expect(ok, isTrue);
      final sent = gw.lastCall('prompt.cancel')!;
      expect(sent.keys.toSet(), {'session_id', 'admission_id'},
          reason: 'PromptCancelParams is closed too');
    });

    test('a transport failure keeps the card tappable', () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.changeStateForTest(GwConnectionState.closed);
      final ok = await store.discardLostAdmission();
      gw.changeStateForTest(GwConnectionState.open);
      expect(ok, isFalse);
      expect(store.pausedOnLostTurn, isTrue);
      expect(gw.countOf('prompt.resolve_unknown'), 0,
          reason: 'do not spend a request on a socket that is not open');
      expect(await store.discardLostAdmission(), isTrue,
          reason: 'and the control must work once the socket returns');
    });

    test('the row is resolved from the store at tap time, not a stale widget copy',
        () async {
      await boot(pending: stalled);
      await store.resumeSession('stored-1');
      gw.pending = [
        {...stalled.first, 'admission_id': 'adm-newer', 'execution_generation': 15},
      ];
      final ok = await store.discardLostAdmission(admissionId: 'adm-newer');
      expect(ok, isTrue);
      final sent = gw.lastCall('prompt.resolve_unknown')!;
      expect(sent['execution_generation'], 15,
          reason: 'a captured copy would send a dead row\'s fence');
    });
  });

  group('the card the user actually sees', () {
    testWidgets('it names the state, what is blocked, and the way out',
        (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: LostTurnCard(
            visible: true,
            lostText: 'summarize the linked thread',
            queuedBehind: 2,
            onDiscard: () => taps++,
          ),
        ),
      ));
      expect(find.text('This conversation is paused'), findsOne);
      expect(find.textContaining('A turn was lost when the gateway restarted'),
          findsOne);
      expect(find.textContaining('2 of your messages are waiting behind it'),
          findsOne,
          reason: 'the user needs to know their own later messages are still '
              'there, not gone');
      expect(find.textContaining('summarize the linked thread'), findsOne,
          reason: 'naming the dead turn is what tells the user WHICH message '
              'to send again');
      expect(find.textContaining('does not delete anything'), findsOne,
          reason: 'the fear at that button is losing the message; the card has '
              'to answer it where the button is');
      expect(find.text('Discard lost turn'), findsOne);
      await tester.tap(find.text('Discard lost turn'));
      expect(taps, 1);
    });

    testWidgets('in flight it cannot be tapped twice', (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: LostTurnCard(visible: true, busy: true, onDiscard: () => taps++),
        ),
      ));
      expect(find.text('Discarding…'), findsOne);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull);
      await tester.tap(find.text('Discarding…'), warnIfMissed: false);
      expect(taps, 0);
    });

    testWidgets('a paused conversation shows it; an unpaused one shows nothing',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(children: [
            const LostTurnCard(visible: false),
            LostTurnCard(visible: true, onDiscard: () {}),
          ]),
        ),
      ));
      expect(find.text('This conversation is paused'), findsOne,
          reason: 'exactly one card, and only for the conversation that is '
              'actually blocked');
      expect(find.text('Discard lost turn'), findsOne);
    });

    testWidgets('a lost row with no stored text still gets the card',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: LostTurnCard(visible: true)),
      ));
      expect(find.text('This conversation is paused'), findsOne);
      expect(find.textContaining('It was working on'), findsNothing,
          reason: 'no empty quotation marks when the host sent no text');
      expect(find.textContaining('waiting behind it'), findsNothing);
      expect(find.text('Discard lost turn'), findsOne);
    });
  });

  group('mounted in the conversation, where the user actually hits the wall',
      () {
    // A store method that knows the state is not a fix until the screen offers
    // the control: these drive HomeScreen, the way round 42 and 67 do.
    Future<void> open(WidgetTester tester,
        {List<Map<String, dynamic>>? pending}) async {
      tester.view.physicalSize = const Size(1260, 2700);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      gw = AuthorityGateway();
      if (pending != null) gw.pending = pending;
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

    testWidgets('a stalled conversation shows the card and its way out',
        (tester) async {
      await open(tester, pending: stalled);
      expect(store.pausedOnLostTurn, isTrue);
      expect(find.text('This conversation is paused'), findsOne,
          reason: 'the transcript is empty here, so this also proves the card '
              'is NOT hidden behind an empty or loading transcript');
      expect(find.text('Discard lost turn'), findsOne);
      expect(find.byType(WorkingPulse), findsNothing,
          reason: 'a spinner tells the user the gateway is still working on a '
              'turn that died in a restart');
    });

    testWidgets('the button reaches the wire with the row fence, and the card '
        'goes away', (tester) async {
      await open(tester, pending: stalled);
      await tester.tap(find.text('Discard lost turn'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final sent = gw.lastCall('prompt.resolve_unknown');
      expect(sent, isNotNull,
          reason: 'UI dispatch, not just a store method: this is the call the '
              'phone could not make before');
      final sentParams = sent ?? const <String, dynamic>{};
      expect(sentParams['session_id'], 'live-1');
      expect(sentParams['admission_id'], lostId);
      expect(sentParams['execution_generation'], 9);
      expect(store.pausedOnLostTurn, isFalse);
      expect(find.text('Discard lost turn'), findsNothing);
    });

    testWidgets('an unblocked conversation shows nothing', (tester) async {
      await open(tester, pending: const []);
      expect(find.text('This conversation is paused'), findsNothing);
      expect(store.activeSessionState, isNot('stalled'));
    });
  });

  group('the model parses like the gateway writes it', () {
    test('rows without an admission_id are skipped, and a non-list is empty',
        () {
      final rows = ServerPendingAdmission.parseList([
        {'status': 'unknown'},
        {'admission_id': 'ok-1', 'status': 'queued'},
        'junk',
      ]);
      expect(rows.map((r) => r.admissionId), ['ok-1']);
      expect(ServerPendingAdmission.parseList('nope'), isEmpty);
      expect(ServerPendingAdmission.parseList(null), isEmpty);
    });

    test('an unknown row is recognised and its fence read as an int', () {
      final rows = ServerPendingAdmission.parseList([
        {'admission_id': 'a', 'status': 'unknown', 'execution_generation': 9.0},
      ]);
      expect(rows.single.status, ServerPendingAdmission.statusUnknown);
      expect(rows.single.executionGeneration, 9);
      expect(rows.single.lost, isTrue);
    });
  });
}
