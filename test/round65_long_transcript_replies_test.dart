import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 65, the shape Angela actually had on screen.
///
/// Her transcript (session `20261120_172318_e39c6b`, "Fixing the intro video")
/// measured in the gateway's own store on 2026-11-30 is not one row per turn. Of
/// the newest 14 rows, 12 were:
///
///   assistant  content=''  reasoning=10..4910  finish_reason='tool_calls'
///   tool       content=2389 chars of tool output
///
/// and only ONE assistant row carried visible prose (299 chars, row 315346), in
/// the MIDDLE of the run rather than at the end. The gateway keeps those empty
/// rows because the reasoning sidecar is present, so the wire transcript really
/// is a long run of thinking-only rows with a reply row somewhere inside it.
///
/// That shape fails in two ways a one-row-per-turn test cannot see:
///   * an answer row that is not last must still be on screen;
///   * a periodic re-read while the agent is working must not land an empty
///     segment's text on the row that holds the answer.
/// Both are replayed here against the real widget tree, and the second one is the
/// bug she reported: the session was live (Thinking…) while she read it, and the
/// store re-reads a busy session's history on a timer.
final _cfg = GatewayConfig(url: 'http://localhost:1');

const _firstAnswer =
    'The pack picked up the prebuilt lift, so the emit went through.';
const _secondAnswer =
    'Busy flag cleared and the video re-rendered: 1080p30, 41 MB, no stalls.';

/// Angela's measured shape: thinking-only segments and tool rows, replies in
/// the middle of the run.
List<Map<String, dynamic>> _longRun() => [
      {
        'role': 'user',
        'text': 'rerun the intro video pack',
        'timestamp': 1796057300.0,
        'row_id': 1
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'Checking which pack target the intro video uses.',
        'timestamp': 1796057301.0,
        'row_id': 2
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'pack --emit intro',
        'tool_call_id': 'call_a',
        'timestamp': 1796057302.0,
        'row_id': 3
      },
      {
        'role': 'assistant',
        'text': _firstAnswer,
        'reasoning': 'The emit succeeded; report it before continuing.',
        'timestamp': 1796057304.0,
        'row_id': 4
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'A stale busy flag is left from a stopped pack.',
        'timestamp': 1796057306.0,
        'row_id': 5
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'ps -p 158263',
        'tool_call_id': 'call_b',
        'timestamp': 1796057307.0,
        'row_id': 6
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'Only the ps header matched, so the process is gone.',
        'timestamp': 1796057309.0,
        'row_id': 7
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'rm busy flag',
        'tool_call_id': 'call_c',
        'timestamp': 1796057310.0,
        'row_id': 8
      },
      {
        'role': 'assistant',
        'text': '',
        'reasoning': 'Re-emitting now that the flag is clear.',
        'timestamp': 1796057312.0,
        'row_id': 9
      },
      {
        'role': 'tool',
        'name': 'terminal',
        'context': 'pack --emit intro again',
        'tool_call_id': 'call_d',
        'timestamp': 1796057313.0,
        'row_id': 10
      },
      {
        'role': 'assistant',
        'text': _secondAnswer,
        'reasoning': 'Summarise the result for the reader.',
        'timestamp': 1796057315.0,
        'row_id': 11
      },
    ];

class FakeGateway extends GatewayClient {
  FakeGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  List<Map<String, dynamic>> rows = const [];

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
    switch (method) {
      case 'session.resume':
        return {
          'session_id': 'live-r65b',
          'stored_session_id': 'stored-r65b',
          'messages': rows,
          'message_count': rows.length,
        };
      case 'session.history':
        return {'messages': rows, 'count': rows.length};
      case 'session.list':
        return {
          'sessions': [
            {'session_id': 'stored-r65b', 'title': 'Fixing the intro video'}
          ]
        };
      case 'session.active_list':
        return {'sessions': ['live-r65b']};
      default:
        return <String, dynamic>{};
    }
  }

  @override
  Future<void> dispose() async {
    await pushed.close();
  }
}

void main() {
  testWidgets(
      'a busy conversation read shows the replies hidden inside a long run of '
      'thinking-only rows', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1260, 4200);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final gw = FakeGateway()..rows = _longRun();
    final store = ChatStore(config: _cfg, client: gw);
    addTearDown(store.dispose);
    await store.connect();
    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: HomeScreen(storeOverride: store))));
    await tester.pump();
    await store.resumeSession('stored-r65b');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();

    // The store level: both answers exist as assistant messages.
    final texts = store.messages
        .where((m) => m.role == 'assistant')
        .map((m) => m.text)
        .where((t) => t.isNotEmpty)
        .toList();
    expect(texts, containsAll([_firstAnswer, _secondAnswer]),
        reason: 'a reply row that is not the last row of the transcript was '
            'dropped: the screen keeps only thinking traces');

    // The screen level: the prose is actually painted, not merely stored.
    expect(find.textContaining('prebuilt lift', findRichText: true), findsOneWidget,
        reason: 'the mid-transcript reply is not rendered');
    expect(find.textContaining('Busy flag cleared', findRichText: true),
        findsOneWidget,
        reason: 'the closing reply is not rendered');

    // A periodic re-read of the SAME transcript while the session is live must
    // not land an empty segment's text on an answer row.
    gw.pushed.add(GatewayEvent(
        type: 'sessions.changed', sessionId: 'live-r65b', payload: const {}));
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump();

    final after = store.messages
        .where((m) => m.role == 'assistant')
        .map((m) => m.text)
        .where((t) => t.isNotEmpty)
        .toList();
    expect(after, containsAll([_firstAnswer, _secondAnswer]),
        reason: 'the re-read replaced answer text with a thinking-only segment '
            'row — this is how a live conversation loses its replies');
    expect(find.textContaining('prebuilt lift', findRichText: true), findsOneWidget,
        reason: 'the reply vanished from the screen after a re-read');
  });
}
