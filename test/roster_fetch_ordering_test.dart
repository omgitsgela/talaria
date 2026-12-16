// Roster fetch ordering (round 73).
//
// loadSessions() had no in-flight/sequence guard, so a fetch that STARTED
// first could APPLY last and roll the roster back to the pre-reply order
// until the app was restarted. Every `sessions.changed` fires an unawaited
// loadSessions() (the gateway broadcasts every >=2s with a trailing-edge
// re-fire) while REST paging can take seconds, so overlapping pulls are the
// norm, not the exception. A cold restart runs one uncontended fresh fetch,
// which is why restarting "fixed" it.
//
// These tests gate the races with Completers: the stale answer is genuinely
// in flight and is released only AFTER a newer fetch has applied. Sequential
// happy paths cannot reproduce the defect.
//
// PINNED timestamps: every stamp is computed once at top level and is
// identical in every mock response except the single field under test
// (veteran's last_active). Per-response drift would fire the equality
// detector for the wrong reason and mask the race.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/gateway/http_service.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

final _cfg = GatewayConfig(
    url: 'http://gw.example.internal:9119', bearerToken: 'test-bearer');

final double _now = DateTime.now().millisecondsSinceEpoch / 1000.0;
final double _startedVeteran = _now - 60 * 86400;
final double _startedYoung = _now - 1 * 86400;
final double _youngStamp = _now - 1 * 86400;
final double _veteranStaleStamp = _now - 2 * 86400;
final double _veteranFreshStamp = _now;
// A third, even later truth for the guard-quality test: the guard must
// discard stale answers without disabling subsequent fetches.
final double _veteranLaterStamp = _veteranFreshStamp + 60;
final double _newestStamp = _veteranFreshStamp + 120;
// Widget-test fillers: 30 human rows whose stamps sit BETWEEN young and the
// sunken veteran, so a stale order buries veteran far below the first
// screenful while a correct order still puts it near the top.
final double _fillerStamp = _now - 3 * 86400;
final double _veteranSunkenStamp = _now - 40 * 86400;

Map<String, dynamic> _row(String id, double started, double? lastActive) => {
      'id': id,
      'title': id,
      'started_at': started,
      if (lastActive != null) 'last_active': lastActive,
      'message_count': 5,
      'source': 'cli',
    };

// order=recent BEFORE the reply: young leads, veteran stale.
final _staleRows = [
  _row('young', _startedYoung, _youngStamp),
  _row('veteran', _startedVeteran, _veteranStaleStamp),
];
// order=recent AFTER the reply on the 60-day-old conversation: veteran leads.
final _freshRows = [
  _row('veteran', _startedVeteran, _veteranFreshStamp),
  _row('young', _startedYoung, _youngStamp),
];
// A still later roster: a brand-new conversation outranks veteran.
final _laterRows = [
  _row('newest', _now - 3600, _newestStamp),
  _row('veteran', _startedVeteran, _veteranLaterStamp),
  _row('young', _startedYoung, _youngStamp),
];

http.Response _json(List<Map<String, dynamic>> rows) => http.Response(
    jsonEncode({'sessions': rows, 'total': rows.length}), 200,
    headers: {'content-type': 'application/json'});

class _FakeWs extends GatewayClient {
  _FakeWs() : super(_cfg);
  final rosterGate = Completer<void>();
  final rosterStarted = Completer<void>();
  bool gateRoster = false;
  List<Map<String, dynamic>> wsRows = [];

  @override
  GwConnectionState get state => GwConnectionState.open;
  @override
  Stream<GatewayEvent> get events => const Stream.empty();
  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Future<void> connect({bool isReconnect = false}) async {}
  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    if (method == 'session.list' && params['limit'] != 1) {
      if (gateRoster) {
        if (!rosterStarted.isCompleted) rosterStarted.complete();
        await rosterGate.future;
      }
      return {'sessions': wsRows};
    }
    // The one-row protocol probe: no scope echo -> legacy verbs.
    return {'sessions': []};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('RACE 1: stale REST fetch applying last rolls the roster back',
      () async {
    final aStarted = Completer<void>();
    final aGate = Completer<void>();
    var httpCalls = 0;
    final mock = MockClient((req) async {
      httpCalls++;
      if (httpCalls == 1) {
        // Fetch A: read its page BEFORE the reply committed; hold the answer.
        aStarted.complete();
        await aGate.future;
        return _json(_staleRows);
      }
      // Fetch B (and any later "restart" pull): post-reply truth.
      return _json(_freshRows);
    });
    final store = ChatStore(
        config: _cfg,
        client: _FakeWs(),
        http: GatewayHttp(_cfg, client: mock));
    addTearDown(store.dispose);

    final a = store.loadSessions(); // A starts first, answer withheld
    await aStarted.future; // A's HTTP read is genuinely in flight
    await store.loadSessions(); // B starts later, answers now, applies
    expect(store.sessions.first.id, 'veteran',
        reason: 'sanity: the fresh fetch applied the post-reply order');

    aGate.complete(); // release A's STALE answer AFTER B applied
    await a;

    // Reported symptom: most-recently-used conversation no longer on top.
    expect(store.sessions.first.id, 'veteran',
        reason: 'a stale in-flight fetch must not overwrite a newer roster');
    final segs = store.segmentedSessions(store.sessions);
    expect(segs.first.rows.first.id, 'veteran',
        reason: 'the replied conversation must lead its bucket');

    // Why a restart fixes it: one fresh uncontended pull restores the order.
    await store.loadSessions();
    expect(store.sessions.first.id, 'veteran');
  });

  test('RACE 2: delayed WS fallback (no last_active) overwrites fresh REST',
      () async {
    final aStarted = Completer<void>();
    final aGate = Completer<void>();
    var httpCalls = 0;
    final mock = MockClient((req) async {
      httpCalls++;
      if (httpCalls == 1) {
        // Fetch A's REST page: store busy mid-turn -> 503, withheld.
        aStarted.complete();
        await aGate.future;
        return http.Response('busy', 503);
      }
      return _json(_freshRows);
    });
    final ws = _FakeWs()
      ..gateRoster = true
      // WS rows carry NO last_active (the _session_row_summary projection).
      ..wsRows = [
        _row('young', _startedYoung, null),
        _row('veteran', _startedVeteran, null),
      ];
    final store = ChatStore(
        config: _cfg, client: ws, http: GatewayHttp(_cfg, client: mock));
    addTearDown(store.dispose);

    final a = store.loadSessions(); // A: REST will fail -> WS fallback
    await aStarted.future;
    await store.loadSessions(); // B: fresh REST applies; probe settles legacy
    expect(store.sessions.first.id, 'veteran');

    aGate.complete(); // A's 503 lands -> A falls back to the WS roster
    await ws.rosterStarted.future; // A's WS read is in flight
    ws.rosterGate.complete(); // release the stamp-less rows LAST
    await a;

    // Reported symptom: veteran sinks to "Older" (creation-date bucketing).
    final segs = store.segmentedSessions(store.sessions);
    expect(segs.first.label, 'Today',
        reason: 'a degraded fallback answer must not undo the REST roster');
    expect(segs.first.rows.any((r) => r.id == 'veteran'), isTrue,
        reason: 'the just-replied conversation must stay in Today, on top');
  });

  test('the guard discards a stale answer without disabling later fetches',
      () async {
    final aStarted = Completer<void>();
    final aGate = Completer<void>();
    var httpCalls = 0;
    final mock = MockClient((req) async {
      httpCalls++;
      if (httpCalls == 1) {
        aStarted.complete();
        await aGate.future;
        return _json(_staleRows);
      }
      if (httpCalls == 2) return _json(_freshRows);
      return _json(_laterRows);
    });
    final store = ChatStore(
        config: _cfg,
        client: _FakeWs(),
        http: GatewayHttp(_cfg, client: mock));
    addTearDown(store.dispose);

    final a = store.loadSessions(); // A: stale, withheld
    await aStarted.future;
    await store.loadSessions(); // B: fresh, applies
    expect(store.sessions.first.id, 'veteran');

    aGate.complete(); // A's stale answer lands after B
    await a;
    expect(store.sessions.first.id, 'veteran',
        reason: 'the stale answer must be discarded, not applied');

    // C starts AFTER the discard and must still apply normally: the guard
    // drops out-of-order answers, it does not switch roster loading off.
    await store.loadSessions();
    expect(store.sessions.first.id, 'newest',
        reason: 'a fetch started after a discarded one must still apply');
    expect(
        store.sessions
            .firstWhere((s) => s.id == 'veteran')
            .lastActiveAt,
        _veteranLaterStamp,
        reason: 'the later truth replaces the earlier one wholesale');
  });

  testWidgets(
      'the just-replied conversation stays ON SCREEN after a gated stale pull',
      (tester) async {
    // POSITION, not presence: 30 human filler rows rank above the sunken
    // veteran in the stale order, so a stale answer applying last pushes
    // veteran into "Older", far below the first screenful (the lazy list
    // never even builds it). A correct implementation keeps veteran, the
    // strictly newest row, near the top.
    SharedPreferences.setMockInitialValues({});
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1260, 2700);
    tester.view.devicePixelRatio = 3.0;

    final fillers = [
      for (var i = 0; i < 30; i++)
        _row('filler$i', _now - 10 * 86400, _fillerStamp - i),
    ];
    // order=recent, stale: young, then the 30 fillers, then veteran sunk to
    // a 40-day-old stamp. Only veteran's last_active differs from _fresh.
    final staleRows = [
      _row('young', _startedYoung, _youngStamp),
      ...fillers,
      _row('veteran', _startedVeteran, _veteranSunkenStamp),
    ];
    final freshRows = [
      _row('veteran', _startedVeteran, _veteranFreshStamp),
      _row('young', _startedYoung, _youngStamp),
      ...fillers,
    ];

    final aStarted = Completer<void>();
    final aGate = Completer<void>();
    var httpCalls = 0;
    final mock = MockClient((req) async {
      httpCalls++;
      if (httpCalls == 1) {
        aStarted.complete();
        await aGate.future;
        return _json(staleRows);
      }
      return _json(freshRows);
    });
    final store = ChatStore(
        config: _cfg,
        client: _FakeWs(),
        http: GatewayHttp(_cfg, client: mock));
    addTearDown(store.dispose);

    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SessionsSheet(store: store))));
    await tester.pumpAndSettle();

    final a = store.loadSessions(); // A: stale page, withheld
    await aStarted.future;
    await store.loadSessions(); // B: fresh page applies
    expect(store.sessions.first.id, 'veteran');
    await tester.pumpAndSettle();
    expect(find.text('veteran'), findsOneWidget);

    aGate.complete(); // release the stale answer AFTER the fresh one
    await a;
    expect(httpCalls, 2, reason: 'both fetches genuinely ran');
    await tester.pumpAndSettle();

    final veteran = find.text('veteran');
    expect(veteran, findsOneWidget,
        reason: 'a stale pull must not sink the replied conversation out of '
            'the built viewport');
    expect(tester.getTopLeft(veteran.first).dy, lessThan(300),
        reason: 'the strictly newest conversation must lead the roster on '
            'screen, not sit below 30 older rows');
  });
}