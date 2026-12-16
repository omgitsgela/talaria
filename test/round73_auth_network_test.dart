import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/gateway/native_oauth.dart';
import 'package:talaria/src/gateway/oauth_flow.dart';
import 'package:talaria/src/store/app_model.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 73: sign-in-after-network-change cascade.
///
/// Field report: after a network change plus a fresh app launch the app
/// sometimes demands sign-in (burning a still-valid credential), and the
/// sign-in path sometimes appears to do nothing. These pure tests pin the
/// credential-preservation half of the fix; the widget half lives in
/// round73_auth_network_widget_test.dart.
///
/// Pure suite (no widget binding): real loopback sockets are allowed here,
/// secure storage is an in-memory fake, and the refresh transport is a
/// MockClient so a network switch can be modelled as a SocketException.
void main() {
  late FlutterSecureStoragePlatform original;
  setUp(() {
    original = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform({});
  });
  tearDown(() {
    FlutterSecureStoragePlatform.instance = original;
    AppModel.clientFactoryForTest = null;
  });

  // T1 (fix 1 + 2): a pre-dial refresh that fails at TRANSPORT while the
  // stored access token is outright expired must NOT fall through to a dial
  // that presents the dead token, and the resulting session_expired rejection
  // must NOT burn the still-valid refresh token in the vault.
  test('transport-failed refresh of an expired set preserves the vault and '
      'never dials the dead token', () async {
    // The gateway's bearer path answers an expired-but-refreshable token with
    // the same 401 session_expired as a dead session. Count ticket mints so we
    // can prove the dial never presented the expired token.
    var ticketHits = 0;
    final gw = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    gw.listen((req) async {
      if (req.uri.path.endsWith('/api/auth/ws-ticket')) {
        ticketHits++;
        req.response.statusCode = 401;
        req.response.write(jsonEncode({
          'error': 'session_expired',
          'reason': 'gateway restarted',
        }));
      } else {
        req.response.statusCode = 200;
        req.response.write('{}');
      }
      await req.response.close();
    });

    final base = 'http://127.0.0.1:${gw.port}';
    final tokenStore = OAuthTokenStore();
    // Seeded set: access token outright EXPIRED, refresh token still valid.
    final expired = NativeTokenSet(
        accessToken: 'expired-at',
        refreshToken: 'rt-still-valid',
        expiresAt: 1,
        provider: 'p',
        userId: 'u');
    await tokenStore.save(base, expired);

    // The network just changed: the refresh POST cannot reach the gateway.
    final runner = OAuthFlowRunner(
        store: tokenStore,
        httpClient: MockClient((req) async {
          throw const SocketException('network is unreachable');
        }));
    final cfg = GatewayConfig(url: base, oauthToken: 'expired-at');
    final store = ChatStore(
        config: cfg,
        client: GatewayClient(cfg, autoReconnect: false),
        oauthRunner: runner);
    addTearDown(() async {
      store.dispose();
      await gw.close(force: true);
    });

    // The connect cycle fails (the network is down), but it must fail as a
    // transient transport problem, not as a credential rejection.
    await expectLater(store.connect(), throwsA(anything));
    // Let any queued cleanup settle before inspecting the vault.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final vault = await tokenStore.load(base);
    expect(vault, isNotNull,
        reason: 'the vault set must survive a transport-failed refresh');
    expect(vault!.refreshToken, 'rt-still-valid',
        reason: 'the valid refresh token must not be burned');
    expect(vault.accessToken, 'expired-at');
    expect(await tokenStore.reauthNeededReason(base), isNull,
        reason: 'no reauth marker for a credential that was not rejected');
    expect(ticketHits, 0,
        reason: 'the dial must never present the known-expired token');
    expect(store.needsReauth, isFalse,
        reason: 'a transport failure is not a credential rejection');
  });

  // T2 (fix 3): a cold-start dial whose saved config has an EMPTY bearer but
  // whose vault holds a valid set must adopt the vault token, not dial bare.
  test('an empty-bearer dial adopts the vault token before connecting',
      () async {
    const base = 'https://gw.example.internal:9119';
    final tokenStore = OAuthTokenStore();
    await tokenStore.save(
        base,
        NativeTokenSet(
            accessToken: 'vault-at',
            refreshToken: 'rt',
            expiresAt: 9999999999,
            provider: 'p',
            userId: 'u'));
    final runner = OAuthFlowRunner(
        store: tokenStore,
        httpClient: MockClient((req) async {
          throw const SocketException('refresh must not be needed');
        }));
    // The saved snapshot lost its bearer (empty), but the vault still has it.
    final cfg = GatewayConfig(url: base, oauthToken: '');
    final client = _RecordingClient(cfg);
    final store =
        ChatStore(config: cfg, client: client, oauthRunner: runner);
    addTearDown(store.dispose);

    await expectLater(store.connect(), throwsA(anything));
    expect(client.presented, 'vault-at',
        reason: 'the dial must present the vault token, not a bare dial');
  });

  // T7 (fix 7): the auth gate closes 4401 BEFORE the WS accept, which uvicorn
  // renders as an HTTP 403 handshake denial. Dart surfaces that as a
  // WebSocketChannelException wrapping a WebSocketException(status 403), never
  // a close code, so the accept-then-close 4401 branch in _onDone cannot see
  // it. The dial must PARK with sign-in guidance, not fall into endless
  // generic backoff.
  test('a 403 WS handshake parks with sign-in guidance, not endless backoff',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      if (r.headers.value('upgrade')?.toLowerCase() != 'websocket') {
        r.response.statusCode = 404;
        await r.response.close();
        return;
      }
      // Reject the upgrade exactly like uvicorn turning the pre-accept 4401
      // gate close into an HTTP 403 handshake denial.
      r.response.statusCode = 403;
      await r.response.close();
    });
    final cfg = GatewayConfig(url: 'http://127.0.0.1:${server.port}');
    final store = ChatStore(
        config: cfg, client: GatewayClient(cfg, autoReconnect: false));
    addTearDown(() async {
      store.dispose();
      await server.close(force: true);
    });

    await expectLater(store.connect(), throwsA(isA<GatewayAuthError>()));
    expect(store.client.state, GwConnectionState.authRequired,
        reason: 'a gate 403 must park, not fall into generic backoff');
    // Let the state stream reach the store before reading its parked flag.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(store.needsReauth, isTrue,
        reason: 'the store must surface sign-in guidance for a gate rejection');
    expect(store.reauthExplanation, isNotEmpty);
  });

  // T4 (fix 8, F8): the interleaving IS the test. A pre-connect refresh POST is
  // held open; a fresh sign-in saves B; the store is disposed (orphaning the
  // in-flight refresh); ONLY THEN does the slow refresh answer arrive with a
  // rotated A'. The orphaned answer must never overwrite B. A sequential test
  // proves nothing.
  test('an orphaned slow refresh never overwrites a credential saved after it '
      'started', () async {
    const base = 'https://gw.example.internal:9119';
    final tokenStore = OAuthTokenStore();
    final setA = NativeTokenSet(
        accessToken: 'at-A',
        refreshToken: 'rt-A',
        expiresAt: 1,
        provider: 'p',
        userId: 'u');
    await tokenStore.save(base, setA);

    final refreshStarted = Completer<void>();
    final refreshGate = Completer<http.Response>();
    final runner = OAuthFlowRunner(
        store: tokenStore,
        httpClient: MockClient((req) async {
          if (req.url.path.contains('refresh')) {
            if (!refreshStarted.isCompleted) refreshStarted.complete();
            return refreshGate.future;
          }
          return http.Response('{}', 200);
        }));
    final cfg = GatewayConfig(url: base, oauthToken: 'at-A');
    final store = ChatStore(
        config: cfg, client: _RecordingClient(cfg), oauthRunner: runner);

    // Refresh #1 is in flight: the same refresh the pre-dial hook runs, held
    // open at the POST so the interleaving below lands while it is suspended.
    final refreshFuture = runner.refresh(base, setA);
    await refreshStarted.future;

    // A fresh sign-in completes and saves B while #1 is still open.
    final setB = NativeTokenSet(
        accessToken: 'at-B',
        refreshToken: 'rt-B',
        expiresAt: 9999999999,
        provider: 'p',
        userId: 'u');
    await tokenStore.save(base, setB);

    // The store is disposed: the in-flight refresh is now orphaned.
    store.dispose();

    // ONLY NOW does the slow refresh answer arrive, carrying a rotated A'.
    refreshGate.complete(http.Response(
        jsonEncode({
          'access_token': '***',
          'refresh_token': '***',
          'expires_at': 9999999999,
          'provider': 'p',
          'user_id': 'u',
        }),
        200));
    await refreshFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final vault = await tokenStore.load(base);
    expect(vault, isNotNull);
    expect(vault!.accessToken, 'at-B',
        reason: 'the orphaned refresh must not overwrite the fresh sign-in');
    expect(vault.refreshToken, 'rt-B',
        reason: 'the fresh refresh token must survive the stale rotation');
  });
}

/// A dial seam that runs the store's pre-connect hook, records the bearer the
/// dial would present, then stops (no socket). Lets a test observe exactly
/// which credential the dial path settled on.
class _RecordingClient extends GatewayClient {
  _RecordingClient(super.config);
  String? presented;
  bool ranBeforeConnect = false;

  @override
  Future<void> connect({bool isReconnect = false}) async {
    if (beforeConnect != null) {
      ranBeforeConnect = true;
      await beforeConnect!();
    }
    presented = config.oauthToken;
    throw GatewayError('stop after recording the presented credential');
  }

  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Stream<GatewayEvent> get events => const Stream.empty();
  @override
  Stream<ServerRequest> get serverRequests => const Stream.empty();
  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    throw GatewayError('not connected');
  }
  @override
  Future<void> close() async {}
}