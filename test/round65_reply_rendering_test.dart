import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 65: reading a conversation must show the agent's REPLIES, not only its
/// thinking traces (Angela's 1.4.7 report, 2026-11-30).
///
/// A real durable transcript is not one row per turn. The gateway's display
/// projection (`tui_gateway/session_history.py` `_history_to_messages`, which the
/// canonical resume reuses through `gateway/session_controls.py::display_projection`)
/// emits one assistant row PER SEGMENT: segments that ended in a tool call carry
/// that segment's reasoning and an EMPTY `text` (the row's `finish_reason` is
/// tool_calls, so `content` is ''), each tool arrives as its own `role: "tool"`
/// row, and the visible answer is a row of its own carrying `text`. Verified
/// against Angela's own sessions in state.db on 2026-11-30: the great majority of
/// assistant rows are reasoning-only, and the replies are the minority rows.
///
/// So a busy conversation reads as a long run of thinking-only rows with tool
/// rows interleaved, and the reply rows can be lost by an off-by-position merge or
/// by a hydrator that treats "no text" as "nothing to show". This test replays
/// that shape through both real read paths and demands the reply reach the screen.
final _cfg = GatewayConfig(url: 'http://localhost:1');

class RGateway extends GatewayClient {
  RGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  Map<String, dynamic> resumeReply = const {};
  List<Map<String, dynamic>> historyRows = const [];
  final sent = <Map<String, dynamic>>[];
  final requested = <String, Map<String, dynamic>>{};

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
    requested[method] = params;
    if (method == 'prompt.submit') sent.add(params);
    return switch (method) {
      'session.resume' => resumeReply,
      'session.list' => {
          'sessions': [
            {'session_id': 'stored-r65', 'title': 'Fixing the intro video'}
          ]
        },
      'session.active_list' => {
          'sessions': [
            {'id': 'live-r65', 'session_key': 'stored-r65'}
          ]
        },
      'prompt.submit' => {'status': 'streaming'},
      'session.history' => {
          'messages': historyRows,
          'count': historyRows.length,
        },
      'session.usage' => {'context_used': 1, 'context_max': 2},
      _ => <String, dynamic>{},
    };
  }

  void emit(String type, Map<String, dynamic> data, {String sid = 'live-r65'}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  @override
  Future<void> dispose() async {
    await pushed.close();
  }
}

/// One busy turn in the gateway's real row shapes: reasoning-only segment rows,
/// tool rows, and one answer row carrying the reply.
List<Map<String, dynamic>> _busyTurn({String answer = _answer}) => [
      {
        'role': 'user',
        'text': 'rerun the pack, the prebuilt lift should be picked up now',
        'timestamp': 1796057300.0,
        'row_id': 1
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'Key matches the stamp, so the emit step should skip.',
        'timestamp': 1796057327.0,
        'row_id': 2
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'pack --emit',
        'tool_call_id': 'call_1',
        'timestamp': 1796057328.0,
        'row_id': 3
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'A stale busy flag from a stopped pack; verify the pid.',
        'timestamp': 1796057346.0,
        'row_id': 4
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'ps -p 158263',
        'tool_call_id': 'call_2',
        'timestamp': 1796057347.0,
        'row_id': 5
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'Process not running, only the ps header matched. Cleared.',
        'timestamp': 1796057350.0,
        'row_id': 6
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'pack --emit again',
        'tool_call_id': 'call_3',
        'timestamp': 1796057352.0,
        'row_id': 7
      },
      {
        'role': 'assistant',
        'text': answer,
        'reasoning': 'Summarise: the emit succeeded and the busy flag is cleared.',
        'timestamp': 1796057360.0,
        'row_id': 8
      },
    ];

const _answer =
    'The pack is clean now: the prebuilt lift was picked up and the stale busy flag is gone.';

Future<ChatStore> _open(WidgetTester tester, RGateway gw,
    List<Map<String, dynamic>> rows,
    {bool snapshotCarriesRows = true}) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(1260, 2700);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  gw.resumeReply = {
    'session_id': 'live-r65',
    'stored_session_id': 'stored-r65',
    'resumed': 'stored-r65',
    'messages': snapshotCarriesRows ? rows : const <Map<String, dynamic>>[],
    'message_count': rows.length,
  };
  gw.historyRows = List.of(rows);
  final store = ChatStore(config: _cfg, client: gw);
  addTearDown(store.dispose);
  await store.connect();
  await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: HomeScreen(storeOverride: store))));
  await tester.pump();
  await store.resumeSession('stored-r65');
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
  return store;
}

void _expectReplyOnScreen(WidgetTester tester, ChatStore store,
    {required String reason}) {
  final replies = store.messages
      .where((m) => m.role == 'assistant' && m.text.isNotEmpty)
      .toList();
  expect(replies, isNotEmpty,
      reason: '$reason: the read carried an answer row, but no transcript row '
          'has reply text, so the screen can only show thinking traces');
  expect(find.textContaining('The pack is clean now'), findsOneWidget,
      reason: '$reason: an answer row is in the store but nothing renders it');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a resume snapshot of a busy turn shows the reply, not just traces',
      (tester) async {
    final gw = RGateway();
    final store = await _open(tester, gw, _busyTurn());

    // The thinking-only segment rows are legitimate rows and stay, but the
    // answer row must carry its text.
    _expectReplyOnScreen(tester, store, reason: 'resume snapshot hydrator');
  });

  testWidgets('a session.history read of a busy turn shows the reply, not just traces',
      (tester) async {
    final gw = RGateway();
    // A conversation whose rows arrive only through the read-only history pull:
    // this is the path a reconnect and the periodic refresh take.
    final store = await _open(tester, gw, _busyTurn(),
        snapshotCarriesRows: false);
    expect(store.messages.where((m) => m.role == 'assistant'), isEmpty,
        reason: 'the fixture must start from an empty transcript');

    gw.emit('sessions.changed', {});
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump();

    _expectReplyOnScreen(tester, store, reason: 'session.history hydrator');
  });

  testWidgets('a repeat history read never replaces a reply row with a trace row',
      (tester) async {
    final gw = RGateway();
    final store = await _open(tester, gw, _busyTurn());
    _expectReplyOnScreen(tester, store, reason: 'first read');
    final replyBefore =
        store.messages.lastWhere((m) => m.role == 'assistant' && m.text.isNotEmpty).text;

    // Same transcript, re-read: same length, same roles, so the merge takes the
    // same-roles branch and copies text onto the retained rows. A position shift
    // caused by the rows the app does not render (tool rows) would land an empty
    // segment text on the answer row and blank the reply.
    gw.emit('sessions.changed', {});
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump();

    final replyAfter =
        store.messages.lastWhere((m) => m.role == 'assistant' && m.text.isNotEmpty).text;
    expect(replyAfter, replyBefore,
        reason: 'a repeat durable read replaced the answer text with a '
            'thinking-only segment row');
  });

  testWidgets('a re-hydration repaints the row that gained its reply',
      (tester) async {
    // A row's rendered subtree is memoized per State, and the transcript keys
    // rows by INDEX (home_screen.dart `ValueKey('$_rowKey$v')`), so the State at
    // index v survives a re-hydration of the same conversation. The memo gate in
    // MessageBubble compares revision, theme and the markdown preference only -
    // and every freshly hydrated message starts at revision 0. So when the
    // hydration REPLACES the message objects (resume clears the transcript and
    // installs new instances), the row at index v keeps painting the PREVIOUS
    // message's subtree: the store holds the reply and the screen shows the
    // thinking trace that was there before.
    const trace = 'Checking the result before replying.';
    const answer = 'THE REPLY ONLY THE STORE CAN SEE';

    final gw = RGateway();
    final store = await _open(tester, gw, [
      {'role': 'user', 'text': 'What happened?', 'timestamp': 1.0, 'row_id': 1},
      {
        'role': 'assistant',
        'text': '',
        'reasoning': trace,
        'timestamp': 2.0,
        'row_id': 2
      },
    ]);
    expect(find.textContaining(answer), findsNothing);

    // Same conversation, re-attached: the assistant row now carries its answer.
    gw.resumeReply = {
      ...gw.resumeReply,
      'messages': [
        {
          'role': 'user',
          'text': 'What happened?',
          'timestamp': 1.0,
          'row_id': 1
        },
        {
          'role': 'assistant',
          'text': answer,
          'reasoning': trace,
          'timestamp': 2.0,
          'row_id': 2
        },
      ],
      'message_count': 2,
    };

    expect(await store.resumeSession('stored-r65', silent: true), isTrue);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();

    final kept = store.messages.lastWhere((m) => m.role == 'assistant');
    expect(kept.text, answer, reason: 'the store must hold the reply');
    expect(find.textContaining(answer, findRichText: true), findsOneWidget,
        reason: 'the row at this index kept painting the previous message '
            'subtree: the reply exists in the store and never reaches the '
            'screen, which reads as thinking traces with no answers');
  });
}
