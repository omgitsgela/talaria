import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/gateway/http_service.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

typedef Json = Map<String, dynamic>;

class RosterGateway extends GatewayClient {
  RosterGateway(super.config);

  final calls = <(String, Json)>[];
  final eventsOut = StreamController<GatewayEvent>.broadcast(sync: true);
  final statesOut = StreamController<GwConnectionState>.broadcast(sync: true);
  bool canonical = true;
  List<Json> wsRows = [];
  FutureOr<Json> Function(String, Json)? answer;

  @override
  GwConnectionState get state => GwConnectionState.open;
  @override
  Stream<GatewayEvent> get events => eventsOut.stream;
  @override
  Stream<GwConnectionState> get stateChanges => statesOut.stream;
  @override
  Future<void> connect({bool isReconnect = false}) async {}
  @override
  Future<Map<String, dynamic>> request(String method,
      [Json params = const {}, int timeoutMs = 120000]) async {
    calls.add((method, params));
    if (method == 'session.list') {
      return {
        if (canonical && params['scope'] == 'stored') 'scope': 'stored',
        'sessions': wsRows,
      };
    }
    return await answer?.call(method, params) ?? {};
  }

  List<Json> callsFor(String method) => [
        for (final (m, p) in calls)
          if (m == method) p,
      ];

  @override
  Future<void> dispose() async {
    await eventsOut.close();
    await statesOut.close();
  }
}

http.Response rosterReply(List<Json> rows) =>
    http.Response(jsonEncode({'sessions': rows, 'total': rows.length}), 200);

ChatStore rosterStore(
    RosterGateway gw, FutureOr<http.Response> Function(http.Request) rest) {
  final store = ChatStore(
    config: gw.config,
    client: gw,
    http:
        GatewayHttp(gw.config, client: MockClient((r) async => await rest(r))),
  );
  addTearDown(store.dispose);
  return store;
}

Future<void> showRoster(WidgetTester tester, ChatStore store) async {
  tester.view.physicalSize = const Size(420, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: const TextScaler.linear(0.85)),
      child: child!,
    ),
    home: SessionsSheet(store: store),
  ));
  await tester.pump();
}

final cfg = GatewayConfig(url: 'http://gateway.example');
const localKey = 'talaria.pins.gateway.example';

Json pinRow(bool pinned, {int revision = 7, String id = 'cold'}) => {
      'id': id,
      'title': 'Cold conversation',
      'pinned': pinned,
      'runtime_revision': revision,
    };

Json pinReceipt(Json params, {String? id}) => {
      'session_id': id ?? params['session_id'],
      'operation': 'sidebar',
      'revision': (params['expected_revision'] as int) + 1,
      'pinned': (params['payload'] as Json)['pinned'],
    };

Future<void> choosePin(WidgetTester tester,
    [String label = 'Pin to top']) async {
  await tester.tap(find.byType(PopupMenuButton<String>).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

/// Records every preference-storage access so a test can prove the roster
/// read/delete path never opens it (an unmocked store would block forever).
class _PrefsAccessSpy extends SharedPreferencesStorePlatform {
  _PrefsAccessSpy() : _inner = InMemorySharedPreferencesStore.withData({});
  final InMemorySharedPreferencesStore _inner;
  var touched = false;

  @override
  Future<Map<String, Object>> getAll() {
    touched = true;
    return _inner.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    touched = true;
    return _inner.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    touched = true;
    return _inner.remove(key);
  }

  @override
  Future<bool> clear() {
    touched = true;
    return _inner.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('REST pins lead both views and survive an unchanged title', () async {
    var pinned = true;
    final store = rosterStore(
        RosterGateway(cfg),
        (_) => rosterReply([
              {...pinRow(pinned), 'source': 'cron'},
              {'id': 'human', 'source': 'cli', 'started_at': 100},
            ]));
    await store.loadSessions();
    expect(
        store.segmentedSessions(store.sessions).first.rows.single.id, 'cold');
    store.setShowBackgroundSessions(true);
    expect(store.segmentedSessions(store.sessions).first.label, isEmpty);
    pinned = false;
    await store.loadSessions();
    expect(store.isPinned('cold'), isFalse);
  });

  test('canonical stored pages request picker fields', () async {
    final gw = RosterGateway(cfg)..wsRows = [pinRow(true)];
    final store = rosterStore(gw, (_) => http.Response('', 404));
    await store.loadSessions();
    final page = gw.callsFor('session.list').single;
    expect(page['scope'], 'stored');
    expect(page['picker'], isTrue);
    expect(store.isPinned('cold'), isTrue);
  });

  testWidgets('popup fences a cold pin, commits receipt, then fences unpin',
      (tester) async {
    var row = pinRow(false);
    final gw = RosterGateway(cfg);
    gw.answer = (method, params) {
      if (method != 'session.mutate') return {};
      final receipt = pinReceipt(params);
      row = pinRow(receipt['pinned'] == true,
          revision: receipt['revision'] as int);
      return receipt;
    };
    final store = rosterStore(gw, (_) => rosterReply([row]));
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    expect(gw.callsFor('session.mutate'), [
      {
        'session_id': 'cold',
        'request_id':
            isA<String>().having((s) => s.isNotEmpty, 'nonempty', true),
        'expected_revision': 7,
        'operation': 'sidebar',
        'payload': {'pinned': true},
      }
    ]);
    expect(store.isPinned('cold'), isTrue);
    await choosePin(tester, 'Unpin');
    expect(gw.callsFor('session.mutate').last['expected_revision'], 8);
    expect(gw.callsFor('session.mutate').last['payload'], {'pinned': false});
    expect(store.isPinned('cold'), isFalse);
    expect(gw.callsFor('session.resume'), isEmpty);
  });

  testWidgets('revision conflict rolls back, surfaces reason and pulls again',
      (tester) async {
    final write = Completer<Json>();
    final healing = Completer<http.Response>();
    var reads = 0;
    final gw = RosterGateway(cfg)
      ..answer = (method, _) => method == 'session.mutate' ? write.future : {};
    final store = rosterStore(
        gw, (_) => ++reads < 3 ? rosterReply([pinRow(false)]) : healing.future);
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    expect(store.isPinned('cold'), isTrue);
    expect(gw.callsFor('session.mutate'), hasLength(1));
    await store.loadSessions();
    expect(store.isPinned('cold'), isTrue,
        reason: 'the write is still pending');
    write.completeError(GatewayError('Refused',
        code: 4001, data: {'reason': 'revision_conflict', 'revision': 8}));
    await tester.pumpAndSettle();
    expect(store.isPinned('cold'), isFalse);
    expect(find.textContaining('revision_conflict'), findsOneWidget);
    expect(reads, 3);
    expect(gw.callsFor('session.resume'), isEmpty);
    healing.complete(rosterReply([pinRow(true, revision: 8)]));
    await tester.pumpAndSettle();
    expect(store.isPinned('cold'), isTrue,
        reason: 'the fresh server flag wins');
  });

  testWidgets('an unrelated receipt is refused rather than counted as a pin',
      (tester) async {
    final gw = RosterGateway(cfg)
      ..answer = (method, params) =>
          method == 'session.mutate' ? pinReceipt(params, id: 'other') : {};
    final store = rosterStore(gw, (_) => rosterReply([pinRow(false)]));
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    expect(store.isPinned('cold'), isFalse);
    expect(find.textContaining('receipt'), findsOneWidget);
  });

  testWidgets('ambiguous timeout retries the exact write once', (tester) async {
    final gw = RosterGateway(cfg);
    var row = pinRow(false);
    gw.answer = (method, params) {
      if (method != 'session.mutate') return {};
      if (gw.callsFor(method).length == 1) {
        throw GatewayError('request timed out after 15s: session.mutate');
      }
      row = pinRow(true, revision: 8);
      return pinReceipt(params);
    };
    final store = rosterStore(gw, (_) => rosterReply([row]));
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    final writes = gw.callsFor('session.mutate');
    expect(writes, hasLength(2));
    expect(writes.last, writes.first);
    expect(store.isPinned('cold'), isTrue);
  });

  testWidgets('a pull started before the receipt cannot unpin that row',
      (tester) async {
    final stale = Completer<http.Response>();
    final confirmation = Completer<http.Response>();
    var reads = 0;
    final gw = RosterGateway(cfg)
      ..answer = (method, params) =>
          method == 'session.mutate' ? pinReceipt(params) : {};
    final store = rosterStore(
        gw,
        (_) => switch (++reads) {
              1 => rosterReply([pinRow(false)]),
              2 => stale.future,
              _ => confirmation.future,
            });
    await store.loadSessions();
    await showRoster(tester, store);
    final oldPull = store.loadSessions();
    await tester.pump();
    await choosePin(tester);
    expect(reads, 3);
    expect(store.isPinned('cold'), isTrue);
    stale.complete(rosterReply([pinRow(false)]));
    await oldPull;
    expect(store.isPinned('cold'), isTrue);
    confirmation.complete(rosterReply([pinRow(true, revision: 8)]));
    await tester.pumpAndSettle();
    expect(store.isPinned('cold'), isTrue);
  });

  test('migration uploads once; server false beats stale local data afterward',
      () async {
    SharedPreferences.setMockInitialValues({
      localKey: ['cold', 'gone'],
      'talaria.pins.other.example': ['untouched'],
    });
    final gw = RosterGateway(cfg);
    final coldStarted = Completer<void>();
    final goneStarted = Completer<void>();
    final releaseColdWrite = Completer<void>();
    final releaseGoneWrite = Completer<void>();
    final staleReadStarted = Completer<void>();
    final stale = Completer<http.Response>();
    var row = pinRow(false);
    var reads = 0;
    gw.answer = (method, params) async {
      if (method != 'session.mutate') return {};
      if (params['session_id'] == 'gone') {
        goneStarted.complete();
        await releaseGoneWrite.future;
        throw GatewayError('Refused',
            code: 4001, data: {'reason': 'not_found'});
      }
      coldStarted.complete();
      await releaseColdWrite.future;
      row = pinRow(true, revision: 8);
      return pinReceipt(params);
    };
    final store = rosterStore(gw, (request) {
      if (request.url.path != '/api/sessions') return http.Response('', 404);
      if (++reads == 2) {
        staleReadStarted.complete();
        return stale.future;
      }
      return rosterReply([row]);
    });
    final migration = store.loadSessions();
    await coldStarted.future.timeout(const Duration(seconds: 2));
    expect(gw.callsFor('session.mutate').single['expected_revision'], 7);
    expect(goneStarted.isCompleted, isFalse);
    final old = store.loadSessions();
    await staleReadStarted.future.timeout(const Duration(seconds: 2));
    releaseColdWrite.complete();
    await goneStarted.future.timeout(const Duration(seconds: 2));
    expect(store.isPinned('cold'), isTrue);
    stale.complete(rosterReply([pinRow(false)]));
    await Future<void>.delayed(Duration.zero);
    expect(store.isPinned('cold'), isTrue,
        reason: 'the old read preceded the receipt');
    releaseGoneWrite.complete();
    await Future.wait([migration, old]);
    expect(gw.callsFor('session.mutate').map((p) => p['session_id']),
        ['cold', 'gone']);
    expect(store.isPinned('cold'), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(localKey) ?? [], isEmpty);
    expect(prefs.getStringList('talaria.pins.other.example'), ['untouched']);
    await prefs.setStringList(localKey, ['cold']);
    row = pinRow(false, revision: 9);
    final next = RosterGateway(cfg);
    final reopened = rosterStore(next, (_) => rosterReply([row]));
    await reopened.loadSessions();
    expect(next.callsFor('session.mutate'), isEmpty);
    expect(reopened.isPinned('cold'), isFalse);
  });

  testWidgets('WS picker without a revision uses the exact-id dashboard fence',
      (tester) async {
    final gw = RosterGateway(cfg)
      ..wsRows = [pinRow(false)..remove('runtime_revision')];
    gw.answer = (method, params) {
      if (method != 'session.mutate') return {};
      gw.wsRows = [pinRow(true)..remove('runtime_revision')];
      return pinReceipt(params);
    };
    final store = rosterStore(
        gw,
        (request) => request.url.path == '/api/sessions/cold/mutation-snapshot'
            ? http.Response(
                '{"session_id":"cold","runtime_revision":11,"exists":true}',
                200)
            : http.Response('', 404));
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    expect(gw.callsFor('session.mutate').single['expected_revision'], 11);
    expect(gw.callsFor('session.resume'), isEmpty);
    expect(store.isPinned('cold'), isTrue);
  });

  testWidgets('WS-only cold pins use a fenced refusal to learn the revision',
      (tester) async {
    final gw = RosterGateway(cfg)
      ..wsRows = [pinRow(false)..remove('runtime_revision')];
    gw.answer = (method, params) {
      if (method != 'session.mutate') return {};
      if (params['expected_revision'] != 12) {
        throw GatewayError('Refused',
            code: 4001, data: {'reason': 'revision_conflict', 'revision': 12});
      }
      gw.wsRows = [pinRow(true)..remove('runtime_revision')];
      return pinReceipt(params);
    };
    final store = rosterStore(gw, (_) => http.Response('', 404));
    await store.loadSessions();
    await showRoster(tester, store);
    await choosePin(tester);
    final writes = gw.callsFor('session.mutate');
    expect(writes.map((p) => p['expected_revision']), [0, 12]);
    expect(writes.first['request_id'], isNot(writes.last['request_id']));
    expect(gw.callsFor('session.resume'), isEmpty);
    expect(store.isPinned('cold'), isTrue);
  });

  testWidgets('sidecar skips migration and persists its local popup toggle',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      localKey: ['cold']
    });
    final gw = RosterGateway(cfg)
      ..canonical = false
      ..wsRows = [
        {'id': 'cold', 'title': 'Cold conversation'}
      ];
    final store = rosterStore(gw, (_) => http.Response('', 404));
    await store.loadSessions();
    await showRoster(tester, store);
    expect(store.isPinned('cold'), isTrue);
    await choosePin(tester, 'Unpin');
    expect(store.isPinned('cold'), isFalse);
    expect(gw.callsFor('session.mutate'), isEmpty);
    expect((await SharedPreferences.getInstance()).getStringList(localKey), []);
  });

  test('local-mode roster reads and deletes never open preference storage',
      () async {
    final spy = _PrefsAccessSpy();
    SharedPreferencesStorePlatform.instance = spy;
    addTearDown(() => SharedPreferences.setMockInitialValues({}));
    final gw = RosterGateway(cfg)
      ..canonical = false
      ..wsRows = [
        {'id': 'cold', 'title': 'Cold conversation'},
      ];
    gw.answer = (m, _) => m == 'session.delete' ? {'deleted': true} : {};
    final store = rosterStore(gw, (_) => http.Response('', 404));
    await store.loadSessions();
    expect(spy.touched, isFalse,
        reason: 'a roster read must not block on preference storage');
    await store.deleteSession('cold');
    expect(spy.touched, isFalse,
        reason: 'delete bookkeeping stays in memory until the next local save');
  });
}
