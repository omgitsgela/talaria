import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 67: the canonical gateway's `session.resume` speaks OpenAI row keys.
///
/// `session.resume` moved to the canonical dispatcher
/// (`gateway/session_controls.py::resume` → `gateway/session_local_recovery.py::local_history`),
/// which serializes every row with `persistence/conversation/messages.py::as_openai_message`:
/// `{role, content, reasoning, tool_calls, row_id, message_uid, ...}`. The display
/// projection `session.history` still answers with `{role, text, ...}`
/// (`tui_gateway/session_history.py::_history_to_messages`).
///
/// Measured against the live gateway on 2026-12-01: a 60-row resume carried
/// `content` on 60/60 rows and `text` on 0/60. The app read only `text`, so every
/// prose row hydrated empty and every row without reasoning was dropped: pulling
/// up a conversation showed the thinking traces and no replies and no prompts.
///
/// This test replays that exact payload. It fails on the shipped build.
final _cfg = GatewayConfig(url: 'http://localhost:1');

const _prompt = 'what did the pack emit last night?';
const _answer = 'The pack emitted 41 rows and the prebuilt lift was picked up.';

class RGateway extends GatewayClient {
  RGateway() : super(_cfg);
  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  Map<String, dynamic> resumeReply = const {};
  List<Map<String, dynamic>> historyRows = const [];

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
    return switch (method) {
      'session.resume' => resumeReply,
      'session.list' => {
          'sessions': [
            {'session_id': 'stored-r67', 'title': 'Pack emit'}
          ]
        },
      'session.active_list' => {
          'sessions': [
            {'id': 'live-r67', 'session_key': 'stored-r67'}
          ]
        },
      'session.history' => {
          'messages': historyRows,
          'count': historyRows.length,
        },
      'session.usage' => {'context_used': 1, 'context_max': 2},
      _ => <String, dynamic>{},
    };
  }

  void emit(String type, Map<String, dynamic> data, {String sid = 'live-r67'}) =>
      pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  @override
  Future<void> dispose() async {
    await pushed.close();
  }
}

/// The canonical resume shape verbatim: `content`, never `text`.
List<Map<String, dynamic>> _canonicalRows() => [
      {
        'role': 'user',
        'content': _prompt,
        '_db_persisted': true,
        'message_uid': 'u-1',
        'timestamp': 1796057300.0,
        'row_id': 1,
      },
      {
        'role': 'assistant',
        'content': '',
        'reasoning': 'Query the emit log first.',
        'reasoning_content': 'Query the emit log first.',
        'finish_reason': 'tool_calls',
        'tool_calls': [
          {
            'id': 'call_1',
            'type': 'function',
            'function': {'name': 'terminal', 'arguments': '{"cmd":"pack --log"}'}
          }
        ],
        '_db_persisted': true,
        'message_uid': 'a-1',
        'timestamp': 1796057310.0,
        'row_id': 2,
      },
      {
        'role': 'tool',
        'content': '41 rows emitted',
        'tool_call_id': 'call_1',
        'tool_name': 'terminal',
        'timestamp': 1796057311.0,
        'row_id': 3,
      },
      {
        'role': 'assistant',
        'content': _answer,
        'reasoning': 'Summarise the emit result.',
        'reasoning_content': 'Summarise the emit result.',
        'finish_reason': 'stop',
        '_db_persisted': true,
        'message_uid': 'a-2',
        'timestamp': 1796057320.0,
        'row_id': 4,
      },
    ];

Future<ChatStore> _open(WidgetTester tester, RGateway gw) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(1260, 2700);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  final rows = _canonicalRows();
  gw.resumeReply = {
    'session_id': 'live-r67',
    'stored_session_id': 'stored-r67',
    'messages': rows,
    'message_count': rows.length,
  };
  // The history pull answers the legacy display projection for the same
  // conversation, so a later refresh agrees with the resume.
  gw.historyRows = [
    {'role': 'user', 'text': _prompt, 'timestamp': 1796057300.0, 'row_id': 1},
    {
      'role': 'assistant',
      'text': '',
      'reasoning': 'Query the emit log first.',
      'timestamp': 1796057310.0,
      'row_id': 2
    },
    {
      'role': 'tool',
      'name': 'terminal',
      'context': 'pack --log',
      'tool_call_id': 'call_1',
      'timestamp': 1796057311.0,
      'row_id': 3
    },
    {
      'role': 'assistant',
      'text': _answer,
      'reasoning': 'Summarise the emit result.',
      'timestamp': 1796057320.0,
      'row_id': 4
    },
  ];
  final store = ChatStore(config: _cfg, client: gw);
  addTearDown(store.dispose);
  await store.connect();
  await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: HomeScreen(storeOverride: store))));
  await tester.pump();
  await store.resumeSession('stored-r67');
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 60));
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a canonical resume hydrates the prompt and the reply',
      (tester) async {
    final gw = RGateway();
    final store = await _open(tester, gw);

    final prose = store.messages
        .where((m) => m.role == 'assistant' && m.text.isNotEmpty)
        .map((m) => m.text)
        .join('\n');
    expect(prose, contains('41 rows'),
        reason: 'the resume rows carry the answer in `content`; a hydrator that '
            'reads only `text` drops it and the screen shows traces only');

    final prompts = store.messages.where((m) => m.role == 'user').toList();
    expect(prompts, isNotEmpty,
        reason: 'a user row has no reasoning, so a `text`-only read drops it '
            'entirely and the conversation opens without its questions');

    expect(find.textContaining('41 rows', findRichText: true), findsOneWidget,
        reason: 'the reply is in the store but nothing painted it');
    expect(find.textContaining('what did the pack emit', findRichText: true),
        findsOneWidget,
        reason: 'the prompt is in the store but nothing painted it');
  });

  testWidgets('a resume row is never dropped for lacking `text`',
      (tester) async {
    final gw = RGateway();
    final store = await _open(tester, gw);
    // Two assistant rows survive: the reasoning-only segment and the answer.
    expect(store.messages.where((m) => m.role == 'assistant').length, 2,
        reason: 'the canonical snapshot has exactly two assistant rows');
  });
}
