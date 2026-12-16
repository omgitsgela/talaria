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
}