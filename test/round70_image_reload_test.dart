import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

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
import 'package:talaria/src/widgets/message_bubble.dart';

/// Round 70: a photo the user sent must still be there after the conversation
/// is re-opened.
///
/// Reported from the device: the image shows when it is first entered, and after
/// switching conversations (or restarting the app) the row is text only.
///
/// What the code actually does today, and why that is the bug:
///   * the send path stages the photo with `image.attach_bytes`, the gateway
///     writes it under its own media root and returns that path, and the durable
///     row names the image with an `@image:<server path>` token
///     (`tui_gateway/prompt_attachments.py`, and `ChatMessage`'s note about
///     `session_history.py::_build_persist_message_with_image_refs`);
///   * `AttachmentCache` keeps the bytes that came out of the picker, under that
///     same path, and the transcript draws from it
///     (`widgets/message_bubble.dart::_TranscriptImage`). It is explicitly
///     documented as process-local — so a switch, an eviction, or an app restart
///     empties it, and the row falls back to "Image unavailable";
///   * the host, which DOES have the bytes, is never asked. Its media read is a
///     real, auth-gated endpoint: `GET /api/media?path=...`
///     (`hermes_cli/web_routers/files.py`) returns
///     `{"data_url": "data:<mime>;base64,..."}`, restricted to the media roots,
///     extension-allowlisted and size-capped. The app already authenticates
///     against gated REST on this same config — the conversation roster comes
///     from `GET /api/sessions` with these headers.
///
/// So the fix is hydration, not caching: on load, ask the host for the images the
/// loaded rows name, and keep what it answers.

const _pngB64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
final _pngBytes = base64Decode(_pngB64);

const _imgA = '/home/user/.hermes/images/upload_a.png';
const _imgB = '/home/user/.hermes/images/upload_b.png';

final _cfg = GatewayConfig(url: 'http://localhost:1', token: 'dash-token');

class ImageGateway extends GatewayClient {
  ImageGateway() : super(_cfg);

  final pushed = StreamController<GatewayEvent>.broadcast(sync: true);
  final _requests = StreamController<ServerRequest>.broadcast(sync: true);
  final _stateCtl = StreamController<GwConnectionState>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];

  /// Rows `session.resume` answers for a given STORED id.
  Map<String, List<Map<String, dynamic>>> rowsByStored = const {};

  final GwConnectionState _state = GwConnectionState.open;

  @override
  GwConnectionState get state => _state;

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
        return _snapshot('live-1', 'stored-1');
      case 'session.resume':
        final stored = (params['session_id'] ?? '').toString();
        return {
          ..._snapshot('live-${stored.replaceAll('stored-', '')}', stored),
          'messages': rowsByStored[stored] ?? const <Map<String, dynamic>>[],
        };
      case 'config.set':
        return const {'value': ''};
      case 'config.get':
        return const {'value': '1', 'display': 'show'};
      default:
        return const <String, dynamic>{};
    }
  }

  /// Canonical shape: `subscription_id` + `authority_epoch` mark the authority,
  /// and rows are OpenAI-shaped (`content`, not `text`).
  Map<String, dynamic> _snapshot(String liveId, String storedId) => {
        'session_id': liveId,
        'stored_session_id': storedId,
        'subscription_id': 'sub-1',
        'authority_epoch': 3,
        'revision': 0,
        'execution_generation': 41,
        'replay_epoch': 1,
        'last_sequence': 7,
        'message_count': 0,
        'running': false,
        'pending': const <Object>[],
        'info': {'model': 'test-model', 'yolo': false},
      };
}

/// The gateway's media endpoint, faithful to
/// `hermes_cli/web_routers/files.py::get_media`: 404 missing, 413 too large,
/// and a `{"data_url": ...}` body when it answers.
class MediaEndpoint {
  final requests = <http.Request>[];

  /// path -> status (default 200 with [_pngB64]).
  Map<String, int> failWith = const {};
  Map<String, String> dataUrlByPath = const {};

  /// Held replies: path -> completer that must resolve before the reply lands.
  Map<String, Completer<void>> holds = const {};

  MockClient get client => MockClient((req) async {
        requests.add(req);
        final path = req.url.queryParameters['path'] ?? '';
        final hold = holds[path];
        if (hold != null) await hold.future;
        final status = failWith[path];
        if (status != null) {
          return http.Response(jsonEncode({'detail': 'no'}), status);
        }
        return http.Response(
            jsonEncode({
              'data_url':
                  'data:image/png;base64,${dataUrlByPath[path] ?? _pngB64}'
            }),
            200,
            headers: {'content-type': 'application/json'});
      });

  int get mediaCalls =>
      requests.where((r) => r.url.path == '/api/media').length;

  List<String> mediaPaths() => requests
      .where((r) => r.url.path == '/api/media')
      .map((r) => r.url.queryParameters['path'] ?? '')
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ImageGateway gw;
  late MediaEndpoint media;
  late ChatStore store;
  final created = <ChatStore>[];

  Future<void> boot(
      {Map<String, List<Map<String, dynamic>>> rows = const {},
      bool withSettle = true}) async {
    SharedPreferences.setMockInitialValues({});
    AttachmentCache.clear(); // process-global; a stale hit would fake a pass
    gw = ImageGateway();
    gw.rowsByStored = rows;
    media = MediaEndpoint();
    store = ChatStore(config: _cfg, client: gw, http: GatewayHttp(_cfg, client: media.client));
    created.add(store);
    await store.connect();
    if (withSettle) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Map<String, dynamic> userRow(String text) => {
        'role': 'user',
        'content': text,
      };

  tearDown(() {
    for (final s in created) {
      if (!s.isDisposed) s.dispose();
    }
    created.clear();
  });

  group('a re-opened conversation re-loads its photos', () {
    test('a hydrated @image: ref is fetched from the host and rendered again',
        () async {
      await boot(rows: {
        'stored-1': [
          {'role': 'assistant', 'content': 'Here is the photo you sent.'},
          userRow('look at this\n@image:$_imgA'),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // The row itself hydrates today; what is lost is the picture.
      final withRef =
          store.messages.where((m) => m.attachments.any((r) => r.contains(_imgA)));
      expect(withRef, isNotEmpty,
          reason: 'the durable row names the image by the staged path');

      expect(media.mediaPaths(), contains(_imgA),
          reason: 'the host has the bytes; it must be asked for them');
      final cached = AttachmentCache.bytesFor(_imgA);
      expect(cached, isNotNull,
          reason: 'a re-opened conversation shows its own photos again');
      expect(cached, _pngBytes);
    });

    test('the media read carries this gateway\'s auth, like the roster read',
        () async {
      await boot(rows: {
        'stored-1': [userRow('a photo\n@image:$_imgA')]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final req = media.requests.firstWhere((r) => r.url.path == '/api/media');
      expect(req.headers['X-Hermes-Session-Token'], 'dash-token',
          reason: 'GET /api/media is auth-gated; an unauthenticated read is a '
              '401 that would look like a missing photo');
    });

    test('the same photo twice is one read', () async {
      await boot(rows: {
        'stored-1': [
          userRow('first\n@image:$_imgA'),
          userRow('again\n@image:$_imgA'),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(media.mediaPaths().where((p) => p == _imgA).length, 1,
          reason: 'one ref, one read; a transcript of photos must not fan out');
      expect(AttachmentCache.bytesFor(_imgA), isNotNull);
    });

    test('a photo the host cannot serve is reported, not hidden', () async {
      await boot(rows: {
        'stored-1': [userRow('a photo\n@image:$_imgA')]
      });
      media.failWith = const {_imgA: 404};
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(AttachmentCache.bytesFor(_imgA), isNull);
      expect(store.messages.where((m) => m.text.contains('a photo')), isNotEmpty,
          reason: 'a failed image read must never drop the row it belongs to');
      expect(store.imagesDiagnostics, contains('not on the host'),
          reason: 'Settings has to be able to tell "the host has it not" from '
              '"this app never asked", and only for a read the host actually '
              'answered 404 to');
    });

    test('non-image refs and fetchable URLs are not sent to /api/media',
        () async {
      await boot(rows: {
        'stored-1': [
          userRow('a file\n@file:/home/user/notes.txt'),
          userRow('a link image\nhttps://cdn.example.invalid/pic.png'),
        ]
      });
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(media.mediaCalls, 0,
          reason: 'a file ref is not an image, and an http image the phone can '
              'fetch itself does not need the gateway as a proxy');
    });

    test('a reply that lands after a switch cannot be attributed elsewhere',
        () async {
      await boot(rows: {
        'stored-1': [userRow('a photo\n@image:$_imgA')],
        'stored-2': [userRow('another\n@image:$_imgB')],
      });
      media.holds = {_imgA: Completer<void>()};
      final opening = store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // The user leaves before the image read comes back.
      await store.resumeSession('stored-2');
      media.holds[_imgA]!.complete();
      await opening;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.activeStoredSessionId, 'stored-2');
      expect(store.loadingSession, isFalse,
          reason: 'a late image answer must not leave a spinner up');
      // Going back re-reads the rows and finds the bytes already kept: no second
      // fetch for the same path.
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(media.mediaPaths().where((p) => p == _imgA).length, 1);
      expect(AttachmentCache.bytesFor(_imgA), isNotNull);
    });

    test('bytes too large to keep are reported as such', () async {
      // AttachmentCache refuses a single entry above maxEntryBytes. Silently
      // dropping it would make the diagnostics claim a photo this app cannot
      // draw.
      final big = base64Encode(Uint8List(AttachmentCache.maxEntryBytes + 1));
      await boot(rows: {
        'stored-1': [userRow('a huge photo\n@image:$_imgB')]
      });
      media.dataUrlByPath = {_imgB: big};
      await store.resumeSession('stored-1');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(AttachmentCache.bytesFor(_imgB), isNull);
      expect(store.imagesDiagnostics, contains('too large'),
          reason: 'the honest line for a host-served photo this device will not '
              'hold is that it is too large, not that nothing was found');
    });

    testWidgets('the hydrated row draws the image instead of the placeholder',
        (tester) async {
      await boot(rows: {
        'stored-1': [userRow('a photo\n@image:$_imgA')]
      }, withSettle: false);
      await store.resumeSession('stored-1');
      await store.refreshTranscriptImages();
      final row = store.messages.firstWhere((m) => m.attachments.isNotEmpty);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: MessageBubble(message: row.copy(), isUser: true))));
      expect(find.byType(Image), findsOneWidget,
          reason: 'the user asked for the photo to come back, not for a note '
              'saying it is unavailable');
      expect(find.textContaining('Image unavailable'), findsNothing);
      store.dispose();
    });
  });
}
