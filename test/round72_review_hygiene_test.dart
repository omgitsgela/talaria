import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/gateway/http_service.dart';
import 'package:talaria/src/media/attachment_cache.dart';
import 'package:talaria/src/store/chat_store.dart';
import 'package:talaria/src/widgets/activity_panel.dart';

/// Round 72: the review findings from the 1.6.0 hydration round.
///
/// An advisory review of `fd6ba1e` reported eleven defects in the code that
/// shipped in that round (its own transcript is in the agent's delegation
/// cache). Every material claim below was re-read in source before being acted
/// on, and each test names the file it is about.
///
/// Gateway / desktop anchors used by these tests:
///   * a child's terminal outcome reaches this client either as a relay
///     `subagent.complete` frame (`tui_gateway/tool_progress.py`,
///     `_subagent_payload`) or as a roster row in a terminal word
///     (`tui_gateway/methods_subagents.py`, `SubagentListResult`). A word like
///     `interrupted` is in `SubagentActivity.terminalStatuses`, so it is an
///     outcome, and `models.dart`'s `failed` set does not contain it.
///   * `GET /api/media` answers 404 / 413 / 415 / 401-403 distinctly
///     (`hermes_cli/web_routers/files.py::get_media`), and `http_service.dart`
///     keeps `status` precisely so those verdicts can be told apart.
///   * `AttachmentCache` is bounded (`attachment_cache.dart`: 16 entries), so a
///     hydration pass can push out a photo an earlier pass fetched.

final _cfg = GatewayConfig(url: 'http://localhost:1', token: 'dash-token');

const _pngB64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

String imgPath(int n) => '/home/user/.hermes/images/upload_$n.png';

/// The authority's roster, faithful enough to interleave reads against it.
class ReviewGateway extends GatewayClient {
  ReviewGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _requests = StreamController<ServerRequest>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  List<Map<String, dynamic>>? subagentRows = const <Map<String, dynamic>>[];
  List<Map<String, dynamic>> delegations = const <Map<String, dynamic>>[];
  Map<String, List<Map<String, dynamic>>> subagentRowsBySid = const {};

  /// Held `subagent.list` replies, consumed in call order.
  final List<Completer<void>> subagentHolds = <Completer<void>>[];
  int _holdUsed = 0;

  /// Make the next `subagent.list` fail as if the read never landed.
  int failListTimes = 0;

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

  int countOf(String method) => calls.where((c) => c.$1 == method).length;

  Map<String, dynamic> _snapshot(String liveId, String storedId,
          List<Map<String, dynamic>> messages) =>
      {
        'session_id': liveId,
        'stored_session_id': storedId,
        'subscription_id': 'sub-1',
        'authority_epoch': 3,
        'revision': 0,
        'execution_generation': 41,
        'replay_epoch': 1,
        'last_sequence': 7,
        'messages': messages,
        'message_count': messages.length,
        'running': false,
        'pending': const <Object>[],
        'info': {'model': 'test-model', 'yolo': false},
      };

  /// Rows `session.resume` answers per STORED id.
  Map<String, List<Map<String, dynamic>>> rowsByStored = const {};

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
        return _snapshot('live-1', 'stored-1', const []);
      case 'session.resume':
        final stored = (params['session_id'] ?? '').toString();
        final n = stored.replaceAll('stored-', '');
        return _snapshot('live-$n', stored, rowsByStored[stored] ?? const []);
      case 'config.set':
        return const {'value': ''};
      case 'config.get':
        return const {'value': '1', 'display': 'show'};
      case 'subagent.list':
        if (failListTimes > 0) {
          failListTimes--;
          throw GatewayError('boom', code: 4001, method: 'subagent.list');
        }
        if (_holdUsed < subagentHolds.length) {
          await subagentHolds[_holdUsed++].future;
        }
        final asked = (params['session_id'] ?? '').toString();
        final rows = subagentRowsBySid[asked] ?? subagentRows;
        if (rows == null) {
          throw GatewayError('unknown method subagent.list',
              code: -32601, method: 'subagent.list');
        }
        return {'subagents': rows, 'delegations': delegations};
      case 'prompt.submit':
        return const {'status': 'accepted'};
      default:
        return const <String, dynamic>{};
    }
  }
}

/// `GET /api/media`, faithful to `files.py::get_media` plus the transport
/// failures that are NOT the host's answer.
class MediaEndpoint {
  final requests = <http.Request>[];
  Map<String, int> failWith = const {};

  /// Paths the read never reaches the host for (a dead socket, a hung dial).
  Set<String> throwFor = const {};

  int get mediaCalls => requests.where((r) => r.url.path == '/api/media').length;
  List<String> mediaPaths() => requests
      .where((r) => r.url.path == '/api/media')
      .map((r) => r.url.queryParameters['path'] ?? '')
      .toList();
  int asksFor(String path) => mediaPaths().where((p) => p == path).length;

  MockClient get client => MockClient((req) async {
        requests.add(req);
        final path = req.url.queryParameters['path'] ?? '';
        if (throwFor.contains(path)) {
          throw const SocketException('no route to host');
        }
        final status = failWith[path];
        if (status != null) {
          return http.Response(jsonEncode({'detail': 'no'}), status);
        }
        return http.Response(
            jsonEncode({'data_url': 'data:image/png;base64,$_pngB64'}), 200,
            headers: {'content-type': 'application/json'});
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ReviewGateway gw;
  late MediaEndpoint media;
  late ChatStore store;
  final created = <ChatStore>[];

  void emitLive(String type, Map<String, dynamic> data) => gw.pushed.add(
      GatewayEvent(type: type, sessionId: store.activeSessionId, payload: data));

  Future<void> boot(
      {List<Map<String, dynamic>>? subagentRows,
      Map<String, List<Map<String, dynamic>>> rows = const {},
      Duration? pollInterval,
      bool withSettle = true}) async {
    SharedPreferences.setMockInitialValues({});
    AttachmentCache.clear(); // process-global; a stale hit would fake a pass
    gw = ReviewGateway();
    if (subagentRows != null) gw.subagentRows = subagentRows;
    gw.rowsByStored = rows;
    media = MediaEndpoint();
    store = ChatStore(
        config: _cfg, client: gw, http: GatewayHttp(_cfg, client: media.client));
    if (pollInterval != null) store.subagentPollInterval = pollInterval;
    created.add(store);
    await store.connect();
    if (withSettle) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Map<String, dynamic> photoRow(int n) => {
        'role': 'user',
        'content': 'photo $n\n@image:${imgPath(n)}',
      };

  tearDown(() {
    for (final s in created) {
      if (!s.isDisposed) s.dispose();
    }
    created.clear();
  });

  group('the roster keeps its own house in order', () {
    test('a completion that lands after the host stopped listing the child '
        'retires the "nobody said how it ended" note', () async {
      // F2. `chat_store::_applySubagentEvent` cleared `endedWithoutVerdict` and
      // `note` for every frame EXCEPT `subagent.complete` — the one frame that
      // is a report of the outcome. A child settled on absence and then heard
      // about carried the absence wording for the rest of the session.
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      emitLive('subagent.start', {
        'subagent_id': 'child-late',
        'goal': 'Late child',
        'status': 'running',
      });
      gw.subagentRows = const <Map<String, dynamic>>[];
      await store.refreshSessionSubagents();
      final settledOnAbsence = store.subagents.firstWhere((s) => s.id == 'child-late');
      expect(settledOnAbsence.endedWithoutVerdict, isTrue,
          reason: 'the roster stopped listing it, so its outcome is unknown');

      emitLive('subagent.complete', {
        'subagent_id': 'child-late',
        'status': 'completed',
        'summary': 'all done',
      });

      final row = store.subagents.firstWhere((s) => s.id == 'child-late');
      expect(row.settled, isTrue);
      expect(row.endedWithoutVerdict, isFalse,
          reason: 'the outcome WAS reported after the roster forgot it; the '
              'panel may not keep saying it was not');
      expect(row.note, isEmpty,
          reason: 'the absence note contradicts the frame that just arrived');
    });

    testWidgets('a child the host reported as interrupted does not wear a '
        'completion check', (tester) async {
      // F11. `SubagentActivity.terminalStatuses` includes interrupted /
      // cancelled / stopped / dismissed, while `failed` covers only
      // failed|error|timeout, and `_SubagentRow` passes `failed: item.failed`.
      // Every other terminal word fell through to Icons.check_circle.
      await boot(subagentRows: const [
        {'subagent_id': 'child-cut', 'goal': 'Cut child', 'status': 'interrupted'}
      ], withSettle: false);
      await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: ActivityPanel(store: store))));
      expect(find.text('1 delegated task'), findsOne);
      expect(find.byIcon(Icons.check_circle), findsNothing,
          reason: 'interrupted is an ending, not a success');
      expect(find.byIcon(Icons.error), findsOne);
      expect(find.textContaining('interrupted'), findsOne,
          reason: 'the host\'s own word stays visible');
    });

    test('a live child frame arms the roster watch', () async {
      // F4. `_applySubagentEvent` ended at `_pruneActivity(); _notify();` and
      // never called `_syncSubagentPolling()`, while `_syncSubagentPolling`'s
      // `localRunning` clause exists precisely to treat a locally-running row
      // as evidence. A child known only from the relay went unwatched.
      await boot(subagentRows: const <Map<String, dynamic>>[],
          pollInterval: const Duration(milliseconds: 40));
      emitLive('subagent.start', {
        'subagent_id': 'child-live',
        'goal': 'Live child',
        'status': 'running',
      });
      expect(store.subagentPollArmedForTest, isTrue,
          reason: 'a row this app believes is running has to be reconciled '
              'against the host roster during the turn');
      gw.subagentRows = const [
        {'subagent_id': 'child-live', 'goal': 'Live child', 'status': 'running'}
      ];
      final at = gw.countOf('subagent.list');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('subagent.list'), greaterThan(at),
          reason: 'armed means it actually asks');
    });

    test('a socket that cannot answer cancels the roster watch', () async {
      // F5. `_onState` re-armed only the PROCESS poll, so the roster timer kept
      // firing (harmlessly, through the state guard) for the life of the phone.
      await boot(
          subagentRows: const [
            {'subagent_id': 'child-net', 'goal': 'Net child', 'status': 'running'}
          ],
          pollInterval: const Duration(milliseconds: 40));
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(store.subagentPollArmedForTest, isTrue);
      final at = gw.countOf('subagent.list');
      gw.changeState(GwConnectionState.reconnecting);
      expect(store.subagentPollArmedForTest, isFalse,
          reason: 'the poll belongs to an open socket; a timer that survives '
              'an outage is a leak the round-69 test never saw because the '
              'read early-returns on state');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gw.countOf('subagent.list'), at);
      gw.changeState(GwConnectionState.open);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(store.subagentPollArmedForTest, isTrue,
          reason: 'the host still lists a running child, so the watch resumes');
    });

    test('a roster read issued before a re-resume cannot freeze every later '
        'read for that conversation', () async {
      // F3. `_resetTrackedStatus` zeroed `_subagentReadSeq`/`_subagentAppliedSeq`
      // while an old read was still in flight. The old read kept its higher
      // token, applied LAST, and raised the applied watermark so every genuine
      // later read failed the freshness guard.
      await boot(subagentRows: const [
        {'subagent_id': 'child-old', 'goal': 'Old answer', 'status': 'running'}
      ]);
      await store.resumeSession('stored-1');
      // Three clean reads, so the token has climbed.
      gw.subagentRows = const [
        {'subagent_id': 'child-1', 'goal': 'One', 'status': 'running'}
      ];
      await store.refreshSessionSubagents();
      gw.subagentRows = const [
        {'subagent_id': 'child-2', 'goal': 'Two', 'status': 'running'}
      ];
      await store.refreshSessionSubagents();

      // Now a read that is still in flight when the conversation is re-resumed.
      gw.subagentHolds.add(Completer<void>());
      gw.subagentRows = const [
        {'subagent_id': 'child-stale', 'goal': 'Slow answer', 'status': 'running'}
      ];
      unawaited(store.refreshSessionSubagents());
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.subagentRows = const [
        {'subagent_id': 'child-fresh', 'goal': 'Fresh answer', 'status': 'running'}
      ];
      await store.resumeSession('stored-1', silent: true);
      expect(store.subagents.any((s) => s.id == 'child-fresh'), isTrue);

      gw.subagentHolds.last.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.subagents.any((s) => s.id == 'child-stale'), isFalse,
          reason: 'an answer issued before the re-resume is stale for this '
              'conversation and must not paint over the fresh one');

      // And the roster must keep updating afterwards.
      gw.subagentRows = const [
        {'subagent_id': 'child-after', 'goal': 'After', 'status': 'running'}
      ];
      await store.refreshSessionSubagents();
      expect(store.subagents.any((s) => s.id == 'child-after'), isTrue,
          reason: 'a stale answer must not raise a watermark that silences '
              'every later read for this conversation');
    });

    test('a conversation whose opening roster read failed is asked again',
        () async {
      // F6. The failure path bumped the counter and re-synced polling, which
      // cancels everything when nothing is running and nothing was ever
      // answered; `sessions.changed` only re-asks when rows already exist. One
      // transient failure left the panel empty for the whole turn.
      await boot(subagentRows: const [
        {'subagent_id': 'child-retry', 'goal': 'Retry child', 'status': 'running'}
      ]);
      gw.failListTimes = 1;
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.subagents.where((s) => s.id == 'child-retry'), isEmpty,
          reason: 'the opening read failed, so nothing is on screen yet');

      final at = gw.countOf('subagent.list');
      emitLive('message.start', const <String, dynamic>{});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(gw.countOf('subagent.list'), greaterThan(at),
          reason: 'a turn boundary is a discovery point when the roster has '
              'never answered');
      expect(store.subagents.any((s) => s.id == 'child-retry'), isTrue);
    });

    test('children nobody reported an outcome for can be pruned, and never '
        'push out live ones', () async {
      // F7. `_pruneActivity` removed only `settled` rows, but an absence-settled
      // row is neither running, settled nor pending (`models.dart`), so it could
      // never be removed: the map, the header count and memory grew per switch,
      // and the prunable rows were the genuinely finished ones.
      await boot(subagentRows: const <Map<String, dynamic>>[]);
      for (var i = 0; i < 30; i++) {
        emitLive('subagent.start', {
          'subagent_id': 'gone-$i',
          'goal': 'Gone $i',
          'status': 'running',
        });
      }
      gw.subagentRows = const <Map<String, dynamic>>[];
      await store.refreshSessionSubagents();
      // The rows are over without a verdict, so they are prunable now: the map
      // is held to its budget by the settle itself instead of only by rows that
      // happened to carry a terminal word.
      expect(store.subagents.length, lessThanOrEqualTo(24));
      expect(store.subagents.every((s) => s.endedWithoutVerdict), isTrue);

      gw.subagentRows = List.generate(
          10,
          (i) => {
                'subagent_id': 'live-$i',
                'goal': 'Live $i',
                'status': 'running'
              });
      await store.refreshSessionSubagents();
      expect(store.subagents.length, lessThanOrEqualTo(24),
          reason: 'a bound that only counts finished rows is not a bound');
      for (var i = 0; i < 10; i++) {
        expect(store.subagents.any((s) => s.id == 'live-$i'), isTrue,
            reason: 'the rows still running are the ones that must survive');
      }
    });
  });

  group('photos come back, and are described truthfully', () {
    test('the photos on screen are loaded before the ones above them',
        () async {
      // F9. `_doRefreshTranscriptImages` walked `_messages` forward, i.e. oldest
      // first, while the transcript is reversed: past the cap, the images the
      // user can actually see were the ones left as "Image unavailable".
      await boot(rows: {
        'stored-1': [
          for (var n = 1; n <= 20; n++) photoRow(n),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final asked = media.mediaPaths();
      expect(asked.length, 12, reason: 'one pass is capped');
      final newestFirst = [for (var n = 20; n >= 9; n--) imgPath(n)];
      expect(asked.toSet(), newestFirst.toSet(),
          reason: 'the visible end of a reversed transcript is the end that '
              'needs bytes');
    });

    test('a photo whose bytes were evicted from the cache is asked for again',
        () async {
      // F8. `AttachmentCache` holds 16 entries; a pass can push out a photo an
      // earlier pass fetched, and `_imageTried` blocked any re-read for the life
      // of the connection, so the bubble fell back to "Image unavailable" for
      // good.
      await boot(rows: {
        'stored-1': [
          for (var n = 1; n <= 20; n++) photoRow(n),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final firstPass = media.mediaPaths().toList();
      expect(firstPass.length, 12);
      await store.refreshTranscriptImages();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await store.refreshTranscriptImages();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      // 20 reads into a 16-entry cache pushes out the four oldest. The proof of
      // the fix is on the RPC side: something had to be asked a SECOND time.
      final reAsked = firstPass.where((p) => media.asksFor(p) > 1).toList();
      expect(reAsked, isNotEmpty,
          reason: 'an evicted photo is not a photo the host lost, so the pass '
              'has to ask for it again instead of leaving "Image unavailable"');
      expect(AttachmentCache.bytesFor(firstPass.first), isNotNull,
          reason: 'and the row ends up with its picture back');
    });

    test('the host saying "not here" is not re-asked, and a read that never '
        'reached the host is', () async {
      // F8 boundary: the asked-once rule must stop a download loop, not make a
      // transient failure permanent.
      await boot(rows: {
        'stored-1': [photoRow(1), photoRow(2)]
      });
      media.failWith = {imgPath(1): 404};
      media.throwFor = {imgPath(2)};
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await store.refreshTranscriptImages();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(media.asksFor(imgPath(1)), 1,
          reason: 'a 404 is the host\'s answer; asking again spends the phone\'s '
              'data for nothing');
      expect(media.asksFor(imgPath(2)), greaterThan(1),
          reason: 'a socket failure is this app\'s problem, not the host\'s');
    });

    test('a recovered connection asks about photos again', () async {
      // F8b. `_resetImageHydration()` ran at connect/reauth but not at the
      // reconnect boundary, so images whose reads failed during an outage stayed
      // burned for the rest of the connection.
      await boot(rows: {
        'stored-1': [photoRow(1)]
      });
      media.failWith = {imgPath(1): 404};
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(media.asksFor(imgPath(1)), 1);

      gw.changeState(GwConnectionState.reconnecting);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      gw.changeState(GwConnectionState.open);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(media.asksFor(imgPath(1)), greaterThan(1),
          reason: 'a new connection may face different files, the same rule '
              'connect() already follows');
    });

    test('the diagnostics line names the verdict the host actually gave',
        () async {
      // F10. `MediaBytes` carries `status`/`detail` so 404 / 413 / 415 /
      // 401-403 / a transport failure can be told apart, and the store folded
      // all of them into `_imageUnavailable++` printed as "unavailable on the
      // host" — the exact evidence inversion the class doc warns about.
      await boot(rows: {
        'stored-1': [photoRow(1), photoRow(2)]
      });
      media.failWith = {imgPath(1): 404};
      media.throwFor = {imgPath(2)};
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final line = store.imagesDiagnostics;
      expect(line, isNot(startsWith('photos:')),
          reason: 'Settings already labels the line "transcript photos"');
      expect(line, contains('not on the host'));
      expect(line, contains('could not be read'),
          reason: 'a read that never reached the host must not be reported as '
              'the host not having the file');
      expect(line, isNot(contains('unavailable on the host')));
    });

    test('photos still waiting to be asked are counted', () async {
      // F9b. With more refs than one pass reads, "12 shown of 12 asked" hid the
      // ones no pass had touched.
      await boot(rows: {
        'stored-1': [
          for (var n = 1; n <= 20; n++) photoRow(n),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final line = store.imagesDiagnostics;
      expect(line, contains('8'), reason: '20 refs, 12 asked');
      expect(line, contains('not asked yet'));
    });
  });

  group('the diagnostics line says what is live', () {
    test('ended children are not counted as live work', () async {
      // Minor finding: Settings printed `subagents.length` under "live work on
      // screen", so a panel full of finished rows claimed live work.
      await boot(subagentRows: const [
        {'subagent_id': 'a', 'goal': 'A', 'status': 'running'},
        {'subagent_id': 'b', 'goal': 'B', 'status': 'running'},
        {'subagent_id': 'c', 'goal': 'C', 'status': 'completed'},
        {'subagent_id': 'd', 'goal': 'D', 'status': 'interrupted'},
      ]);
      await store.resumeSession('stored-1');
      expect(store.subagents.length, 4);
      expect(store.liveWorkDiagnostics, contains('2 of 4'),
          reason: 'the line answers "is anything running", not "how many rows '
              'does this app remember"');
    });
  });

  test('a canonical gateway reports no failed delegations, and the app says so',
      () async {
    // F1, pinned rather than fixed: the authority's `subagent.list` projection
    // returns `delegations: []` unconditionally
    // (`gateway/session_ancillary.py:267-268`), and only the legacy sidecar
    // handler populates it (`tui_gateway/methods_subagents.py:150-158`). The app
    // must not pretend otherwise, and must not invent a row.
    await boot(subagentRows: const <Map<String, dynamic>>[]);
    gw.delegations = const <Map<String, dynamic>>[];
    await store.resumeSession('stored-1');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(store.subagents, isEmpty,
        reason: 'the canonical answer carries an empty failed-delegations list; '
            'nothing here may fabricate the missing half');
    expect(store.subagentsDiagnostics, contains('0 running of 0'),
        reason: 'and the line must report that this app asked and the host '
            'answered nothing');
  });
}
