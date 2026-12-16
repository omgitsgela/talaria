import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';

import 'round75_server_pins_test.dart';

const cold = {'id': 'cold', 'title': 'Cold conversation'};
Json live(String status) => {
      'sessions': [
        {'id': 'runtime', 'session_key': 'cold', 'status': status},
      ]
    };
const empty = {'sessions': <Json>[]};
const child = {
  'sessions': [
    {'session_id': 'runtime', 'subagents': 1, 'background': 0},
  ]
};
const process = {
  'sessions': [
    {'session_id': 'cold', 'subagents': 0, 'background': 1},
  ]
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('cold roster shows confirmed waiting without opening the session',
      () async {
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => m == 'session.active_list' ? live('waiting') : {};
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    await store.loadSessions();
    expect(store.activeSessionId, isNull);
    expect(store.sessionDotState('cold'), 'needs-input');
    expect(gw.callsFor('session.resume'), isEmpty);
  });

  test('background joins runtime aliases and clears on authoritative absence',
      () async {
    Json background = child;
    Json active = live('idle');
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => switch (m) {
            'session.active_list' => active,
            'subagent.roster' => background,
            _ => {},
          };
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'background');
    active = empty;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'background');
    background = {
      'sessions': [
        {'session_id': 'cold'}
      ]
    };
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'background');
    background = process;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'background');
    background = empty;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'idle');
  });

  test('REST unread-only changes repaint; WS rows never teach unread',
      () async {
    var unread = true;
    var useRest = true;
    final gw = RosterGateway(cfg)
      ..wsRows = [
        {...cold, 'unread': true}
      ];
    final store = rosterStore(
        gw,
        (_) => useRest
            ? rosterReply([
                {...cold, 'unread': unread}
              ])
            : http.Response('', 404));
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'unread');
    unread = false;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'idle');
    useRest = false;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'idle');
  });

  test('waiting outranks working, background, unread and starting', () async {
    var status = 'waiting';
    Json background = child;
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => switch (m) {
            'session.active_list' => live(status),
            'subagent.roster' => background,
            _ => {},
          };
    final store = rosterStore(
        gw,
        (_) => rosterReply([
              {...cold, 'unread': true}
            ]));
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'needs-input');
    status = 'working';
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'working');
    status = 'starting';
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'background');
    background = empty;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'unread');
  });

  test('malformed status snapshots preserve known live evidence', () async {
    Json snapshot = live('waiting');
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => m == 'session.active_list' ? snapshot : {};
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'needs-input');
    snapshot = {
      'sessions': [
        {'id': 'other', 'status': 'idle'},
        {'id': 'runtime'}
      ]
    };
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'needs-input');
    snapshot = {};
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'needs-input');
    snapshot = empty;
    await store.loadSessions();
    expect(store.sessionDotState('cold'), 'idle');
  });

  test('late active and delegation replies cannot resurrect offscreen work',
      () async {
    final readingLive = Completer<void>();
    final readingWork = Completer<void>();
    final oldLive = Completer<Json>();
    final oldWork = Completer<Json>();
    final gw = RosterGateway(cfg);
    gw.answer = (m, _) {
      if (m == 'session.active_list' && !readingLive.isCompleted) {
        readingLive.complete();
        return oldLive.future;
      }
      if (m == 'subagent.roster' && !readingWork.isCompleted) {
        readingWork.complete();
        return oldWork.future;
      }
      return empty;
    };
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    final old = store.loadSessions();
    await Future.wait([readingLive.future, readingWork.future])
        .timeout(const Duration(seconds: 2));
    await store.loadSessions();
    oldLive.complete(live('waiting'));
    oldWork.complete(process);
    await old;
    expect(store.sessionDotState('cold'), 'idle');
  });

  testWidgets('waiting beats the open row streaming hint next to its title',
      (tester) async {
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => switch (m) {
            'session.active_list' => live('waiting'),
            'session.resume' => {
                'session_id': 'runtime',
                'stored_session_id': 'cold'
              },
            _ => {},
          };
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    await store.loadSessions();
    await store.resumeSession('cold');
    store.streamingForTest = true;
    await showRoster(tester, store);
    final dot = find.bySemanticsLabel('Needs input');
    final title = find.text('Cold conversation');
    expect(dot, findsOneWidget);
    expect(tester.getRect(dot).right, lessThan(tester.getRect(title).left));
    expect(tester.getCenter(dot).dy, closeTo(tester.getCenter(title).dy, 1));
  });

  testWidgets('delegating is hollow, unread is green, unknown has no label',
      (tester) async {
    Json background = process;
    var unread = false;
    final gw = RosterGateway(cfg)
      ..answer = (m, _) => switch (m) {
            'session.active_list' => empty,
            'subagent.roster' => background,
            _ => {},
          };
    final store = rosterStore(
        gw,
        (_) => rosterReply([
              unread ? {...cold, 'unread': true} : cold,
            ]));
    await store.loadSessions();
    await showRoster(tester, store);
    BoxDecoration decoration(String label) => tester
        .widget<DecoratedBox>(find.descendant(
            of: find.bySemanticsLabel(label),
            matching: find.byType(DecoratedBox)))
        .decoration as BoxDecoration;
    expect(decoration('Background work').color, Colors.transparent);
    expect(decoration('Background work').border, isNotNull);
    background = empty;
    unread = true;
    await store.loadSessions();
    await tester.pump();
    final color = decoration('Unread').color!;
    expect(color.g, greaterThan(color.r));
    expect(decoration('Unread').border, isNull);
    unread = false;
    await store.loadSessions();
    await tester.pump();
    expect(find.bySemanticsLabel('Idle'), findsNothing);
  });

  test('reconnect and global roster change refresh both feeds', () async {
    final gw = RosterGateway(cfg)..answer = (m, _) => empty;
    final store = rosterStore(gw, (_) => rosterReply([cold]));
    await store.connect();
    final before = gw.callsFor('subagent.roster').length;
    expect(before, greaterThan(0));
    gw.eventsOut.add(GatewayEvent(type: 'sessions.changed', payload: {}));
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsFor('subagent.roster'), hasLength(before + 1));
    gw.statesOut.add(GwConnectionState.reconnecting);
    gw.statesOut.add(GwConnectionState.open);
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsFor('subagent.roster'), hasLength(before + 2));
    expect(gw.callsFor('session.active_list').length,
        greaterThanOrEqualTo(before + 2));
  });
}
