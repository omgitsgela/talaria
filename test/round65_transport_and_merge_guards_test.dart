import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 65 transport and merge guards.
///
/// The gateway reuses ONE code for two opposite conditions, and the durable
/// transcript splits a turn into rows the client does not render one-for-one.
/// Both facts were invisible to the existing suite: the first made a contract
/// break look like a disconnect, the second is a shape a reply can be erased by.
final _cfg = GatewayConfig(url: 'http://example.internal:9119');

class FakeRpc extends GatewayClient {
  FakeRpc() : super(_cfg);
  final _pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final calls = <String, List<Map<String, dynamic>>>{};
  final order = <String>[];
  Map<String, Map<String, dynamic>> replies = {};
  Map<String, GatewayError> failures = {};
  int resumeCalls = 0;

  @override
  GwConnectionState get state => GwConnectionState.open;
  @override
  Stream<GatewayEvent> get events => _pushed.stream;
  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Future<void> connect({bool isReconnect = false}) async {}

  void emit(String type, Map<String, dynamic> data, {String sid = 'live'}) =>
      _pushed.add(GatewayEvent(type: type, sessionId: sid, payload: data));

  List<Map<String, dynamic>> sent(String method) => calls[method] ?? const [];

  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    (calls[method] ??= <Map<String, dynamic>>[]).add(params);
    order.add('$method ${jsonEncode(params)}');
    if (method == 'session.resume') resumeCalls++;
    final fail = failures[method];
    if (fail != null) {
      failures.remove(method); // one-shot, so a retry path is observable
      throw fail;
    }
    return replies[method] ??
        switch (method) {
          'session.resume' => {
              'session_id': 'live',
              'stored_session_id': 'stored',
              'messages': const <Map<String, dynamic>>[],
              'execution_generation': 7,
            },
          'prompt.submit' => {'status': 'streaming'},
          'session.history' => {'messages': const <Map<String, dynamic>>[]},
          _ => <String, dynamic>{},
        };
  }

  @override
  Future<void> dispose() async {
    await _pushed.close();
  }
}

ChatStore storeOn(FakeRpc rpc) => ChatStore(config: _cfg, client: rpc);

void main() {
  group('a param refusal is never mistaken for a lost session', () {
    test('4001 invalid_params does not re-resume and resend', () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      rpc.failures['prompt.submit'] = GatewayError(
        'invalid_params',
        code: 4001,
        method: 'prompt.submit',
        data: {'reason': 'invalid_params', 'fields': ['text']},
      );

      await store.send('does this land?');

      expect(rpc.sent('prompt.submit').length, 1,
          reason: 'a refused payload was resent: the gateway already said no, '
              'and a duplicate submit can run a turn twice. '
              'calls: ${rpc.order.join(' -> ')} | status: ${store.statusLine}');
      expect(rpc.resumeCalls, 1,
          reason: 'only the initial attach should have resumed; a param refusal '
              'is not a stale runtime and must not trigger resume recovery');
      expect(store.statusLine, contains('text'),
          reason: 'the contract break must name the field the gateway rejected');
      store.dispose();
    });

    test('4001 session-not-found still recovers by re-resuming once', () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      // The sidecar's meaning of the same code: the runtime was reaped.
      rpc.failures['prompt.submit'] =
          GatewayError('session not found', code: 4001, method: 'prompt.submit');

      final ok = await store.send('lands after a re-attach');

      expect(ok, isTrue);
      expect(rpc.sent('prompt.submit').length, 2);
      expect(rpc.resumeCalls, 2, reason: 'the documented recovery re-resumes on the stored id');
      store.dispose();
    });

    test('a refusal names the rpc it belongs to', () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      rpc.failures['session.compress'] = GatewayError(
        'invalid_params',
        code: 4001,
        method: 'session.compress',
        data: {'reason': 'invalid_params', 'fields': ['session_id']},
      );

      await store.compressSession(storedId: 'stored');

      final status = store.statusLine;
      expect(status, contains('session.compress'),
          reason: 'a background read and a send produce the identical banner '
              'unless the refused rpc is named');
      expect(status, contains('session_id'));
      store.dispose();
    });
  });

  group('the durable read never erases prose it did not carry', () {
    test('an empty segment row cannot blank a live row that holds the answer',
        () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      await store.send('rerun the pack');

      // A turn that streamed in: one row, reasoning + the answer.
      rpc.emit('message.start', {});
      rpc.emit('reasoning.delta', {'text': 'checking the pack'});
      rpc.emit('message.delta', {'text': 'The pack is clean now.'});
      rpc.emit('message.complete', {'text': 'The pack is clean now.'});
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // A durable read of the SAME transcript shape (same length, same roles)
      // whose assistant row carries no text — the shape of a segment that ended
      // in a tool call. Position alone is not evidence the reply is gone.
      rpc.replies['session.history'] = {
        'messages': [
          {'role': 'user', 'text': 'rerun the pack', 'timestamp': 1.0},
          {'role': 'assistant', 'text': '', 'reasoning': 'checking the pack', 'timestamp': 2.0},
        ],
      };
      rpc.emit('sessions.changed', {});
      await Future<void>.delayed(const Duration(milliseconds: 1300));

      expect(
        store.messages
            .lastWhere((m) => m.role == 'assistant')
            .text,
        'The pack is clean now.',
        reason: 'the reply was overwritten by a durable row that carries no '
            'text: the conversation would show only a thinking trace',
      );
      store.dispose();
    });

    test('a live stream ahead of the durable rows keeps its answer', () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      await store.send('is it done yet');
      // The turn answered live: one assistant row holding the prose.
      rpc.emit('message.start', {});
      rpc.emit('message.delta', {'text': 'Done — the render finished at 1080p30.'});
      // The durable read lags a segment behind: the row for the segment that is
      // still open has no text yet, and one extra row exists. Different length,
      // so this takes the replacement path, not the same-roles branch.
      rpc.replies['session.history'] = {
        'messages': [
          {'role': 'user', 'text': 'is it done yet', 'timestamp': 1.0},
          {'role': 'assistant', 'text': '', 'reasoning': 'Checking the render log.', 'timestamp': 2.0},
          {'role': 'assistant', 'text': 'Done — the render finished at 1080p30.', 'timestamp': 3.0},
        ],
      };
      rpc.emit('sessions.changed', {});
      await Future<void>.delayed(const Duration(milliseconds: 1300));

      final answers = store.messages
          .where((m) => m.role == 'assistant')
          .map((m) => m.text)
          .where((t) => t.isNotEmpty)
          .toList();
      expect(answers, containsAll(['Done — the render finished at 1080p30.']),
          reason: 'the replacement path deleted the answer because the durable '
              'row at that position had not been written yet');
      store.dispose();
    });

    test('a durable read that DOES carry text still updates the row', () async {
      final rpc = FakeRpc();
      final store = storeOn(rpc);
      await store.connect();
      await store.resumeSession('stored');
      await store.send('hi');
      rpc.emit('message.start', {});
      rpc.emit('message.delta', {'text': 'partial'});
      rpc.emit('message.complete', {'text': 'partial'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      rpc.replies['session.history'] = {
        'messages': [
          {'role': 'user', 'text': 'hi', 'timestamp': 1.0},
          {'role': 'assistant', 'text': 'the full settled answer', 'timestamp': 2.0},
        ],
      };
      rpc.emit('sessions.changed', {});
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(store.messages.lastWhere((m) => m.role == 'assistant').text,
          'the full settled answer');
      store.dispose();
    });
  });

  test('already_streamed=false never duplicates a sentence held in an earlier part',
      () async {
    final rpc = FakeRpc();
    final store = storeOn(rpc);
    await store.connect();
    await store.resumeSession('stored');
    rpc.emit('message.start', {});
    // Commentary streamed, then the tool it announced, then the SAME sentence
    // sealed with already_streamed=false. The old endsWith heuristic appended it
    // a second time because the tail matched.
    rpc.emit('message.delta', {'text': 'I will rebuild the pack now.'});
    rpc.emit('tool.start', {'tool_id': 't1', 'name': 'terminal', 'phase': 'start'});
    rpc.emit('message.interim', {
      'text': 'I will rebuild the pack now.',
      'already_streamed': false,
    });
    final text = store.messages.lastWhere((m) => m.role == 'assistant').text;
    expect('I will rebuild the pack now.'.allMatches(text).length, 1,
        reason: 'the gateway said this segment was never streamed, yet it is '
            'already on screen: appending it twice reads as a stutter');
    store.dispose();
  });

  group('the client refuses a payload it knows the gateway will reject', () {
    test('a null param value never leaves the device', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final frames = <String>[];
      server.listen((r) async {
        if (r.uri.path == '/api/auth/ws-ticket') {
          r.response.write(jsonEncode({'ticket': 't'}));
          await r.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(r);
        ws.listen((raw) => frames.add(raw.toString()));
      });
      final client = GatewayClient(
          GatewayConfig(url: 'http://127.0.0.1:${server.port}', oauthToken: 'oauth'));
      try {
        await client.connect();
        await expectLater(
          client.request('session.title', {'session_id': 's', 'title': null}),
          throwsA(isA<GatewayError>().having(
              (e) => e.message,
              'names the empty parameter',
              contains('title'))),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        // The client's own handshake frames are expected; what must be absent
        // is the call we refused to make.
        expect(frames.any((f) => f.contains('session.title')), isFalse,
            reason: 'a null in a payload answers 4001 invalid_params at the '
                'gateway; it must be refused locally, where the key can be named');
        client.close();
      } finally {
        await client.dispose();
        await server.close(force: true);
      }
    });

    test('an error reply carries the rpc it belongs to', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        if (r.uri.path == '/api/auth/ws-ticket') {
          r.response.write(jsonEncode({'ticket': 't'}));
          await r.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(r);
        ws.listen((raw) {
          final frame = jsonDecode(raw.toString()) as Map<String, dynamic>;
          if (frame['method'] == 'session.usage') {
            ws.add(jsonEncode({
              'jsonrpc': '2.0',
              'id': frame['id'],
              'error': {
                'code': 4001,
                'message': 'invalid_params',
                'data': {'reason': 'invalid_params', 'fields': ['session_id']},
              },
            }));
          }
        });
      });
      final client = GatewayClient(
          GatewayConfig(url: 'http://127.0.0.1:${server.port}', oauthToken: 'oauth'));
      try {
        await client.connect();
        GatewayError? err;
        try {
          await client.request('session.usage', {'session_id': 'gone'});
        } on GatewayError catch (e) {
          err = e;
        }
        expect(err, isNotNull);
        expect(err!.method, 'session.usage',
            reason: 'the pending table holds one id at a time; a banner without '
                'the method cannot tell a refused send from a background read');
        expect(err.isParamRefusal, isTrue);
        expect(err.toString(), contains('session.usage'));
        expect(err.toString(), contains('session_id'));
      } finally {
        client.close();
        await client.dispose();
        await server.close(force: true);
      }
    });
  });
}
