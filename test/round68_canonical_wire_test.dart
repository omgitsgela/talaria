import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/models/models.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 68: the app speaks the canonical gateway's verbs.
///
/// The gateway's session authority (`gateway/session_controls.py`) owns these
/// writes now, and the legacy handlers behind `session.*` are unreachable
/// (`tui_gateway/ws_legacy_fallback.py` refuses them). Measured against the
/// live gateway on 2026-12-01:
///   * `prompt.submit` without `submission_id`/`input_id` is refused as
///     invalid_params before admission;
///   * `config.set key=model` is refused as `use_session_mutation_model`;
///   * `session.close/title/set_hidden/compress/workspace.move/image.detach`
///     answer -32601;
///   * `session.list` refuses `limit` > 200 and defaults to scope `live`.
/// A canonical snapshot carries `subscription_id`/`authority_epoch`; a sidecar
/// does not, and the app keeps the legacy spelling for it.
final _cfg = GatewayConfig(url: 'http://localhost:1');

class CGateway extends GatewayClient {
  CGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  Map<String, dynamic> resumeReply = const {};

  /// When set, the retired legacy delete answers -32601 like the authority's
  /// dispatcher does for a verb it does not serve.
  bool refuseLegacyDelete = false;

  /// When set, the canonical stored-scope roster is refused, so only a create
  /// or resume snapshot can teach the app the authority.
  bool legacyRoster = false;

  /// When set, `session.create` answers without the resume snapshot, exactly
  /// like a legacy sidecar.
  bool legacyCreate = false;

  /// When set, the value `config.get key=show_reasoning` reports for the
  /// session (the gateway's live-reasoning switch).
  String? sessionShowReasoning;

  /// When true, `slash.exec` refuses as `unsupported_command` (the verdict a
  /// shared session gives a client-local command), carrying [slashDetail].
  bool refuseSlash = false;
  String? slashDetail;

  /// The generation the live claim reports for `session.steer` (the snapshot
  /// says 3; admitting a turn advances it).
  int steeringGeneration = 3;

  /// 'queued' = accepted into the steer buffer (the wire's word for a landed
  /// steer), 'rejected' = nothing live could take it.
  String steerStatus = 'queued';

  /// When true, the gateway does not serve `session.steer` (a sidecar).
  bool steerUnsupported = false;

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
    calls.add((method, Map<String, dynamic>.from(params)));
    if (method == 'session.delete' && refuseLegacyDelete) {
      throw GatewayError('unknown method: session.delete - not available on '
          'this Hermes backend',
          code: -32601, data: {'reason': 'unknown_method'}, method: method);
    }
    if (method == 'slash.exec' && refuseSlash) {
      throw GatewayError('unsupported_command',
          code: 4001,
          data: {
            'reason': 'unsupported_command',
            if (slashDetail != null) 'detail': slashDetail,
          },
          method: method);
    }
    if (method == 'session.steer') {
      if (steerUnsupported) {
        throw GatewayError('unknown method: session.steer',
            code: -32601, data: {'reason': 'unknown_method'}, method: method);
      }
      if (params['execution_generation'] != steeringGeneration) {
        throw GatewayError('stale_generation',
            code: 4001,
            data: {'reason': 'stale_generation'},
            method: method);
      }
      return {
        'status': steerStatus,
        'text': params['text'],
        'execution_generation': steeringGeneration,
        'authority_epoch': 7,
      };
    }
    if (method == 'session.list' && legacyRoster && params.containsKey('scope')) {
      throw GatewayError('invalid_params',
          code: 4001, data: {'reason': 'invalid_params'}, method: method);
    }
    return switch (method) {
      'session.create' => legacyCreate
          ? <String, dynamic>{'session_id': ''}
          : <String, dynamic>{
              ..._canonicalSnapshot(),
              'session_id': 'rt-new',
              'stored_session_id': 'stored-new',
              'subscription_id': 'sub-new',
              'messages': <Map<String, dynamic>>[],
            },
      'config.get' => params['key'] == 'show_reasoning' &&
              sessionShowReasoning != null
          ? {
              'key': 'show_reasoning',
              'value': sessionShowReasoning,
              'scope': 'session',
            }
          : <String, dynamic>{},
      'config.set' => params['key'] == 'show_reasoning'
          ? {
              'key': 'show_reasoning',
              'value': params['value'],
              'scope': 'session',
            }
          : <String, dynamic>{},
      'session.resume' => resumeReply,
      'session.active_list' => {
          'sessions': [
            {'id': 'rt-r68', 'session_key': 'stored-r68'}
          ]
        },
      'session.list' => {
          'sessions': [
            {
              'session_id': 'stored-r68',
              'id': 'stored-r68',
              'title': 'Canonical roster',
              'source': 'local',
              'started_at': 1.0,
              'message_count': 2,
              'running': false,
              'last_active_at': 2.0,
            }
          ],
          'scope': 'stored',
          'next_cursor': null,
        },
      'image.attach_bytes' => {
          'attached': true,
          'path': '/staged/upload-1.png',
          'mime': 'image/png',
          'name': 'upload-1.png',
          'count': 1,
        },
      'prompt.submit' => {'status': 'streaming'},
      'session.mutate' => {
          'session_id': params['session_id'],
          'operation': params['operation'],
          'revision': 8,
          if (params['operation'] == 'model') 'model': 'gpt-5',
          if (params['operation'] == 'model') 'provider': 'openai',
          if (params['operation'] == 'rename') 'title': 'Renamed',
          if (params['operation'] == 'delete') 'deleted_ids': ['stored-r68'],
        },
      'session.detach' => {
          'session_id': params['session_id'],
          'subscription_id': params['subscription_id'],
          'detached': true,
        },
      'session.stats' => {'context_used': 1, 'context_max': 2},
      _ => <String, dynamic>{},
    };
  }

  void emit(String type, Map<String, dynamic> data,
          {String sid = 'rt-r68'}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  (String, Map<String, dynamic>) last(String method) =>
      calls.lastWhere((c) => c.$1 == method);

  @override
  Future<void> dispose() async {
    await pushed.close();
  }
}

const _stored = 'stored-r68';

/// A canonical snapshot: the fencing fields are what mark the gateway as an
/// authority rather than a sidecar.
Map<String, dynamic> _canonicalSnapshot() => {
      'session_id': 'rt-r68',
      'stored_session_id': _stored,
      'subscription_id': 'sub-r68',
      'authority_epoch': 7,
      'revision': 7,
      'execution_generation': 3,
      'replay_epoch': 'epoch-r68',
      'running': false,
      'message_count': 1,
      'messages': [
        {'role': 'user', 'content': 'hello', 'row_id': 1, 'timestamp': 1.0},
      ],
      'info': {
        'model': 'qwen38',
        'provider': 'local',
        'reasoning_effort': 'high',
        'yolo': false,
      },
    };

Future<ChatStore> _open(CGateway gw) async {
  SharedPreferences.setMockInitialValues({});
  gw.resumeReply = _canonicalSnapshot();
  final store = ChatStore(config: _cfg, client: gw);
  addTearDown(store.dispose);
  await store.connect();
  await store.resumeSession(_stored);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a send carries an admission identity and staged images',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    final held = Uint8List.fromList([1, 2, 3, 4]);
    final ref = await store.attachImageBytes(held, filename: 'photo.png');
    expect(ref, isNotEmpty);

    expect(await store.send('look at this'), isTrue);
    final (_, submit) = gw.last('prompt.submit');
    expect(submit['submission_id'], isA<String>(),
        reason: 'the canonical handler refuses a submit with neither '
            'submission_id nor input_id as invalid_params');
    expect((submit['submission_id'] as String), isNotEmpty);
    expect(submit['attachments'], [
      {'path': ref, 'mime': 'image/png'}
    ], reason: 'staged image bytes reach the model only through `attachments`');
  });

  testWidgets('a model pick is a revision-fenced session mutation',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    final result = await store.setModel('gpt-5 --provider openai');
    final (_, mutate) = gw.last('session.mutate');
    expect(mutate['operation'], 'model');
    expect(mutate['payload'], {'model': 'gpt-5', 'provider': 'openai'});
    expect(mutate['expected_revision'], 7,
        reason: 'the snapshot revision fences the write');
    expect(mutate['expected_generation'], 3);
    expect(mutate['request_id'], isA<String>());
    expect(result.status, SetModelStatus.success);
    expect(store.currentModel, 'gpt-5');
  });

  testWidgets('rename and archive use the canonical metadata mutations',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    await store.setTitle(_stored, 'Renamed');
    final (_, rename) = gw.last('session.mutate');
    expect(rename['operation'], 'rename');
    expect(rename['payload'], {'title': 'Renamed'});

    await store.setHidden(_stored, true);
    final (_, archive) = gw.last('session.mutate');
    expect(archive['operation'], 'archive');
    expect(archive['payload'], {'archived': true});
  });

  testWidgets('delete detaches with the subscription, then mutates delete',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    expect(await store.deleteSession(_stored), isTrue);
    final (_, detach) = gw.last('session.detach');
    expect(detach['subscription_id'], 'sub-r68',
        reason: 'a detach names the subscription, never the stored key');
    final (_, del) = gw.last('session.mutate');
    expect(del['operation'], 'delete');
    expect(del['expected_generation'], 3,
        reason: 'the authority refuses a delete without a generation fence as '
            'invalid_params before it looks at the session');
    expect(del['expected_revision'], 7);
    expect(store.messages, isEmpty,
        reason: 'the committed delete is what clears the screen');
  });

  testWidgets('deleting a row this app never opened reads its fences first',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    // The fence read resolves a different physical row with its own counters.
    gw.resumeReply = {
      'session_id': 'rt-other',
      'stored_session_id': 'other',
      'subscription_id': 'sub-other',
      'authority_epoch': 7,
      'revision': 11,
      'execution_generation': 5,
      'messages': <Map<String, dynamic>>[],
      'info': {'model': 'm'},
    };

    expect(await store.deleteSession('other'), isTrue);
    final (_, fences) = gw.calls.firstWhere((c) =>
        c.$1 == 'session.resume' && c.$2['session_id'] == 'other');
    expect(fences['session_id'], 'other');
    final (_, detach) = gw.last('session.detach');
    expect(detach['session_id'], 'rt-other',
        reason: 'the fence read attaches, so it must detach the same row');
    final (_, del) = gw.last('session.mutate');
    expect(del['session_id'], 'rt-other',
        reason: 'the counters live on the physical row the resume resolved');
    expect(del['expected_generation'], 5);
    expect(del['expected_revision'], 11);
    expect(store.activeSessionId, 'rt-r68',
        reason: 'deleting another row must not close the open conversation');
  });

  testWidgets('the startup create teaches the app the authority', (tester) async {
    // The roster refuses the canonical shape, so only the create snapshot can
    // tell this store what the gateway is. That is the cold-start path that
    // answered `unknown_method` for session.delete.
    final gw = CGateway()..legacyRoster = true;
    SharedPreferences.setMockInitialValues({});
    final store = ChatStore(config: _cfg, client: gw);
    addTearDown(store.dispose);
    await store.connect();
    expect(gw.calls.any((c) => c.$1 == 'session.create'), isTrue);

    gw.resumeReply = {
      ..._canonicalSnapshot(),
      'session_id': 'rt-other',
      'stored_session_id': 'other',
      'subscription_id': 'sub-other',
      'revision': 11,
      'execution_generation': 5,
      'messages': <Map<String, dynamic>>[],
    };
    expect(await store.deleteSession('other'), isTrue);
    expect(gw.calls.where((c) => c.$1 == 'session.delete'), isEmpty,
        reason: 'a create snapshot marks the gateway canonical, so the roster '
            'never reaches for the retired verb');
    final (_, del) = gw.last('session.mutate');
    expect(del['session_id'], 'rt-other');
    expect(del['expected_generation'], 5);
  });

  testWidgets('a delete that meets the retired verb retries as a mutation',
      (tester) async {
    // Even if the protocol belief is stale, a -32601 on the legacy verb means
    // the authority owns it, so the app retries the canonical write instead of
    // showing "unknown method".
    final gw = CGateway()
      ..legacyRoster = true
      ..legacyCreate = true
      ..refuseLegacyDelete = true;
    SharedPreferences.setMockInitialValues({});
    final store = ChatStore(config: _cfg, client: gw);
    addTearDown(store.dispose);
    await store.connect();

    gw.resumeReply = {
      ..._canonicalSnapshot(),
      'session_id': 'rt-other',
      'stored_session_id': 'other',
      'subscription_id': 'sub-other',
      'revision': 11,
      'execution_generation': 5,
      'messages': <Map<String, dynamic>>[],
    };
    expect(await store.deleteSession('other'), isTrue);
    expect(gw.calls.where((c) => c.$1 == 'session.delete').length, 1,
        reason: 'the legacy attempt is made once, then abandoned on -32601');
    final (_, del) = gw.last('session.mutate');
    expect(del['operation'], 'delete');
    expect(del['session_id'], 'rt-other');
    expect(del['expected_generation'], 5);
    expect(del['expected_revision'], 11);
  });

  testWidgets('a canonical gateway never appends the spinner to the trace',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    gw.emit('message.start', const {});
    gw.emit('thinking.delta', {'text': '(ｧ\'ω\') pondering...'});
    gw.emit('reasoning.delta', {'text': 'real thought'});
    await tester.pump();

    final m = store.messages.lastWhere((m) => m.role == 'assistant');
    expect(m.reasoning, 'real thought',
        reason: 'thinking.delta is the CLI spinner on this gateway, not the '
            'model reasoning stream');
  });

  testWidgets('attaching turns on the session reasoning flag', (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    final writes = gw.calls
        .where((c) =>
            c.$1 == 'config.set' && c.$2['key'] == 'show_reasoning')
        .toList();
    expect(writes, isNotEmpty,
        reason: 'an app-created session is not a TUI/Desktop launch, so the '
            'gateway leaves its live reasoning OFF and installs no sink');
    final (_, last) = writes.last;
    expect(last['session_id'], 'rt-r68',
        reason: 'the flag is session-scoped and names the live session');
    expect(last['value'], '1');
    expect(store.showReasoning, isTrue);
  });

  testWidgets('the trace toggle writes the session show_reasoning flag',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    await store.setReasoningDisplay(false);
    final (_, off) = gw.last('config.set');
    expect(off['key'], 'show_reasoning');
    expect(off['value'], '0');
    expect(store.showReasoning, isFalse);

    await store.setReasoningDisplay(true);
    final (_, on) = gw.last('config.set');
    expect(on['value'], '1');
    expect(store.showReasoning, isTrue);
  });

  testWidgets('a session flag of zero hides traces even when the profile shows',
      (tester) async {
    final gw = CGateway()..sessionShowReasoning = '0';
    final store = await _open(gw);
    store.resetModelConfigLoadedForTest();
    await store.loadModelConfig();
    expect(store.showReasoning, isFalse,
        reason: 'the session flag is what the gateway turn actually reads; '
            'the profile display default must not overrule it');
  });

  testWidgets('/new, /stop and /queue act locally instead of being refused',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    final createsBefore =
        gw.calls.where((c) => c.$1 == 'session.create').length;

    final newD = await store.execSlashDispatch('/new');
    expect(newD.output, isEmpty);
    expect(gw.calls.where((c) => c.$1 == 'session.create').length,
        createsBefore + 1,
        reason: '/new opens a conversation; the gateway refuses it by design');

    await store.execSlashDispatch('/stop');
    expect(gw.calls.any((c) => c.$1 == 'session.interrupt'), isTrue,
        reason: '/stop is the local Stop button, not a slash command');

    await store.execSlashDispatch('/queue hello world');
    final (_, submit) = gw.last('prompt.submit');
    expect(submit['text'], 'hello world');

    final modelD = await store.execSlashDispatch('/model');
    expect(modelD.output, isNotEmpty,
        reason: 'bare /model points at Settings instead of being refused');
    final leaked = gw.calls.where((c) {
      if (c.$1 != 'slash.exec') return false;
      final cmd = (c.$2['command'] ?? '').toString();
      return cmd.startsWith('/new') ||
          cmd.startsWith('/stop') ||
          cmd.startsWith('/queue') ||
          cmd.startsWith('/model');
    });
    expect(leaked, isEmpty,
        reason: 'none of these should reach the gateway slash worker; the '
            'only slash.exec traffic is the goal-status read');
  });

  testWidgets('/steer uses the session steer verb with its live generation',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    await store.send('a turn is already running');

    final d = await store.execSlashDispatch('/steer focus on the depth');

    final (_, steer) = gw.last('session.steer');
    expect(steer['text'], 'focus on the depth');
    expect(steer['execution_generation'], 3,
        reason: 'the steer is fenced by the live claim, not by a snapshot '
            'taken before the turn');
    expect(d.output.toLowerCase(), contains('steered'));
    expect(
        gw.calls.where((c) => c.$1 == 'prompt.submit'),
        hasLength(1),
        reason: 'only the original turn is a prompt; the steer is NOT sent as '
            'a queued follow-up (the busy path would run it after the turn)');
  });

  testWidgets('a stale steer generation is re-read once and then lands',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    await store.send('a turn is already running');
    // The claim advanced behind the app, exactly as admitting a turn does.
    gw.steeringGeneration = 4;
    gw.resumeReply = {
      ...gw.resumeReply,
      'execution_generation': 4,
    };

    final d = await store.execSlashDispatch('/steer focus');

    final steers =
        gw.calls.where((c) => c.$1 == 'session.steer').toList();
    expect(steers, hasLength(2), reason: 'one refusal, one retry');
    expect(steers.first.$2['execution_generation'], 3);
    expect(steers.last.$2['execution_generation'], 4);
    expect(d.output.toLowerCase(), contains('steered'));
  });

  testWidgets('a steer nothing live can take is held for after the turn',
      (tester) async {
    final gw = CGateway()..steerStatus = 'rejected';
    final store = await _open(gw);
    await store.send('a turn is already running');

    final d = await store.execSlashDispatch('/steer focus');

    expect(store.queuedPrompts.map((q) => q.text), contains('focus'),
        reason: 'a refused steer must still reach the queue, never vanish');
    expect(d.output.toLowerCase(), contains('queued'));
    expect(gw.calls.where((c) => c.$1 == 'prompt.submit'), hasLength(1));
  });

  testWidgets('a sidecar without the steer verb queues the message',
      (tester) async {
    final gw = CGateway()..steerUnsupported = true;
    final store = await _open(gw);
    await store.send('a turn is already running');

    final d = await store.execSlashDispatch('/steer focus');

    expect(d.output.toLowerCase(), contains('cannot steer'));
    expect(store.queuedPrompts.map((q) => q.text), contains('focus'));
  });

  testWidgets('a refused terminal command explains itself', (tester) async {
    final gw = CGateway()
      ..refuseSlash = true
      ..slashDetail = 'Run `hermes backup --quick` in a terminal.';
    final store = await _open(gw);
    final d = await store.execSlashDispatch('/snapshot');
    expect(d.output, 'Run `hermes backup --quick` in a terminal.',
        reason: 'the gateway attaches the exact replacement; show it');

    gw.slashDetail = null;
    final plain = await store.execSlashDispatch('/hatch');
    expect(plain.output, isNot(contains('slash.exec')));
    expect(plain.output, contains('terminal'));
  });

  testWidgets('compress for an open conversation carries a generation fence',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);

    await store.compressSession();
    final (_, compress) = gw.last('session.mutate');
    expect(compress['operation'], 'compress');
    expect(compress['expected_generation'], 3,
        reason: 'compress is refused without a generation fence too');
  });

  testWidgets('a settled prompt clears a card answered elsewhere',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    gw.emit('approval.request', {
      'prompt_id': 'p-1',
      'execution_generation': 3,
      'choices': ['once', 'deny'],
      'command': 'rm -rf build',
    });
    await tester.pump();
    expect(store.pendingRequest, isNotNull);

    gw.emit('approval.settled', {
      'prompt_id': 'p-1',
      'execution_generation': 3,
    });
    await tester.pump();
    expect(store.pendingRequest, isNull,
        reason: 'the canonical retirement event is *.settled; without it the '
            'card stays and its reply is refused as stale_generation');
  });

  testWidgets('the WS roster asks for stored scope within the page cap',
      (tester) async {
    final gw = CGateway();
    final store = await _open(gw);
    await store.loadSessions();

    final (_, list) = gw.last('session.list');
    expect(list['scope'], 'stored');
    expect(list['limit'], 200,
        reason: 'the canonical handler refuses a limit above 200');
    expect(store.sessions.map((s) => s.id), contains(_stored));
    expect(store.sessions.single.lastActiveAt, 2.0,
        reason: 'canonical rows stamp activity as last_active_at');
  });
}
