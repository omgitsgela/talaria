import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:talaria/src/app_scope.dart';
import 'package:talaria/src/gateway/client.dart';
import 'package:talaria/src/gateway/config.dart';
import 'package:talaria/src/gateway/http_service.dart';
import 'package:talaria/src/gateway/native_oauth.dart';
import 'package:talaria/src/gateway/oauth_flow.dart';
import 'package:talaria/src/screens/connection_screen.dart';
import 'package:talaria/src/screens/home_screen.dart';
import 'package:talaria/src/store/app_model.dart';
import 'package:talaria/src/store/chat_store.dart';

/// Round 73 widget half: the sign-in-after-network-change cascade as it shows
/// on the connection screen and the home connection sheet.
///
/// Widget-suite rule: no real sockets. Every client is a fake or a throwing
/// default, and the HTTP prober is a MockClient, so nothing dials a live host.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FlutterSecureStoragePlatform original;
  setUp(() {
    original = FlutterSecureStoragePlatform.instance;
    ConnectionScreen.httpFactoryForTest = null;
    AppModel.clientFactoryForTest = null;
    ConnectionScreen.oauthStoreForTest = null;
  });
  tearDown(() {
    FlutterSecureStoragePlatform.instance = original;
    ConnectionScreen.httpFactoryForTest = null;
    AppModel.clientFactoryForTest = null;
    ConnectionScreen.oauthStoreForTest = null;
  });

  const base = 'https://gw.example.com:9119';
  const tokenKey = 'talaria.oauth.$base';
  const markerKey = 'talaria.reauth.$tokenKey';

  // T3 (fix 4): a reauth marker recorded against an OLDER credential must not
  // wipe a NEWER usable set the vault now holds. The field stays hydrated and
  // Connect stays actionable; the ended-session banner is replaced by refresh
  // wording. RED before fix: _loadReauthState cleared the field unconditionally.
  testWidgets('a newer usable vault set survives a stale reauth marker',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    // The saved record carries the OLD rejected bearer; the vault holds a
    // NEWER refreshable set saved by a sign-in that landed after the marker.
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({
      tokenKey: jsonEncode({
        'accessToken': 'newer-at',
        'refreshToken': 'rt-new',
        'expiresAt': 9999999999,
        'provider': 'basic',
        'userId': 'hermes',
      }),
      markerKey: 'session_expired',
    });
    ConnectionScreen.httpFactoryForTest = (cfg) => GatewayHttp(cfg,
        client: MockClient((req) async {
          if (req.url.path == '/api/status') {
            return http.Response(
                jsonEncode({'ok': true, 'auth_flows': ['native_pkce']}), 200);
          }
          return http.Response('', 404);
        }));
    AppModel.clientFactoryForTest = (cfg) => _PlainFailClient(cfg);
    final model = AppModel(
        saved: GatewayConfig(url: base, oauthToken: 'old-rejected-at'),
        oauthRunner: _FakeRunner());
    await tester.pumpWidget(MaterialApp(home: ConnectionScreen(model: model)));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 900)); // discovery + vault
    await tester.tap(find.text('OAuth bearer'));
    await tester.pump(const Duration(milliseconds: 60));

    final bearer = tester.widget<TextFormField>(find.ancestor(
        of: find.text('Bearer token'), matching: find.byType(TextFormField)));
    expect(bearer.controller?.text, 'newer-at',
        reason: 'a newer usable vault set must not be wiped by a stale marker '
            'recorded against an older credential');
    final connect =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Connect'));
    expect(connect.onPressed, isNotNull,
        reason: 'Connect must stay actionable when a usable credential exists');
    expect(find.byKey(const ValueKey('reauth_needed_banner')), findsNothing,
        reason: 'the ended-session banner must not condemn a usable set');
    model.dispose();
  });

  // T5 (fix 5): after a browser sign-in resolves, the follow-up dial can hang
  // on a flaky network. The screen must re-arm its buttons and show the failure
  // after the same 25s watchdog the plain Connect path uses, instead of sitting
  // disabled for minutes. RED before fix: _signInOAuth awaited connect with no
  // watchdog.
  testWidgets('a hung post-sign-in dial re-arms the screen after the watchdog',
      (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'),
            (call) async => null);
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance
        .defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'), null));
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    ConnectionScreen.httpFactoryForTest = (cfg) => GatewayHttp(cfg,
        client: MockClient((req) async => http.Response('{}', 404)));
    // The dial hangs forever on a Completer; only the watchdog can free the UI.
    final hang = Completer<void>();
    AppModel.clientFactoryForTest = (cfg) => _ControlledClient(cfg, hang.future);
    final model = AppModel(
        oauthRunner: _FakeRunner(), openBrowser: (_) async {});
    await tester.pumpWidget(MaterialApp(home: ConnectionScreen(model: model)));
    await tester.pump();
    await tester.tap(find.text('Or sign in with Hermes'));
    // Let the (instant) fake sign-in resolve and the hang begin.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Connecting…'), findsOneWidget,
        reason: 'the post-sign-in dial is in flight');
    // Advance past the 25s watchdog.
    await tester.pump(const Duration(seconds: 26));
    await tester.pump();
    final connect =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Connect'));
    expect(connect.onPressed, isNotNull,
        reason: 'the watchdog must re-arm Connect when the dial outlives it');
    expect(find.byKey(const ValueKey('connect_error_banner')), findsOneWidget,
        reason: 'the screen must explain the stalled dial, not sit silent');
    hang.completeError(GatewayError('dial finally timed out'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
  });

  // T6 (fix 6): the Home sheet's "Sign in again" must not fire-and-forget. When
  // the fresh credential's follow-up dial fails at transport, the user must see
  // the failure (a SnackBar carrying the store's wording), not silence. RED
  // before fix: unawaited(app.reauthSignIn()) swallowed the false result.
  testWidgets('a failed home reauth surfaces the failure instead of silence',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'),
            (call) async => null);
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance
        .defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'), null));
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    AppModel.clientFactoryForTest = (cfg) => _ReauthTransportClient(cfg);
    final model = AppModel(
        saved: GatewayConfig(url: base, oauthToken: 'dead'),
        oauthRunner: _FakeRunner(),
        openBrowser: (_) async {});
    final store = model.store!;
    await tester.pumpWidget(AppScope(
        model: model,
        child: MaterialApp(home: HomeScreen(storeOverride: store))));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    // Open the connection sheet from the offline pill.
    await tester.tap(find.text('offline'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_sign_in_again')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home_sign_in_again')));
    // Let the sheet pop, the (instant) sign-in resolve, and the follow-up dial
    // fail; the SnackBar then animates in.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SnackBar), findsOneWidget,
        reason: 'a failed reauth must reach the user, not vanish');
    expect(find.textContaining('network unreachable'), findsOneWidget,
        reason: 'the SnackBar must carry the store failure wording');
    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
  });

  // T6b (fix 6): tapping "Sign in again" while a flow is already active must
  // refuse a second concurrent flow with a visible message, not stack browsers.
  // RED before fix: no guard, so a second flow started silently.
  testWidgets('a second sign-in tap while a flow is active is refused',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'),
            (call) async => null);
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance
        .defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('talaria/foreground'), null));
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    AppModel.clientFactoryForTest = (cfg) => _ReauthTransportClient(cfg);
    final runner = _ActiveRunner();
    final model = AppModel(
        saved: GatewayConfig(url: base, oauthToken: 'dead'),
        oauthRunner: runner,
        openBrowser: (_) async {});
    final store = model.store!;
    await tester.pumpWidget(AppScope(
        model: model,
        child: MaterialApp(home: HomeScreen(storeOverride: store))));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.text('offline'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home_sign_in_again')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Sign-in already in progress'), findsOneWidget,
        reason: 'an active flow must block a second concurrent sign-in');
    expect(runner.calls, 0,
        reason: 'the guard must not start a second resolveToken flow');
    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
  });
}

/// A dial seam that returns a caller-controlled future, so a test can hold the
/// connect open and let only the watchdog (or a superseding dial) resolve it.
class _ControlledClient extends GatewayClient {
  _ControlledClient(super.config, this.dial);
  final Future<void> dial;
  @override
  Future<void> connect({bool isReconnect = false}) => dial;
  @override
  Future<Map<String, dynamic>> request(String method,
      [Map<String, dynamic> params = const {}, int timeoutMs = 120000]) async {
    if (method == 'session.create') return {'session_id': 'new-live'};
    return {};
  }
  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Stream<GatewayEvent> get events => const Stream.empty();
  @override
  Stream<ServerRequest> get serverRequests => const Stream.empty();
}

class _FakeRunner extends OAuthFlowRunner {
  _FakeRunner() : super(store: OAuthTokenStore());

  @override
  Future<NativeTokenSet> resolveToken(
    GatewayConfig config, {
    required Future<void> Function(Uri url) openBrowser,
    FutureOr<String> Function(String status)? onStatus,
    bool forceInteractive = false,
  }) async {
    return NativeTokenSet(
        accessToken: 'at-fake', refreshToken: '', expiresAt: 9999999999);
  }
}

class _PlainFailClient extends GatewayClient {
  _PlainFailClient(super.config);

  @override
  Future<void> connect({bool isReconnect = false}) async {
    throw GatewayError('WebSocket connection failed: network unreachable');
  }

  @override
  Stream<GwConnectionState> get stateChanges => const Stream.empty();
  @override
  Stream<GatewayEvent> get events => const Stream.empty();
  @override
  Stream<ServerRequest> get serverRequests => const Stream.empty();
}

/// Rejects the initial dial like the auth gate (so the Home sheet offers Sign
/// in again), but the reauth re-dial fails at TRANSPORT, exercising the silent
/// failure path fix 6 must surface.
class _ReauthTransportClient extends GatewayClient {
  _ReauthTransportClient(super.config);

  @override
  Future<void> connect({bool isReconnect = false}) async {
    if (isReconnect) {
      throw GatewayError('WebSocket connection failed: network unreachable');
    }
    throw GatewayAuthError('Gateway rejected the stored sign-in (HTTP 401)',
        sessionExpired: true, reason: 'gateway restarted');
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
    throw GatewayError('gateway not connected');
  }
  @override
  void close() {}
}

/// A runner that reports an already-active sign-in flow, so the Home guard can
/// be exercised without binding a real loopback socket in the widget sandbox.
class _ActiveRunner extends OAuthFlowRunner {
  _ActiveRunner() : super(store: OAuthTokenStore());
  int calls = 0;

  @override
  bool get isSigningIn => true;

  @override
  Future<NativeTokenSet> resolveToken(
    GatewayConfig config, {
    required Future<void> Function(Uri url) openBrowser,
    FutureOr<String> Function(String status)? onStatus,
    bool forceInteractive = false,
  }) async {
    calls++;
    return NativeTokenSet(
        accessToken: 'at-fake', refreshToken: '', expiresAt: 9999999999);
  }
}