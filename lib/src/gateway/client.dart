import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocketException;
import 'dart:math';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'config.dart';
import 'http_service.dart';

enum GwConnectionState { idle, connecting, open, closed, error, reconnecting, authRequired }

/// Event envelope the gateway emits:
/// `{"jsonrpc":"2.0","method":"event","params":{"type":..., "session_id":..., "seq":N, "payload":{...}}}`
class GatewayEvent {
  const GatewayEvent({
    required this.type,
    this.sessionId,
    this.seq,
    this.payload = const {},
  });

  final String type;
  final String? sessionId;
  final int? seq;
  final Map<String, dynamic> payload;

  factory GatewayEvent.fromParams(Map<String, dynamic> p) => GatewayEvent(
        type: (p['type'] ?? '') as String,
        sessionId: p['session_id'] as String?,
        seq: p['seq'] is int ? p['seq'] as int : null,
        payload: p['payload'] is Map<String, dynamic>
            ? p['payload'] as Map<String, dynamic>
            : const {},
      );

  String get text => (payload['text'] ?? '') as String;
  String get name => (payload['name'] ?? '') as String;

  /// The id of a pending approval/clarify prompt.
  ///
  /// A canonical gateway names it `prompt_id`
  /// (`gateway/session_pending_controls.py::register` publishes
  /// `{kind, prompt_id, execution_generation, ...}`); a pre-canonical sidecar
  /// gateway names the same thing `request_id`. Read both so one card shape
  /// serves either backend, and answer with the name THAT gateway declared
  /// (see `ChatStore._respondParams`).
  String get promptId =>
      (payload['prompt_id'] ?? payload['request_id'] ?? '').toString();

  /// True when the prompt came from a canonical gateway, i.e. the answer must
  /// carry `prompt_id` + `execution_generation` and nothing else.
  bool get isCanonicalPrompt => payload['prompt_id'] is String;

  /// The execution generation a control verb must be fenced with.
  int? get executionGeneration {
    final raw = payload['execution_generation'];
    return raw is num ? raw.toInt() : null;
  }
}

class GatewayError implements Exception {
  GatewayError(this.message, {this.code, this.data, this.method});
  final String message;
  final int? code;
  final Object? data;

  /// Which RPC this refusal belongs to.
  ///
  /// A banner that says only "invalid params" cannot be acted on: this app makes
  /// dozens of calls, several of them best-effort background reads that fire at
  /// the same moment a send does, and without the method name a refused
  /// `session.active_list` looks exactly like "your message failed to send".
  final String? method;

  /// The gateway's own domain reason, when it sent one (`data.reason`).
  ///
  /// Named `refusalReason`, not `reason`: `GatewayAuthError` already carries a
  /// `reason` field meaning something else (why the AUTH gate said no), and a
  /// field there would shadow this getter — the errors where the wording matters
  /// most would then report the wrong word.
  String get refusalReason {
    final d = data;
    if (d is Map && d['reason'] is String) return (d['reason'] as String);
    return '';
  }

  /// True when the gateway refused THIS APP'S PAYLOAD rather than telling us the
  /// session went away.
  ///
  /// The two share one code. The canonical dispatcher (`gateway/session_controls.py`)
  /// answers `4001 invalid_params` when a param fails the closed contract, and
  /// the older sidecar answers `4001` "session not found" when a runtime was
  /// reaped. Same number, opposite meanings: one is a bug in this app that
  /// retrying cannot fix, the other is recoverable by re-attaching. Treating the
  /// first as the second hides the diagnosis and repeats a refused request.
  bool get isParamRefusal =>
      refusalReason == 'invalid_params' ||
      message == 'invalid_params' ||
      message.startsWith('invalid params for');

  /// Why the gateway refused, in its own words.
  ///
  /// A canonical gateway names the EXACT param key its closed contract refused
  /// (`data.fields`) and the domain reason for a handler refusal
  /// (`data.reason`, e.g. `stale_generation`). Dropping that turned a one-line
  /// diagnosis into "invalid_params" with no way to tell which of dozens of
  /// calls was meant.
  String get serverDetail {
    final d = data;
    if (d is! Map) return '';
    final parts = <String>[];
    final fields = d['fields'];
    if (fields is List && fields.isNotEmpty) {
      parts.add(fields.map((e) => e.toString()).join(', '));
    }
    final reason = d['reason'];
    if (reason is String && reason.isNotEmpty && reason != message) {
      parts.add(reason);
    }
    final detail = d['detail'];
    if (detail is String && detail.isNotEmpty) parts.add(detail);
    return parts.join(' — ');
  }

  @override
  String toString() {
    final detail = serverDetail;
    // The method rides AFTER the 'GatewayError(N): ' prefix because
    // ChatStore._shortError strips that prefix for the banner: putting the
    // method inside the parentheses would hide it exactly where the user needs
    // it to tell a refused background read apart from a failed send.
    return 'GatewayError(${code ?? '-'}): $message'
        '${method == null ? '' : ' ($method)'}'
        '${detail.isEmpty ? '' : ' [$detail]'}';
  }
}

/// A dial rejected by the gateway's auth gate, carrying what the server said.
/// The server distinguishes a terminal rejection (the credential is dead —
/// retrying it forever is a credential-eating backoff loop) from a transient
/// failure. `sessionExpired` means the server knows the session is over
/// (e.g. a gateway restart or a revocation); `unauthenticated` means the
/// presented credential simply was not accepted.
class GatewayAuthError extends GatewayError {
  GatewayAuthError(super.message,
      {required this.sessionExpired, this.reason = '', this.loginUrl});

  /// True when the server named the session dead: stored credentials must be
  /// dropped and a fresh sign-in is the only way back in.
  final bool sessionExpired;
  final String reason;

  /// The gateway's own sign-in page, when it offered one.
  final String? loginUrl;
}

/// JSON-RPC 2.0 client over the Hermes tui_gateway WebSocket sidecar.
///
/// Mirrors apps/shared/src/json-rpc-gateway.ts: request/response pairing by
/// id, `event`-method push frames, `gateway.ping` heartbeat (15s), per-session
/// seq watermarks + `session.events.since` replay on reconnect, and
/// full-jitter exponential backoff auto-reconnect (apps/desktop reconnect-backoff.ts:
/// base 300ms, cap 15s, delay = random * min(cap, base * 2^attempt)).
/// A request FROM the gateway that this client must ANSWER: an approval
/// decision, a sudo password, a secret value.
///
/// The gateway writes these as ordinary JSON-RPC request frames
/// (`{"jsonrpc":"2.0","id":N,"method":"approval","params":{...}}`) and holds
/// the agent until the matching reply arrives or its own timeout fires. They
/// carry an `id` exactly like a response to one of our calls does, which is why
/// a client that treats every id-carrying frame as a response silently drops
/// them and leaves the agent parked.
///
/// The method set is the gateway's `SERVER_REQUESTS` contract
/// (`tui_gateway/contracts/server_requests.py`).
class ServerRequest {
  const ServerRequest({
    required this.id,
    required this.method,
    this.params = const {},
    this.sessionId,
  });

  final Object id;
  final String method;
  final Map<String, dynamic> params;
  final String? sessionId;

  /// The id of the exact approval this resolves.
  String get requestId => (params['request_id'] ?? '').toString();

  /// Choices the gateway will accept, e.g. once/session/always/deny.
  List<String> get approvalChoices {
    final raw = params['choices'];
    if (raw is List) {
      return raw.map((e) => e.toString()).toList(growable: false);
    }
    return const <String>['once', 'deny'];
  }

  /// True when the expected answer is one string under `value`: the sudo
  /// password and secret prompts, and the vault/GUI reads.
  bool get wantsValue => const <String>{
        'sudo',
        'secret',
        'vault.unlock_prompt',
        'vault.save_login',
        'vault.code',
        'terminal.read',
        'preview.read',
        'window.read',
        'preview.act',
        'tour',
      }.contains(method);
}

/// Classify an inbound frame: a request FROM the gateway that we must answer,
/// or null when it is a response to one of our own calls, or an event.
///
/// This one distinction is what the app got wrong. A request and a response both
/// carry `id`; only a request carries `method`. Code that treats every
/// id-carrying frame as a response finds no pending call and returns, which
/// silently drops approvals and sudo prompts while the agent waits for its
/// timeout. Extracted and pure so that mistake stays testable.
ServerRequest? serverRequestFromFrame(Map<String, dynamic> frame) {
  final id = frame['id'];
  if (id == null || (id is! String && id is! int)) return null;
  final method = frame['method'];
  // `event` frames carry params but are one-way notifications, not requests.
  if (method is! String || method == 'event') return null;
  final rawParams = frame['params'];
  final params =
      rawParams is Map<String, dynamic> ? rawParams : const <String, dynamic>{};
  return ServerRequest(
    id: id,
    method: method,
    params: params,
    sessionId: params['session_id'] as String?,
  );
}

class GatewayClient {
  GatewayClient(this.config, {this.autoReconnect = true})
      : _rng = Random();

  final GatewayConfig config;

  /// When true (default), a non-manual close/error schedules a backoff reconnect.
  /// Set false in tests or when the owner wants to drive reconnection itself.
  final bool autoReconnect;
  final Random _rng;

  /// Invoked before each (re)connect that re-authenticates. The store uses this
  /// to refresh an expired OAuth token in [config.oauthToken] and mint fresh
  /// tickets. Failures are surfaced as connection errors.
  Future<void> Function()? beforeConnect;

  /// Backoff tuning (defaults match the desktop).
  final int baseBackoffMs = 300;
  final int capBackoffMs = 15000;

  final _pending = <String, Completer<Map<String, dynamic>>>{};
  final _eventController = StreamController<GatewayEvent>.broadcast();
  final _stateController = StreamController<GwConnectionState>.broadcast();
  final _requestController = StreamController<ServerRequest>.broadcast();

  IOWebSocketChannel? _channel;
  StreamSubscription? _sub;
  int _idSeq = 0;
  int _hbSeq = 0;
  Timer? _hbTimer;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  DateTime _lastInbound = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, int> _lastSeenSeq = {};
  String? _replayEpoch;
  bool _replayInFlight = false;
  Map<String, List<GatewayEvent>>? _replayHold;
  bool _manualClose = false;
  bool _disposed = false;
  bool _connectInFlight = false;

  /// Shared connection future: the primary connect() returns this, and any
  /// concurrent connect() call made while one is in flight returns the same
  /// future. It completes cleanly only when the socket is actually open, and
  /// with a [GatewayError] on any failure or cancellation — cancellation
  /// therefore never reports a successful open to callers.
  Completer<void>? _connectCompleter;
  int _joinerCount = 0;

  /// Incremented on every new connect attempt and by every close()/dispose().
  /// Every await-continuation in connect() captures the generation it was
  /// created in and re-validates it, and every channel callback
  /// (_onDone/_onError) is generated by an attempt's epoch, so late callbacks
  /// from an orphaned channel and late continuations from a cancelled or
  /// superseded attempt are dead paths.
  int _generation = 0;
  GwConnectionState _state = GwConnectionState.idle;

  /// The most recent auth rejection, when [_state] is authRequired. Carries
  /// what the gateway said (session expired vs. unaccepted credential) so the
  /// UI can explain the situation instead of showing a generic offline state.
  GatewayAuthError? _authFailure;

  GwConnectionState get state => _state;
  GatewayAuthError? get authFailure => _authFailure;

  /// True when the socket is parked because the gateway rejected the
  /// credential, not because the network is down.
  bool get needsReauth => _state == GwConnectionState.authRequired;
  Stream<GwConnectionState> get stateChanges => _stateController.stream;

  /// How many reconnect attempts have been made in the current outage episode
  /// (0 = healthy or never disconnected). Reset on a successful open.
  int get reconnectAttempt => _reconnectAttempt;

  /// All gateway events (every type). Subscribe and filter, or use
  /// [eventStreamFor].
  Stream<GatewayEvent> get events => _eventController.stream;

  /// Requests from the gateway that need an ANSWER: approvals, sudo passwords
  /// and secrets. The agent is blocked until each one is answered (see
  /// [respondToServerRequest]).
  Stream<ServerRequest> get serverRequests => _requestController.stream;

  /// Answer a [ServerRequest]. Every request must be answered: one that is
  /// ignored leaves the agent waiting for the gateway's own timeout, which
  /// looks to the user like a hung turn.
  void respondToServerRequest(Object id, Map<String, dynamic> result) {
    final ch = _channel;
    if (ch == null) return;
    try {
      ch.sink.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
    } catch (_) {
      // The socket is gone; the gateway's own timeout resolves it.
    }
  }

  /// `tui_gateway/server_requests.py::NOT_SHOWN_CODE`: the answer a client gives
  /// when no surface of THIS client can serve the request. A decline is not a
  /// failure — the gateway keeps waiting for the window that does show the chat,
  /// and when every attached answering client has declined it resolves at once
  /// with its own honest refusal instead of making the agent wait out the
  /// deadline (#119333).
  static const notShownCode = 4404;

  /// Refuse a [ServerRequest] with an error frame. Used for the desktop-only
  /// verbs this app has no renderer for; answering one with an empty value
  /// would be a fabricated success the agent then acts on.
  void respondErrorToServerRequest(Object id, int code, String message) {
    final ch = _channel;
    if (ch == null) return;
    try {
      ch.sink.add(jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      }));
    } catch (_) {
      // The socket is gone; the gateway's own timeout resolves it.
    }
  }

  /// Subscribe to one event type, e.g. 'message.delta'.
  Stream<GatewayEvent> eventStreamFor(String type) =>
      _eventController.stream.where((e) => e.type == type);

  /// Subscribe to session-scoped events.
  Stream<GatewayEvent> eventsForSession(String sid) =>
      _eventController.stream.where((e) => e.sessionId == sid);

  void _setState(GwConnectionState s) {
    if (s == _state) return;
    _state = s;
    if (!_stateController.isClosed) _stateController.add(s);
  }

  /// Open the socket. If [isReconnect] is true the state shows `reconnecting`
  /// first (so the UI can distinguish a fresh connect from a recovery dial).
  /// Every dial-path failure is surfaced as a [GatewayError] and schedules a
  /// backoff reconnect (unless manually closed / disposed / autoReconnect off).
  Future<void> connect({bool isReconnect = false}) async {
    if (_connectInFlight) {
      // Join the in-flight attempt: same future, same success or failure.
      _joinerCount++;
      return _connectCompleter!.future;
    }
    if (_state == GwConnectionState.open) return;
    if (_disposed) {
      throw GatewayError('gateway not connected');
    }
    // Refuse a cleartext destination that is not local BEFORE opening a
    // socket: pointing the app at a public host over plain http would put the
    // session token and every prompt on the wire in the clear. This is a
    // configuration problem, so it is reported rather than retried.
    final refusal = config.cleartextRefusal;
    if (refusal != null) {
      throw GatewayError(refusal);
    }
    _manualClose = false;
    _setState(isReconnect ? GwConnectionState.reconnecting : GwConnectionState.connecting);
    _connectInFlight = true;
    _connectCompleter = Completer<void>();
    // A fresh dial starts with no recorded rejection. Without this, a stale
    // authFailure from an earlier episode would be handed to joiners of an
    // unrelated failure (a plain network error mislabeled "sign in
    // required"), and reauthExplanation would quote a dead episode's words.
    _authFailure = null;
    final gen = ++_generation;
    try {
      try {
        if (beforeConnect != null) {
          await beforeConnect!();
        }
        // close()/dispose() during auth cancels the whole attempt: no socket,
        // no open state, no reconnect, and callers see an error — a cancelled
        // attempt must not report a successful open.
        if (_disposed || _manualClose || gen != _generation) {
          throw GatewayError('connection cancelled during auth');
        }
        final http = GatewayHttp(config);
        String? ticket;
        try {
          ticket = await http.mintWsTicket();
        } finally {
          http.close();
        }
        if (_disposed || _manualClose || gen != _generation) {
          throw GatewayError('connection cancelled during auth');
        }
        // A reconnect replaces the channel + subscription: cancel the old
        // one first so a late done/error from a replaced channel cannot
        // reach its handler as a stale callback (generation guards cover
        // await continuations; this kills the event source itself).
        _sub?.cancel();
        _sub = null;
        _channel = IOWebSocketChannel.connect(
          Uri.parse(config.wsUrl(ticket: ticket)),
          headers: {
            for (final e in config.authHeaders.entries) e.key: e.value,
          },
        );
        // Subscribe before awaiting ready so a fast `gateway.ready` is not lost.
        _sub = _channel!.stream.listen(_onMessage,
            onDone: _onDone, onError: _onError);
        await _channel!.ready.timeout(const Duration(seconds: 15));
      } on TimeoutException {
        _cleanupChannel();
        final wrapped = GatewayError('WebSocket connection timed out');
        _failReconnect(wrapped, gen);
        throw wrapped;
      } catch (e) {
        final cancellation = e is GatewayError &&
            e.message == 'connection cancelled during auth';
        _cleanupChannel();
        if (cancellation) rethrow; // already torn down; do not schedule
        // Round 73: the auth gate closes 4401 BEFORE the WS accept, and uvicorn
        // turns that pre-accept close into an HTTP 403 handshake denial. Dart
        // surfaces it as a WebSocketChannelException wrapping a
        // WebSocketException carrying the HTTP status (403/401), never a close
        // code, so the accept-then-close 4401 branch in _onDone cannot see it.
        // Map it to the same typed auth rejection so the dial PARKS with
        // sign-in guidance instead of endless generic backoff.
        final GatewayAuthError? authError =
            e is GatewayAuthError ? e : _handshakeAuthError(e);
        if (authError != null) {
          // A credential the GATEWAY itself rejected. Re-dialing it is not a
          // transient network problem: every attempt presents a dead
          // credential to the auth gate (refresh tokens burn when they are
          // replayed), and the old backoff loop made a gateway restart look
          // like an outage forever. Park in authRequired instead: the owner
          // sees "sign in required" and the only way forward is a fresh
          // sign-in. No reconnect is scheduled.
          if (gen == _generation) {
            _authFailure = authError;
            _setState(GwConnectionState.authRequired);
          }
          throw authError;
        }
        final wrapped =
            e is GatewayError ? e : GatewayError('WebSocket connection failed: $e');
        _failReconnect(wrapped, gen);
        throw wrapped;
      }
      // Continuation of the ready-await: close()/dispose() can land between
      // the socket accepting and ready completing. Without this check the
      // state would advance to open unguarded.
      if (_disposed || _manualClose || gen != _generation) {
        _cleanupChannel();
        throw GatewayError('connection cancelled during handshake');
      }
      _setState(GwConnectionState.open);
      // Advertise HERE as well as on gateway.ready: a fast ready frame can be
      // processed before this state flips, in which case the request throws
      // 'gateway not connected' and the only trigger had already fired, leaving
      // the connection permanently unable to answer approvals. Idempotent.
      unawaited(_advertiseCapabilities());
      _lastInbound = DateTime.now();
      _reconnectAttempt = 0;
      unawaited(_fetchReplay(gen));
    } finally {
      _connectInFlight = false;
      final c = _connectCompleter;
      _connectCompleter = null;
      final hadJoiners = _joinerCount > 0;
      _joinerCount = 0;
      if (c != null && !c.isCompleted) {
        if (hadJoiners && _state != GwConnectionState.open) {
          // Joiners observe the shared future's error; the primary
          // already got the rethrown exception directly. The typed kind
          // must survive the handoff: joiners of an auth-rejected dial
          // need GatewayAuthError, not the generic placeholder — the UI
          // branches on the type, and a joiner (Home sheet Reconnect while
          // a background dial is in flight) that only saw the generic error
          // would show "network failure" for a rejected credential.
          c.completeError(_authFailure ??
              GatewayError('gateway connect failed'));
        } else {
          c.complete();
        }
      }
    }
  }

  /// Round 73: classify a WebSocket handshake HTTP 403/401 as an auth gate
  /// rejection. The gate closes 4401 before accept; uvicorn renders that as an
  /// HTTP 403 handshake denial, which Dart surfaces as a
  /// WebSocketChannelException wrapping a WebSocketException carrying the HTTP
  /// status (never a close code). Returns null for anything else so genuine
  /// transport failures keep their backoff path. The accept-then-close 4401
  /// branch in _onDone still covers stacks that close AFTER accepting.
  GatewayAuthError? _handshakeAuthError(Object e) {
    Object? inner = e;
    if (e is WebSocketChannelException) inner = e.inner;
    if (inner is WebSocketException) {
      final status = inner.httpStatusCode;
      if (status == 403 || status == 401) {
        return GatewayAuthError(
          'The gateway rejected the stored sign-in '
          '(HTTP $status at the WebSocket gate)',
          sessionExpired: true,
          reason: 'auth rejected at the WebSocket gate',
        );
      }
    }
    return null;
  }

  void _failReconnect(GatewayError e, int gen) {
    // Superseded generation (a newer attempt started) or a closed/disposed
    // client: this failure — whether a live one or a stale callback from an
    // orphaned channel — must not touch state or schedule a reconnect on a
    // closed stream. In-flight pending requests are deliberately NOT
    // rejected here: a normal reconnect must not wipe them; they are
    // rejected only by close()/dispose().
    if (gen != _generation || _manualClose || _disposed) {
      if (gen == _generation) _setState(GwConnectionState.closed);
      return;
    }
    _setState(GwConnectionState.error);
    _scheduleReconnect();
  }

  /// Full-jitter exponential backoff delay for reconnect [attempt] (0-indexed),
  /// in the range `[0, min(cap, base * 2^attempt))`. Matches the desktop.
  Duration reconnectDelay(int attempt) {
    final safe = attempt < 0 ? 0 : attempt;
    // 2**safe cannot overflow in practice (would need ~30 attempts to exceed
    // the cap), and the min against cap keeps the ceiling bounded.
    var ceiling = baseBackoffMs;
    for (var i = 0; i < safe && ceiling < capBackoffMs; i++) {
      ceiling = (ceiling * 2) > capBackoffMs ? capBackoffMs : (ceiling * 2);
    }
    if (ceiling > capBackoffMs) ceiling = capBackoffMs;
    final ms = ceiling == 0 ? 0 : _rng.nextInt(ceiling);
    return Duration(milliseconds: ms);
  }

  /// Schedule a backoff reconnect. No-op on manual close, disposed clients, or
  /// when auto-reconnect is disabled. Bumping [_generation] orphans the failed
  /// channel's pending onDone/onError callbacks so a late stream event can
  /// never re-trigger teardown on a closed client.
  void _scheduleReconnect() {
    if (_manualClose || _disposed || !autoReconnect) {
      _setState(GwConnectionState.closed);
      return;
    }
    ++_generation;
    _reconnectTimer?.cancel();
    final attempt = _reconnectAttempt++;
    _setState(GwConnectionState.reconnecting);
    final delay = reconnectDelay(attempt);
    final gen = _generation;
    _reconnectTimer = Timer(delay, () {
      if (gen != _generation || _manualClose || _disposed) return;
      // A failed dial re-schedules itself via _failReconnect, so swallow the
      // rejection here — we must not double-schedule.
      unawaited(connect(isReconnect: true).catchError((Object _) {}));
    });
  }

  /// Teardown shared by close() and dispose(): cancels all timers, cancels the
  /// stream subscription, closes the socket, and bumps the generation so every
  /// in-flight connect() continuation and orphaned channel callback becomes a
  /// no-op.
  void _stopAndOrphan() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _stopHeartbeat();
    _sub?.cancel();
    _sub = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    ++_generation;
  }

  void close() {
    _manualClose = true;
    _stopAndOrphan();
    _setState(GwConnectionState.closed);
    _rejectAll(GatewayError('gateway closed'));
  }

  /// Detach an in-use channel (and its heartbeat/subscription) after the
  /// attempt that opened it has already failed or been cancelled. Does not
  /// bump the generation — the caller owns the failure path.
  void _cleanupChannel() {
    _stopHeartbeat();
    _sub?.cancel();
    _sub = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  void _onDone() {
    if (_manualClose || _disposed) return;
    _stopHeartbeat();
    // The gateway closes an auth-rejected socket with 4401 (verified against
    // the gateway source: hermes_cli/web_routers/chat_ws.py _ws_gate closes
    // code=4401 reason="auth: ..."). Loopback token-auth gateways reject at
    // the WS layer — they never mint a ticket — so without this the dead
    // token fell into the generic backoff loop and kept re-presenting itself.
    final code = _channel?.closeCode;
    if (code == 4401) {
      _authFailure = GatewayAuthError(
        'The gateway rejected the stored sign-in (WebSocket close 4401)',
        sessionExpired: true,
        reason: 'auth rejected at the WebSocket gate',
      );
      _cleanupChannel();
      _rejectAll(_authFailure!);
      _setState(GwConnectionState.authRequired);
      return; // no reconnect scheduled: a new credential is required
    }
    _rejectAll(GatewayError('WebSocket closed'));
    _scheduleReconnect();
  }

  void _onError(Object e) {
    if (_manualClose || _disposed) return;
    _stopHeartbeat();
    _rejectAll(GatewayError('WebSocket error: $e'));
    _scheduleReconnect();
  }

  void _onMessage(dynamic raw) {
    _lastInbound = DateTime.now();
    final text = raw is String ? raw : utf8.decode(raw as List<int>);
    dynamic frameRaw;
    try {
      frameRaw = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (frameRaw is! Map<String, dynamic>) return;

    // Request frame FROM the gateway. It carries an `id` exactly like a
    // response to one of our calls does, so this test has to come FIRST: the
    // old code treated every id-carrying frame as a response, found no matching
    // pending call, and returned — silently discarding approvals and sudo
    // prompts while the agent sat waiting for its timeout. A response never
    // carries `method`.
    final asRequest = serverRequestFromFrame(frameRaw);
    if (asRequest != null) {
      _requestController.add(asRequest);
      return;
    }

    // Request/response frame.
    final id = frameRaw['id'];
    if (id != null && (id is String || id is int)) {
      if (frameRaw.containsKey('error')) {
        final err = frameRaw['error'];
        final call = _pending.remove(id.toString());
        if (call != null && err is Map) {
          call.completeError(GatewayError(
            (err['message'] ?? 'Hermes RPC failed').toString(),
            code: err['code'] is int ? err['code'] as int : null,
            data: err['data'],
          ));
        }
        return;
      }
      final call = _pending.remove(id.toString());
      if (call != null) {
        call.complete(
            frameRaw['result'] is Map<String, dynamic>
                ? frameRaw['result'] as Map<String, dynamic>
                : <String, dynamic>{'result': frameRaw['result']});
      }
      return;
    }

    // Event frame.
    if (frameRaw['method'] == 'event' &&
        frameRaw['params'] is Map<String, dynamic>) {
      final ev = GatewayEvent.fromParams(frameRaw['params'] as Map<String, dynamic>);
      if (ev.type == 'gateway.ready') {
        final payload = ev.payload;
        // Tell the gateway this client ANSWERS server->client requests. Without
        // it the gateway fails every approval / sudo / secret request fast:
        // `client.capabilities` in tui_gateway/methods_voice.py states that "a
        // WebSocket client that never sends it gets every such request failed
        // fast instead of stalling the agent". That is why no approval prompt
        // ever appeared in the app while the desktop showed one. The
        // advertisement is per CONNECTION, so it is re-sent on every ready,
        // which covers reconnects.
        unawaited(_advertiseCapabilities());
        // Start the liveness ping UNCONDITIONALLY. The gateway implements
        // `gateway.ping` (tui_gateway/ws.py), but it does not advertise
        // `heartbeat: true`, so gating on that flag meant the timer never ran
        // and a silently dropped network left the app believing it was still
        // connected, with no teardown and therefore no reconnect.
        _startHeartbeat();
        if (payload['replay_epoch'] is String) {
          _adoptReplayEpoch(payload['replay_epoch'] as String);
        }
      }
      final sid = ev.sessionId;
      if (_replayHold != null &&
          sid != null &&
          ev.seq != null &&
          _replayHold!.containsKey(sid)) {
        _replayHold![sid]!.add(ev);
        return;
      }
      _recordSeq(ev);
      _dispatch(ev);
    }
  }

  void _recordSeq(GatewayEvent ev) {
    final sid = ev.sessionId;
    final seq = ev.seq;
    if (sid == null || seq == null) return;
    final prev = _lastSeenSeq[sid] ?? 0;
    if (seq > prev) _lastSeenSeq[sid] = seq;
  }

  Future<void> _fetchReplay(int gen) async {
    if (_replayInFlight || _lastSeenSeq.isEmpty) return;
    _replayInFlight = true;
    _replayHold = {
      for (final s in _lastSeenSeq.keys) s: <GatewayEvent>[],
    };
    try {
      for (final entry in Map<String, int>.from(_lastSeenSeq).entries) {
        // Generation guard on every replay step: a close/dispose (or a newer
        // attempt) mid-replay stops the fetch instead of issuing requests
        // against a dead channel.
        if (gen != _generation || _disposed || _manualClose) return;
        try {
          final res = await request(
            'session.events.since',
            {
              'session_id': entry.key,
              'last_seen': entry.value,
              // A replay cursor is (epoch, seq). Without the epoch the owner
              // treats the cursor as a different process's and answers
              // `snapshot_required` with NO events, so a reply's tail and its
              // completion were lost across a background/reconnect.
              if (_replayEpoch != null) 'replay_epoch': _replayEpoch,
            },
            10000,
          );
          // Re-deliver requests still open on the gateway (the ring cannot
          // carry "a question still waiting", so server.py answers this field
          // for reconnecting clients). Without this, a prompt that arrived
          // during the socket drop is invisible until its agent times out.
          final openReqs = res['open_requests'];
          if (openReqs is List && !_disposed) {
            for (final entry2 in openReqs) {
              if (entry2 is! Map) continue;
              final params = entry2['params'] is Map<String, dynamic>
                  ? Map<String, dynamic>.from(entry2['params'] as Map)
                  : const <String, dynamic>{};
              final req = ServerRequest(
                id: entry2['id'] ?? '',
                method: (entry2['method'] ?? '').toString(),
                params: params,
                sessionId: params['session_id'] is String
                    ? params['session_id'] as String
                    : entry.key,
              );
              if (req.method.isEmpty) continue;
              if (!_requestController.isClosed) _requestController.add(req);
            }
          }
          final events = res['events'];
          if (events is List) {
            for (final e in events) {
              if (e is Map && e['type'] != null) {
                _dispatchIfNewer(GatewayEvent(
                  type: e['type'] as String,
                  sessionId: e['session_id'] as String?,
                  seq: e['seq'] is int ? e['seq'] as int : null,
                  payload: e['payload'] is Map<String, dynamic>
                      ? e['payload'] as Map<String, dynamic>
                      : const {},
                ));
              }
            }
          }
        } catch (_) {
          // Replay is best-effort.
        }
      }
    } finally {
      _flushReplayHold();
      _replayInFlight = false;
    }
  }

  void _dispatchIfNewer(GatewayEvent ev) {
    final sid = ev.sessionId;
    final seq = ev.seq;
    if (sid != null && seq != null) {
      final prev = _lastSeenSeq[sid] ?? 0;
      if (seq <= prev) return;
      _lastSeenSeq[sid] = seq;
    }
    _dispatch(ev);
  }

  void _adoptReplayEpoch(String epoch) {
    if (_replayEpoch == epoch) return;
    if (_replayEpoch != null) _lastSeenSeq.clear();
    _replayEpoch = epoch;
  }

  /// Adopt the replay epoch a `session.resume` / `session.create` snapshot
  /// carries. A replay read is keyed by (epoch, seq); the owner answers a
  /// mismatched epoch with `snapshot_required` and no events at all.
  void noteReplayEpoch(String epoch) {
    if (epoch.isEmpty) return;
    _adoptReplayEpoch(epoch);
  }

  void _flushReplayHold() {
    final parked = _replayHold;
    _replayHold = null;
    if (parked == null) return;
    for (final list in parked.values) {
      for (final ev in list) {
        _dispatchIfNewer(ev);
      }
    }
  }

  void _dispatch(GatewayEvent ev) {
    if (!_eventController.isClosed) _eventController.add(ev);
  }

  /// JSON-RPC request. Resolves with the `result` object.
  Future<Map<String, dynamic>> request(
    String method, [
    Map<String, dynamic> params = const {},
    int timeoutMs = 120000,
  ]) async {
    final ch = _channel;
    if (ch == null || _state != GwConnectionState.open) {
      throw GatewayError('gateway not connected');
    }
    // A null param value is a refusal, never a default. The canonical gateway
    // validates every payload against a closed model and refuses any validation
    // error that is NOT "missing" with 4001 invalid_params
    // (`tui_gateway/contracts/registry.py::canonical_param_problems`), so
    // `{'session_id': null}` reaches the user as a bare "invalid params" with no
    // hint that a value simply was not there. Refuse it locally and name the
    // key. An optional that does not apply is OMITTED, never nulled.
    for (final entry in params.entries) {
      if (entry.value == null) {
        throw GatewayError('refusing to send "$method": parameter "${entry.key}" '
            'has no value',
            method: method);
      }
    }
    final id = 'r${++_idSeq}';
    // Serialize BEFORE registering the pending completer: a synchronous
    // jsonEncode failure (e.g. a non-JSON parameter) must propagate straight
    // to the caller without ever completing a completer that no await is
    // attached to — that is what would surface as an unhandled async error.
    final frame;
    try {
      frame = jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      });
    } catch (e) {
      throw GatewayError('request serialization failed: $e');
    }
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    var cancelled = false;
    final timer = Timer(Duration(milliseconds: timeoutMs), () {
      if (_pending.remove(id) != null) {
        cancelled = true;
        completer.completeError(
            GatewayError('request timed out after ${timeoutMs ~/ 1000}s: $method'));
      }
    });
    try {
      ch.sink.add(frame);
      final result = await completer.future;
      // The success path removes the pending entry, so this only reaps the
      // timer resource that would otherwise run until timeoutMs.
      timer.cancel();
      return result;
    } catch (e) {
      timer.cancel();
      if (!cancelled) {
        _pending.remove(id);
        if (!completer.isCompleted) {
          completer.completeError(e is GatewayError ? e : GatewayError('$e'));
        }
      }
      // Every failed call funnels through here, so this is the one place that
      // can say WHICH rpc was refused. Without it a refused best-effort
      // background read and a failed send produce the identical banner.
      // (An auth failure keeps its own type: the caller branches on
      // GatewayAuthError.sessionExpired to decide whether the stored credential
      // is dead, and rebuilding it as a plain GatewayError would lose that.)
      throw _blame(e, method);
    }
  }

  /// Re-raise [e] tagged with the rpc that produced it.
  static Object _blame(Object e, String method) {
    if (e is! GatewayError || e is GatewayAuthError || e.method != null) return e;
    return GatewayError(e.message, code: e.code, data: e.data, method: method);
  }

  /// Tell the gateway this client can answer server->client requests.
  ///
  /// Best-effort on purpose: a gateway older than this method answers an error,
  /// which is not worth surfacing, and the connection is unaffected either way.
  Future<void> _advertiseCapabilities() async {
    try {
      await request('client.capabilities', {'server_requests': true});
    } catch (_) {
      // Older gateway, or a transient failure: nothing to do.
    }
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    _lastInbound = DateTime.now();
    _hbTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_state != GwConnectionState.open || _channel == null) return;
      if (DateTime.now().difference(_lastInbound) >=
          const Duration(seconds: 45)) {
        // Liveness lost — tear down and let the reconnect loop recover.
        _channel?.sink.close();
        return;
      }
      try {
        _channel!.sink.add(jsonEncode({
          'jsonrpc': '2.0',
          'id': 'heartbeat-${++_hbSeq}',
          'method': 'gateway.ping',
          'params': <String, dynamic>{},
        }));
      } catch (_) {
        _channel?.sink.close();
      }
    });
  }

  void _stopHeartbeat() {
    _hbTimer?.cancel();
    _hbTimer = null;
  }

  void _rejectAll(GatewayError e) {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(e);
    }
    _pending.clear();
  }

  Future<void> dispose() async {
    _disposed = true;
    _manualClose = true;
    _stopAndOrphan();
    _setState(GwConnectionState.closed);
    _rejectAll(GatewayError('disposed'));
    await _eventController.close();
    await _stateController.close();
    await _requestController.close();
  }
}