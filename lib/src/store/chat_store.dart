import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../gateway/client.dart';
import '../gateway/config.dart';
import '../gateway/http_service.dart';
import '../gateway/native_oauth.dart';
import '../gateway/oauth_flow.dart';
import '../media/attachment_cache.dart';
import '../media/image_attachment.dart';
import '../models/context_breakdown.dart';
import '../models/session_source.dart';
import '../models/context_usage.dart';
import '../models/goal_status.dart';
import '../models/models.dart';
import '../notifications/notifier.dart';
import '../notifications/foreground.dart';

/// One segment of the conversations list: a label (empty for the pinned
/// group) and the rows in it, already in display order.
class RosterSegment {
  const RosterSegment(this.label, this.rows);

  final String label; // '' = pinned group, else 'Today'/'Yesterday'/…
  final List<SessionRow> rows;
}

/// The outcome of a client-side busy correction (`session.steer` /
/// `session.redirect`), round 73.
///
/// [accepted] the gateway took the text into the running turn.
/// [rejectedUndelivered] the safe receipt (`status:rejected, delivered:false`
/// at the same generation): nothing was followed, so the caller may re-admit
/// the SAME text via `prompt.submit`. [refused] the text may already have been
/// followed (no `delivered` receipt) or the generation could not be fenced.
/// [unsupported] this gateway serves no correction verb. [ambiguous] the reply
/// timed out or the connection failed: a control is NEVER replayed after an
/// ambiguous reply.
enum _BusyControlKind {
  accepted,
  rejectedUndelivered,
  refused,
  unsupported,
  ambiguous,
}

class _BusyControlResult {
  const _BusyControlResult(this.kind);
  final _BusyControlKind kind;
  bool get accepted => kind == _BusyControlKind.accepted;
}

/// Owns the live connection to the gateway plus all chat state.
///
/// One store per app; the app connects on launch and the store survives
/// screen switches. Streaming events from the gateway drive [messages]
/// and [notifications] (foreground + background).
class ChatStore extends ChangeNotifier {
  ChatStore(
      {required GatewayConfig config,
      GatewayClient? client,
      OAuthFlowRunner? oauthRunner,
      GatewayHttp? http})
      : config = config,
        _client = client ?? GatewayClient(config),
        // The [http] seam lets tests drive the REST roster path with a
        // MockClient while keeping the real WS client.
        _http = http ?? GatewayHttp(config),
        _oauth = oauthRunner {
    _wireEvents();
    _client.stateChanges.listen(_onState);
    _client.beforeConnect = _refreshOAuthIfStale;
  }

  final GatewayConfig config;
  final GatewayClient _client;
  final GatewayHttp _http;
  final OAuthFlowRunner? _oauth;
  final TalariaNotifier _notifier = TalariaNotifier();
  final ForegroundKeeper _fg = ForegroundKeeper();

  /// Called before every (re)dial. If the connection uses a stored OAuth
  /// bearer and it is at/near expiry, rotate it through the gateway refresh
  /// endpoint so the dial never presents a dead token. Non-OAuth configs and
  /// static (non-stored) bearers are a no-op. Failures are swallowed — the
  /// dial will surface them.
  Future<void> _refreshOAuthIfStale() async {
    final runner = _oauth;
    if (runner == null) return;
    // Dial-path vault consultation (round 73): a cold-start snapshot can lose
    // its bearer while the vault still holds a usable set. Adopt the vault
    // token so the dial is not bare. Dial path only: this never overwrites a
    // user-typed field (the connection screen hydrates that separately).
    if (config.oauthToken.isEmpty) {
      try {
        final vaultSet = await runner.store.load(config.baseUrl);
        if (vaultSet != null && vaultSet.accessToken.isNotEmpty) {
          config.oauthToken = vaultSet.accessToken;
        }
      } catch (_) {
        // Best-effort: a storage read failure leaves the dial as it was.
      }
    }
    if (!config.usesOAuth) return;
    NativeTokenSet? stored;
    try {
      stored = await runner.store.load(config.baseUrl);
      if (stored == null)
        return; // No stored set — bearer may be a static token.
      if (stored.accessToken == config.oauthToken &&
          !NativeOAuthService.tokenNeedsRefresh(stored,
              nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
        return; // Stored bearer still valid.
      }
      if (stored.refreshToken.isEmpty) return;
      // Refreshing: show a TRANSIENT status, and ALWAYS clear it when the
      // refresh finishes (success or failure). We manage the line ourselves
      // (no `onStatus` callback) so the clear is guaranteed to run. Relying on
      // the caller's later clear was the bug: that clear does not run on the
      // reconnect path, so "Refreshing session…" used to stick in the
      // transcript forever (the gray box that never went away).
      _statusLine = 'Refreshing session…';
      if (!_disposed) notifyListeners();
      try {
        final refreshed = await runner.refresh(config.baseUrl, stored,
            headers: config.headers);
        if (refreshed != null && refreshed.accessToken.isNotEmpty) {
          config.oauthToken = refreshed.accessToken;
          // A fresh token supersedes any earlier transport-dead one.
          _transportDeadToken = null;
        }
      } finally {
        _statusLine = '';
        if (!_disposed) notifyListeners();
      }
    } on OAuthTransportException {
      // The refresh failed at TRANSPORT (a network switch), not because the
      // credential is dead. If the stored access token is outright expired,
      // dialing it would present a known-dead token: the gateway bearer path
      // answers expired-but-refreshable tokens with the same 401
      // session_expired as a dead session, and the rejection cleanup would
      // burn the still-valid refresh token. Do NOT fall through to that dial.
      // Throw a plain (non-auth) error so the connect path backs off and
      // retries the whole cycle once the network settles.
      if (stored != null && stored.isExpired) {
        // Mark the exact token so any imminent session_expired rejection for
        // it is not treated as vault-fatal while a refresh token survives.
        _transportDeadToken = stored.accessToken;
        throw GatewayError(
            'Could not reach the gateway to refresh the session');
      }
      // Not expired outright (merely inside the refresh window): the token may
      // still work, so let the dial proceed with it.
    } catch (_) {
      // Best-effort: let the dial fail with the stale token rather than crash.
    }
  }

  GwConnectionState _conn = GwConnectionState.idle;
  GwConnectionState get connection => _conn;
  String? _connectError;
  String? get connectError => _connectError;

  /// True when the gateway REJECTED the credential (authRequired), as opposed
  /// to the network being down. The UI uses this to offer "Sign in again"
  /// instead of an infinite Reconnect loop.
  bool get needsReauth => _conn == GwConnectionState.authRequired;

  /// The auth rejection, from whichever side learned it first: this store's
  /// own connect failure, or the client's parked dial (e.g. a background
  /// reconnect that got rejected).
  GatewayAuthError? _authError;

  /// The exact access token a transport-failed refresh left known-expired
  /// (round 73). A session_expired rejection for THIS token must not burn a
  /// vault set that still holds a valid refresh token: the dial should never
  /// have presented it, and the credential is refreshable, not dead.
  String? _transportDeadToken;

  /// Plain-language explanation of the rejection, from the gateway's own
  /// words (session expired vs. credential not accepted).
  String get reauthExplanation {
    final f = _authError ?? _client.authFailure;
    if (f == null) return 'Your sign-in is no longer valid. Sign in again.';
    return f.sessionExpired
        ? 'The gateway ended your signed-in session (a gateway restart or '
            'revocation does this). Sign in again to reconnect.'
        : 'The gateway did not accept your stored credential. Sign in again '
            'to reconnect.';
  }

  // Sessions
  final List<SessionRow> _sessions = [];
  List<SessionRow> get sessions => List.unmodifiable(_sessions);
  final List<ActiveRow> _activeList = [];
  List<ActiveRow> get activeList => List.unmodifiable(_activeList);

  int _selection = 0;
  int _attachGen =
      0; // Bumped on every lifecycle transition to invalidate in-flight attach results.
  bool _loadingSession = false;
  bool get loadingSession => _loadingSession;

  /// The runtime id the gateway most recently HANDED US for the active
  /// conversation (from `session.create` or `session.resume`). Holding it is
  /// evidence the session is live without asking the gateway again, and it is
  /// dropped when the socket does, because a WS disconnect is what detaches and
  /// reaps runtime ids on the gateway side.
  String? _verifiedLiveSessionId;

  /// Test seam: the runtime id currently trusted as live, if any.
  String? get verifiedLiveSessionIdForTest => _verifiedLiveSessionId;

  /// The execution generation the gateway last reported for the live session.
  ///
  /// A canonical gateway fences every control verb against it:
  /// `session_authority.py::interrupt` raises `stale_generation` unless the
  /// generation in the params matches the live running handle exactly, so a
  /// bare `{session_id}` Stop is refused outright. Snapshots
  /// (`session.create` / `session.resume`) and published prompts both carry it;
  /// the app tracks it here and refreshes it from a snapshot when the gateway
  /// calls a value stale.
  int? _execGen;

  /// The active session's authority revision, from the last snapshot.
  ///
  /// Every canonical `session.mutate` is fenced on `expected_revision`, and a
  /// stale value is refused as `revision_conflict` with no hint of the current
  /// one. Snapshots (`session.create` / `session.resume`) and mutation receipts
  /// carry it, so it is recorded from both.
  int? _revision;

  /// Revision by runtime sid or stored key, for conversations this app has
  /// opened. A stored row never opened on this device reads 0, the value a
  /// never-live session row carries.
  final Map<String, int> _revisions = {};

  /// The subscription this socket holds on the active session
  /// (`session.resume` / `session.create`). `session.detach` requires it; the
  /// stored key and the runtime id are different id spaces and cannot substitute.
  String? _subscriptionId;

  /// The stored conversation this app last ATTACHED successfully.
  ///
  /// [_activeStoredSessionId] is named early, before a switch's network work,
  /// so the loading card can show its title; that makes it useless as evidence
  /// of which conversation the socket is actually attached to. This one only
  /// moves on a successful attach.
  String? _attachedStoredId;

  /// True once a canonical snapshot told us the authority serves this gateway.
  /// Older sidecar gateways keep the legacy verbs (`session.title`,
  /// `config.set key=model`, `image.detach`, `session.usage`), and the app
  /// speaks those when no authority snapshot has been seen.
  bool _canonical = false;

  /// Whether this connection has asked the gateway which protocol it serves.
  /// [connect] resets it, so a reconnect to a different gateway re-learns.
  bool _protocolProbed = false;

  int _mutateSeq = 0;
  int _submitSeq = 0;

  /// Test seam: the generation the next control verb would send.
  int? get executionGenerationForTest => _execGen;

  void _noteExecutionGeneration(Map<String, dynamic> res) {
    final raw = res['execution_generation'];
    if (raw is num) _execGen = raw.toInt();
  }

  /// Record the fencing state a canonical snapshot carries.
  ///
  /// Presence of `subscription_id`/`authority_epoch` is what makes a gateway
  /// canonical: a sidecar snapshot has neither, and those gateways still serve
  /// the legacy verbs this app falls back to.
  void _noteSnapshot(Map<String, dynamic> res) {
    final sub = res['subscription_id'];
    if (sub is String && sub.isNotEmpty) {
      _subscriptionId = sub;
      _canonical = true;
    }
    if (res['authority_epoch'] is num) _canonical = true;
    final epoch = res['replay_epoch'];
    if (epoch is String && epoch.isNotEmpty) _client.noteReplayEpoch(epoch);
    final raw = res['revision'];
    if (raw is num) {
      _revision = raw.toInt();
      if (_activeSessionId != null) _revisions[_activeSessionId!] = _revision!;
      if (_activeStoredSessionId != null) {
        _revisions[_activeStoredSessionId!] = _revision!;
      }
    }
  }

  // ── admissions the gateway has admitted but not finished ────────────
  //
  /// Null means this app has NO information about the conversation's admissions.
  /// The distinction matters as much as the rows: `pending` absent from a reply
  /// teaches nothing, while `pending: []` is positive evidence that nothing is
  /// blocking the conversation. Collapsing the two would hide the Discard
  /// control on every reply that happens not to carry the key.
  List<ServerPendingAdmission>? _serverPending;

  /// One retire request at a time, so a double tap cannot send two.
  bool _retiringAdmission = false;

  /// Admissions the gateway reported for the conversation on screen. Empty when
  /// nothing has been read yet; check [serverPendingKnown] for the difference.
  List<ServerPendingAdmission> get serverPending =>
      List.unmodifiable(_serverPending ?? const <ServerPendingAdmission>[]);

  /// Whether the last read actually said anything about admissions.
  bool get serverPendingKnown => _serverPending != null;

  /// The turn lost across an owner restart, if the host reported one.
  ServerPendingAdmission? get lostAdmission {
    for (final row in _serverPending ?? const <ServerPendingAdmission>[]) {
      if (row.lost) return row;
    }
    return null;
  }

  /// True when the gateway's drain is refusing this conversation's whole queue
  /// because of a lost turn at its head (`session_authority.py`).
  bool get pausedOnLostTurn => lostAdmission != null;

  /// The user's own messages waiting behind that lost turn.
  int get queuedBehindLostTurn =>
      (_serverPending ?? const <ServerPendingAdmission>[])
          .where((r) => r.queued)
          .length;

  bool get discardingLostAdmission => _retiringAdmission;

  /// Whether the host's own admission list shows a turn actually claimed and
  /// running (`started`). That outranks the pause for the working indicator: a
  /// lost row can still be on the list while a NEW turn runs behind it.
  bool get _pendingShowsLiveTurn =>
      (_serverPending ?? const <ServerPendingAdmission>[])
          .any((r) => r.started);

  /// The one condition under which this conversation may be called stalled.
  ///
  /// The admission list is the host's answer, and it can LAG a turn that has
  /// already started publishing on the relay. So a working flag backed by
  /// `active_list` saying `working` outranks it: hiding a live turn would trade
  /// one dishonesty for another. Note that `_streaming` can no longer be set
  /// from the `starting` projection while paused (see
  /// [reconcileActiveTurnStatus]), which is what makes this safe rather than
  /// circular.
  bool get _pausedWithNothingLive =>
      pausedOnLostTurn && !_pendingShowsLiveTurn && !_streaming;

  /// Record the admissions a snapshot or a `session.info` frame names.
  ///
  /// Three sources, one writer: the resume snapshot (`CanonicalSnapshot.pending`)
  /// and its twin on the create reply, plus every `session.info` frame the
  /// authority publishes when it admits, cancels or resolves a turn
  /// (`_publish_pending`). A frame that carries no `pending` key (a model pick,
  /// a policy refresh) must leave the answer from a real frame alone.
  void _notePending(Map<String, dynamic> res) {
    if (!res.containsKey('pending')) return;
    final raw = res['pending'];
    if (raw is! List) return;
    final rows = ServerPendingAdmission.parseList(raw);
    // A NON-EMPTY list this parser cannot read is a foreign or renamed row
    // shape, not an empty queue, and treating it as empty would hide the one
    // control the user needs. (Checked against this tree: the legacy
    // `tui_gateway` half does not publish a `pending` key at all — grep found
    // only `session_lifecycle.py`, which instead REFUSES a legacy turn when the
    // canonical ledger holds `unknown` work and names the way out in its
    // message. So the shape this guard protects against is hypothetical today;
    // it costs one line and the failure mode it prevents is the whole bug.)
    // An EMPTY list stays real evidence, because that is what a canonical
    // gateway answers for "nothing is blocked".
    if (rows.isEmpty && raw.isNotEmpty) return;
    final before = _serverPending;
    if (before != null &&
        before.length == rows.length &&
        _listEquals(before.map((r) => r.admissionId).toList(),
            rows.map((r) => r.admissionId).toList()) &&
        _listEquals(before.map((r) => r.status).toList(),
            rows.map((r) => r.status).toList())) {
      _serverPending = rows;
      return;
    }
    _serverPending = rows;
    _notify();
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _noteMutationRevision(String sid, Map<String, dynamic> res) {
    final raw = res['revision'];
    if (raw is! num) return;
    _revision = raw.toInt();
    _revisions[sid] = _revision!;
    if (_activeSessionId != null) _revisions[_activeSessionId!] = _revision!;
    if (_activeStoredSessionId != null) {
      _revisions[_activeStoredSessionId!] = _revision!;
    }
  }

  /// The gateway's domain reason for a refusal (`data.reason`), or a bare
  /// message match for a sidecar that answers without structured data.
  static String? _refusalReason(GatewayError e) {
    final data = e.data;
    if (data is Map && data['reason'] is String) {
      return (data['reason'] as String);
    }
    return null;
  }

  /// True when the backend does not serve the method at all (`-32601`).
  ///
  /// This is not a refusal of the payload: it means the verb was retired (a
  /// canonical gateway owns it) or never existed (a sidecar). Callers use it to
  /// switch protocol instead of showing "invalid params".
  static bool _isUnknownMethod(GatewayError e) =>
      e.code == -32601 ||
      _refusalReason(e) == 'unknown_method' ||
      e.message.startsWith('unknown method');

  /// Mirror the app's trace-visibility toggle onto the SESSION, and CONFIRM it.
  ///
  /// The gateway installs its reasoning sink, and therefore streams
  /// `reasoning.delta`, only for a session whose `show_reasoning` flag is on;
  /// with the flag unset it falls back to the launch source's default, which is
  /// ON for a TUI/Desktop launch and OFF for a session the app created itself.
  /// That is why a conversation started in the app streamed nothing live while
  /// its durable rows still carried reasoning, and why the old `config.get
  /// reasoning` read looked fine: `display` reports the profile's display
  /// config, not this session's turn flag.
  ///
  /// Writing it once at attach is NOT enough. The sink is installed PER TURN
  /// from the live session object (`gateway/local_viewer_events.wire` reads
  /// `show_reasoning(turn)` when the turn is wired), and the live object the
  /// flag was written to can stop being the one that runs the next turn: the
  /// gateway reaps a runtime after a WS detach or an idle TTL, and `send()`'s
  /// documented 4001 recovery resumes the STORED id and gets a DIFFERENT
  /// runtime sid. The flag is session-RUNTIME state, so the new runtime has
  /// none and the turn streams nothing — which is exactly "no reasoning while
  /// I watch, all of it appears when the reply lands".
  ///
  /// So: read the gateway's own answer (`show_reasoning_config` replies with
  /// the value it now holds for that session) and remember whether it stuck;
  /// [_ensureSessionReasoningFlagBeforeTurn] re-writes it before any turn that
  /// would otherwise run unconfirmed.
  Future<void> _applySessionReasoningFlag(String sid) async {
    if (!_canonical || sid.isEmpty) return;
    final value = _showReasoning ? '1' : '0';
    try {
      final res = await _client.request('config.set', {
        'session_id': sid,
        'key': 'show_reasoning',
        'value': value,
      });
      // `show_reasoning_config` (gateway/session_busy_controls.py) writes the
      // flag and answers `{key, value: '1'|'0', scope: 'session'}` with the
      // value the SESSION now holds. So a matching echo is the proof. A
      // mismatch is not evidence that the user wants traces hidden: it means
      // this runtime is not the one we wrote, so leave the toggle alone and
      // stay unconfirmed, which re-writes on the next send.
      final answered = (res['value'] ?? '').toString();
      // The echo belongs to the runtime we wrote. If the user switched
      // conversations while this was in flight, an in-flight echo must not
      // vouch for the newly active runtime, and it must not silently undo a
      // toggle the user made in the meantime.
      if (answered == value && sid == _activeSessionId) {
        _confirmReasoningFlag(sid, value);
      } else {
        _invalidateReasoningFlag();
      }
    } catch (_) {
      // A gateway that does not serve the session flag keeps its own default.
      // Leave the flag unconfirmed so the pre-turn check keeps trying.
      _invalidateReasoningFlag();
    }
  }

  /// Re-assert the live-reasoning flag when the last write is not confirmed
  /// against the runtime that is about to run the turn. Cheap (one RPC) and
  /// only ever fires when something went stale.
  Future<void> _ensureSessionReasoningFlagBeforeTurn() async {
    if (!_canonical) return;
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (reasoningFlagConfirmed) return;
    await _applySessionReasoningFlag(sid);
  }

  /// Read the session's reasoning-display flag (canonical gateways only).
  Future<void> _readSessionReasoningFlag() async {
    final sid = _activeSessionId;
    if (!_canonical || sid == null || sid.isEmpty) return;
    try {
      final res = await _client.request('config.get', {
        'session_id': sid,
        'key': 'show_reasoning',
      });
      final v = res['value']?.toString() ?? '';
      if (v == '1' || v == '0') {
        _setShowReasoning(v == '1');
        // A read is weaker evidence than a write: it says what the runtime
        // holds, and it is only usable while that runtime is still the active
        // one and the value still matches what the app asked for.
        if (sid == _activeSessionId && v == (_showReasoning ? '1' : '0')) {
          _confirmReasoningFlag(sid, v);
        } else {
          _invalidateReasoningFlag();
        }
      }
    } catch (_) {
      // Best-effort; the app's own toggle remains authoritative locally.
    }
  }

  /// Run one canonical `session.mutate`.
  ///
  /// The revision fence is what makes a committed write replay-safe, and the
  /// gateway answers a stale one with `revision_conflict` and NO current value.
  /// For the ACTIVE conversation the fresh snapshot is a silent resume, so the
  /// retry can proceed; a row this app has not opened carries its stored
  /// revision (0 when it never ran), and a conflict there is surfaced rather
  /// than papered over.
  Future<Map<String, dynamic>> _mutate(
    String operation,
    Map<String, dynamic> payload, {
    String? sessionId,
    bool generation = false,
    int? expectedGeneration,
    int? expectedRevision,
    bool retryStale = true,
  }) async {
    final sid = sessionId ?? _activeSessionId;
    if (sid == null || sid.isEmpty) {
      throw GatewayError('No conversation to change');
    }
    if (expectedGeneration == null &&
        generation &&
        sid == _activeSessionId &&
        _execGen == null) {
      final stored = _activeStoredSessionId;
      if (stored != null && stored.isNotEmpty) {
        await resumeSession(stored, silent: true);
      }
    }
    // One identity per logical write: an exact retry replays the committed
    // receipt instead of applying the operation twice.
    final requestId =
        'm${DateTime.now().microsecondsSinceEpoch}-${++_mutateSeq}';
    // Read the generation INSIDE the builder: the stale-fence retry resumes
    // first, and a captured value would resend the fence that just failed.
    Map<String, dynamic> params() {
      final g = expectedGeneration ??
          (generation && sid == _activeSessionId ? _execGen : null);
      return {
        'session_id': sid,
        'request_id': requestId,
        'expected_revision': expectedRevision ?? _revisions[sid] ?? 0,
        'operation': operation,
        'payload': payload,
        if (g != null) 'expected_generation': g,
      };
    }

    if (operation == 'sidebar') {
      final write = params();
      try {
        return await _client.request('session.mutate', write, 8000);
      } on GatewayError catch (e) {
        // The client uses a code-less GatewayError for a local RPC timeout.
        // Only an ambiguous timeout may replay the same request and fence.
        if (e.code != null || !e.message.startsWith('request timed out ')) {
          rethrow;
        }
        return _client.request('session.mutate', write, 8000);
      } on TimeoutException {
        return _client.request('session.mutate', write, 8000);
      }
    }

    try {
      final res = await _client.request('session.mutate', params());
      _noteMutationRevision(sid, res);
      return res;
    } on GatewayError catch (e) {
      final reason = _refusalReason(e);
      final stale =
          reason == 'revision_conflict' || reason == 'stale_generation';
      final stored = _activeStoredSessionId;
      if (retryStale &&
          stale &&
          sid == _activeSessionId &&
          stored != null &&
          stored.isNotEmpty) {
        await resumeSession(stored, silent: true);
        final res = await _client.request('session.mutate', params());
        _noteMutationRevision(sid, res);
        return res;
      }
      rethrow;
    }
  }

  /// True while the transcript of the active conversation is genuinely in
  /// flight and nothing is on screen yet: a resume is running, or a
  /// `session.history` read is.
  ///
  /// The transcript view uses this to show a loading state instead of the
  /// "new conversation" empty state, because a long conversation can take a
  /// moment to load and "Ask Hermes anything" reads as though the conversation,
  /// and possibly the whole roster, had been lost.
  ///
  /// It deliberately does NOT consult [_sessRefreshPending]. That flag is a
  /// sticky INTENT ("a read is due"), armed by every `sessions.changed`
  /// broadcast, including ones that arrive with no conversation open — where
  /// [_scheduleSessionRefresh] correctly refuses to act on it. Treating intent
  /// as activity left the app spinning on "Loading conversation…" forever after
  /// a cold start (reported: force-close and reopen). Only in-flight work
  /// counts, and both flags below are cleared in a `finally`, so the state
  /// cannot outlive the request that produced it.
  bool get awaitingTranscript =>
      _messages.isEmpty && (_loadingSession || _sessRefreshInFlight);
  String? _activeStoredSessionId;
  String? get activeStoredSessionId => _activeStoredSessionId;
  String? _activeSessionId;
  String? get activeSessionId => _activeSessionId;

  // Transcript of the active session.
  final List<ChatMessage> _messages = [];

  /// Bumped whenever the TRANSCRIPT ITSELF is replaced or reordered rather than
  /// appended to: a rehydrate, a resume, a session switch, a delete.
  ///
  /// The view needs to tell "the newest end grew", which the read-hold
  /// compensates for by moving the reader's offset, from "the list under the
  /// reader was replaced", where moving them is a jump to somewhere else in the
  /// conversation. Measured: a parked reader at offset 2500 was thrown to 9978
  /// (of 12851) by a silent rehydrate, exactly twice the extent change because
  /// the compensation applied once per layout pass.
  int _transcriptEpoch = 0;

  /// See [_transcriptEpoch].
  int get transcriptEpoch => _transcriptEpoch;
  List<ChatMessage> get messages => List.unmodifiable(_messages);

  bool _streaming = false;
  bool get streaming => _streaming;

  /// Test seam: drive the optimistic streaming flag directly. Production code
  /// only ever sets [streaming] through send/interrupt/event paths.
  @visibleForTesting
  set streamingForTest(bool v) {
    if (_streaming != v) {
      _streaming = v;
      _notify();
    }
  }

  bool _creatingSession = false;
  bool get creatingSession => _creatingSession;

  // ── Authoritative turn state (stuck-working fix) ───────────────────
  // The local [streaming] flag is optimistic — it goes true on send and
  // clears on message.complete. If a terminal event is lost (socket blip,
  // gateway restart, another client's /interrupt), it stays true forever:
  // the UI then shows "working" with a dead Stop button. So the store
  // reconciles against the gateway's session.active_list `status` field
  // (idle/working/waiting/starting) — the same authoritative source the
  // desktop's sidebar dots use — and drops the local flag when the gateway
  // says the turn is not running.
  //
  // Reconciliation is EVENT-DRIVEN, not a poll: a finished turn always
  // writes the session DB (final message persistence), and the gateway's
  // change watcher broadcasts `sessions.changed` within ~500ms of any such
  // write. That broadcast — plus reconnects and interrupts — is the
  // heartbeat that re-checks the authoritative status. A turn that is
  // genuinely still running never needs checking (the local flag is
  // already correct), and a lost terminal event is repaired by the next
  // `sessions.changed` for the session that just ended. No timers, no
  // steady-state polling cost.
  bool _interrupting = false;
  bool get interrupting => _interrupting;
  int _lastStatusPollAt = 0;
  String _lastGatewayStatus = '';

  // The two app-wide feeds are independent: an unsupported or malformed
  // response is not an authoritative empty snapshot of either kind of work.
  int _turnRosterSeq = 0;
  int _backgroundRosterSeq = 0;
  final Map<String, String> _sessionDotStates = {};
  Map<String, String> _rosterRuntimeByStored = {};
  Set<String> _rosterBackground = {};

  Map<String, String> get sessionDotStates => Map.unmodifiable({
        ..._sessionDotStates,
        for (final row in _sessions)
          if (rosterDotState(row) case final dot?) row.id: dot,
      });

  /// Legacy callers get idle for a missing dot. The picker reserves the slot
  /// but draws nothing unless it has evidence for one of the states.
  String sessionDotState(String? storedId) {
    if (storedId == null || storedId.isEmpty) return 'idle';
    final index = _sessions.indexWhere((row) => row.id == storedId);
    final row = index < 0 ? SessionRow(id: storedId) : _sessions[index];
    return rosterDotState(row) ?? 'idle';
  }

  String? rosterDotState(SessionRow row) {
    final id = row.id;
    final open = id == _activeStoredSessionId || id == _activeSessionId;
    final keys = {
      id,
      if (row.resolvedId case final alias?) alias,
      if (_rosterRuntimeByStored[id] case final runtime?) runtime,
      if (open && _activeSessionId != null) _activeSessionId!,
    };
    final live = keys.map((key) => _sessionDotStates[key]).toSet();
    if (live.contains('needs-input') ||
        (open &&
            (_pendingRequest != null || _pendingValueRequests.isNotEmpty))) {
      return 'needs-input';
    }
    final streamingHint = _streaming && _lastGatewayStatus != 'starting';
    if (live.contains('working') ||
        (open && (_pendingShowsLiveTurn || streamingHint))) {
      return 'working';
    }
    if (open && _pausedWithNothingLive) return 'stalled';
    if (keys.any(_rosterBackground.contains)) return 'background';
    if (row.unread == true) return 'unread';
    if (live.contains('idle') || row.unread == false) return 'idle';
    return null;
  }

  /// Dot state of the ACTIVE conversation, resolving live streaming and
  /// pending-attention state on top of the last gateway-reported status.
  String get activeSessionState {
    if (_pendingRequest != null) return 'needs-input';
    // The host's admission list outranks every projection: a conversation whose
    // queue is blocked by a turn the gateway lost across a restart is neither
    // working nor idle, and a spinner over it is the exact state that made this
    // bug unreadable on the phone.
    if (_pausedWithNothingLive) return 'stalled';
    if (_streaming) return 'working';
    if (_activeSessionId != null && _activeStoredSessionId == null) {
      return 'draft';
    }
    switch (_lastGatewayStatus) {
      case 'waiting':
        return 'needs-input';
      case 'working':
        return 'working';
      case 'starting':
        return 'working';
      case 'stalled':
        return 'stalled';
      default:
        return _activeStoredSessionId != null ? 'idle' : 'draft';
    }
  }

  /// Gateway-reported status of the active live session (idle/working/
  /// waiting/starting), empty when unknown or the session is not live in
  /// the gateway process (e.g. a fresh draft).
  String get lastGatewayStatus => _lastGatewayStatus;

  String _statusLine = '';
  String get statusLine => _statusLine;

  // Keyed out-of-band notices from the gateway (`notification.show` /
  // `notification.clear`). The status line is this app's surface for them:
  // there is no desktop toast/pane, and a fact like "disk almost full" or "the
  // model build is slow" is otherwise completely invisible on a phone.
  final Map<String, GatewayNotice> _gatewayNotices = {};
  final Map<String, Timer> _noticeTimers = {};

  /// Notice text already surfaced as a SnackBar, by key: the gateway re-sends
  /// the same key as an edit, and every re-send must not produce another toast.
  final Map<String, String> _snackedText = {};

  /// Which notice, if any, currently owns [_statusLine]. Needed so a clear
  /// removes the right line and never erases something else that is live.
  String? _noticeOnScreenKey;
  List<GatewayNotice> get notifications =>
      List.unmodifiable(_gatewayNotices.values);

  /// A billing scope step-up parked on a human action. The device-flow URL and
  /// code arrive ONLY as an event, so a client that ignores them leaves the
  /// flow hanging with no explanation.
  BillingStepUp? _billingStepUp;
  BillingStepUp? get billingStepUp => _billingStepUp;

  /// Show — or REPLACE, same key — a gateway notice.
  void _showNotice(GatewayNotice notice) {
    final seen = _snackedText[notice.key];
    _gatewayNotices[notice.key] = notice;
    _noticeTimers.remove(notice.key)?.cancel();
    final ttl = notice.ttlMs;
    if (ttl != null && ttl > 0) {
      _noticeTimers[notice.key] = Timer(Duration(milliseconds: ttl), () {
        if (_disposed || !_gatewayNotices.containsKey(notice.key)) return;
        _gatewayNotices.remove(notice.key);
        if (_noticeOnScreenKey == notice.key) _retireNoticeFromLine();
        notifyListeners();
      });
    }
    // The visible surface on a phone is the store's notices stream (a SnackBar;
    // the transcript's gray status pill was removed precisely because it hoarded
    // agent chatter, so writing `_statusLine` alone would be invisible here).
    // One snack per distinct fact: the gateway re-publishes the SAME key as an
    // edit, and snacking every re-publish would fire on every progress tick.
    if (seen != notice.text && !_notices.isClosed) _notices.add(notice.text);
    _snackedText[notice.key] = notice.text;
    // Internal state only (the roster delete path reads it). A prompt the user
    // still owes an answer outranks an informational line.
    final parked =
        _pendingRequest != null && _statusLine == 'Waiting for your input…';
    if (!parked) {
      _statusLine = notice.text;
      _noticeOnScreenKey = notice.key;
    }
    if (notice.level == 'warn' || notice.level == 'error') {
      _pushNotification(
        title: notice.level == 'error' ? 'Gateway problem' : 'Gateway notice',
        body: notice.detail.trim().isEmpty ? notice.text : notice.detail.trim(),
        tag: 'notice-${notice.key}',
      );
    }
  }

  void _clearNotice(String key) {
    if (key.isEmpty) return;
    _gatewayNotices.remove(key);
    _noticeTimers.remove(key)?.cancel();
    _snackedText.remove(key);
    if (_noticeOnScreenKey == key) _retireNoticeFromLine();
  }

  /// Drop the notice line and fall back to whatever else is genuinely live.
  void _retireNoticeFromLine() {
    _noticeOnScreenKey = null;
    if (_pendingRequest != null) {
      _statusLine = 'Waiting for your input…';
      return;
    }
    GatewayNotice? next;
    for (final n in _gatewayNotices.values) {
      next = n;
    }
    _statusLine = next?.text ?? '';
    _noticeOnScreenKey = next?.key;
  }

  /// True while the gateway is rewriting this session's history for a
  /// compression request. Armed when a request is accepted (or when the
  /// gateway's own `compressing` status arrives) and disarmed on
  /// `compressed`/`compacted`/`ready`. Guards the start acknowledgement so it
  /// can fire at most once per compression.
  bool _compressing = false;
  bool get compressing => _compressing;

  /// Tell the user a compression has STARTED. The finish toast already exists
  /// (the `compressSession` result SnackBar), but the in-flight window was
  /// silent: `session.compress` blocks until the rewrite completes, and the
  /// gateway only streams a `compressing` status line when there are 4 or
  /// more messages (which then appears only in the status pill, easy to miss).
  /// [detail] is the gateway's own status text when we already have it.
  void _announceCompressionStart({String? detail}) {
    if (_compressing) return;
    _compressing = true;
    if (!_notices.isClosed) {
      _notices.add(detail != null && detail.trim().isNotEmpty
          ? detail.trim()
          : 'Compressing conversation…');
    }
  }

  /// `status.update` kinds worth showing in the transcript's status pill.
  /// The gateway also relays the agent's internal narration as kind
  /// `lifecycle` ("Session is free; loading the latest transcript…",
  /// recall/compaction bookkeeping) — desktop parity keeps that out of the
  /// transcript, and during a thinking turn it otherwise scrolled irrelevant
  /// text in the bottom pill for the entire turn. Compaction / background
  /// process / goal / loop notices DO matter, so those stay.
  static const Set<String> _meaningfulStatusKinds = {
    'compacting',
    'compressed',
    'compacted',
    'compressing',
    'process',
    'goal',
    'loop',
    'warn',
    'error',
  };

  /// True while the gateway is rewriting this session's history (context
  /// compaction). A `session.history` read taken mid-rewrite can come back
  /// short or empty, so transcript pulls are DEFERRED until the compaction
  /// reports done. A read taken during that window used to blank the
  /// transcript on screen for the rest of the turn.
  bool _compacting = false;

  final StreamController<String> _notices =
      StreamController<String>.broadcast(sync: true);

  /// Current context-window occupancy for the active session, as reported by
  /// the gateway's usage payload. Stays [ContextUsage.unknown] until the
  /// gateway reports a real reading, so the app bar shows nothing rather than
  /// a fabricated 0%.
  ContextUsage _context = ContextUsage.unknown;
  ContextUsage get contextUsage => _context;

  /// Full breakdown (category slices plus the model window) behind the
  /// context meter. Null until a reading arrives, so the meter renders
  /// nothing rather than inventing a bar.
  ContextBreakdown? _breakdown;

  /// Compact app-bar label (`24.5k/128k`), or null when unknown.
  String? get contextLabel => _context.label;

  /// The breakdown behind the meter, or null when the gateway has not
  /// reported one.
  ContextBreakdown? get contextBreakdown => _breakdown;

  /// The live gateway client. A screen that needs a one-off config call
  /// reuses this socket instead of opening a second connection to the
  /// same gateway.
  GatewayClient get client => _client;

  /// The gateway reports usage in two shapes: nested under `usage` on
  /// `session.info` and `message.complete`, and flat on a `session.usage`
  /// reply or event. Accept either.
  static ContextUsage _usageFrom(Map<String, dynamic> payload) {
    final nested = payload['usage'];
    if (nested is Map) return ContextUsage.fromUsage(nested);
    return ContextUsage.fromUsage(payload);
  }

  /// Pull the authoritative usage once per (re)attach, so the readout is live
  /// before the first turn of a reopened conversation ends. Best-effort: the
  /// push sources (session.info, message.complete) cover a gateway that does
  /// not expose the request.
  Future<void> _refreshContextUsage() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (_client.state != GwConnectionState.open) return;
    // `session.usage` is the sidecar verb; the canonical owner serves the same
    // dict as `session.stats` (`gateway/session_usage.py::stats`). Try the one
    // this gateway actually has, then the other once.
    final methods = _canonical
        ? const ['session.stats', 'session.usage']
        : const ['session.usage', 'session.stats'];
    for (final method in methods) {
      try {
        final res = await _client.request(method, {'session_id': sid});
        if (_disposed || _activeSessionId != sid) return;
        final next = ContextUsage.fromUsage(res);
        if (next != _context) {
          _context = next;
          _notify();
        }
        return;
      } catch (_) {
        // Try the next spelling; the push sources fill this in on the next turn.
      }
    }
  }

  /// Reads the category breakdown on demand. The sheet that shows it is the
  /// only consumer, so the ordinary turn path makes no extra round trip and a
  /// gateway that does not expose the method simply yields an empty meter.
  Future<ContextBreakdown> loadContextBreakdown() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty || _client.state != GwConnectionState.open) {
      return _breakdown ?? ContextBreakdown.empty;
    }
    try {
      final raw = await _client
          .request('session.context_breakdown', {'session_id': sid});
      if (_disposed || _activeSessionId != sid) {
        return _breakdown ?? ContextBreakdown.empty;
      }
      final next = ContextBreakdown.fromPayload(raw);
      if (next.hasData || _breakdown != null) {
        _breakdown = next;
        _notify();
      }
      return next;
    } catch (_) {
      // An empty meter beats a guessed one.
      return _breakdown ?? ContextBreakdown.empty;
    }
  }

  /// Transient, user-facing FAILURE notices.
  ///
  /// The transcript's trailing gray pill carried these, and it is gone: it
  /// mostly showed the agent's internal chatter and got stuck on "Using
  /// terminal…" for a whole turn (reported 2026-09-16). Failures must not
  /// become silent with it, so they ride a SnackBar instead.
  Stream<String> get notices => _notices.stream;

  /// Notification body for a pending request: an approval shows its command, a
  /// batch clarify shows its first question plus a count (the card below the
  /// transcript carries the full form).
  static String _requestSummary(GatewayEvent ev) {
    final p = ev.payload;
    if (ev.type == 'approval.request') {
      return p['command']?.toString() ?? 'Approve this action';
    }
    final batch = p['questions'];
    if (batch is List && batch.isNotEmpty) {
      final first = batch.first;
      final text = first is Map
          ? (first['question'] ?? 'Answer the questions').toString()
          : 'Answer the questions';
      return batch.length > 1 ? '$text (+${batch.length - 1} more)' : text;
    }
    return p['question']?.toString() ?? 'Answer the question';
  }

  /// Record a user-facing failure: keep it in [statusLine] (widely read) and
  /// raise it on [notices] so the UI can show it.
  void _fail(String message) {
    _statusLine = message;
    if (!_notices.isClosed) _notices.add(message);
    _notify();
  }

  // ── What this conversation is working on ─────────────────────────────
  //
  // None of this work reaches the durable transcript, so a mobile viewer that
  // only paints transcript rows shows a conversation that appears to be doing
  // nothing:
  //   * the task list exists only as `todo.updated` full snapshots
  //     (`tool_progress._normalize_todo_state`);
  //   * a delegated subagent is relayed onto the PARENT session's sid as
  //     `subagent.start` / `subagent.tool` / `subagent.thinking` /
  //     `subagent.complete` (`_subagent_payload`);
  //   * a /background or /btw side agent's answer arrives ONLY as its
  //     `*.complete` event (`gateway/session_tui_side.py`), and an agent-owned
  //     process reports through `agent.terminal.output` / `terminal.close`.
  // The store keeps that state for the active conversation so the conversation
  // window can show it. All of it is cleared on a session switch.
  List<TodoItem> _todos = const [];
  int _todoRevision = 0;
  final Map<String, SubagentActivity> _subagents = {};
  final Map<String, BackgroundActivity> _background = {};

  List<TodoItem> get todos => _todos;
  int get todoRevision => _todoRevision;
  int get todosSettled => _todos.where((t) => t.isSettled).length;
  bool get hasTodos => _todos.isNotEmpty;

  /// Delegated children for this conversation: running ones first, then by
  /// the order the gateway started relaying them.
  List<SubagentActivity> get subagents {
    final all = _subagents.values.toList()
      ..sort((a, b) {
        if (a.running != b.running) return a.running ? -1 : 1;
        return a.startedAt.compareTo(b.startedAt);
      });
    return all;
  }

  /// Side agents and agent-owned processes: running first, then oldest first.
  List<BackgroundActivity> get backgroundTasks {
    final all = _background.values.toList()
      ..sort((a, b) {
        if (a.running != b.running) return a.running ? -1 : 1;
        return a.startedAt.compareTo(b.startedAt);
      });
    return all;
  }

  /// Anything to show in the activity panel?
  bool get hasActivity =>
      _todos.isNotEmpty || _subagents.isNotEmpty || _background.isNotEmpty;

  /// Replace the task list with a `todo.updated` snapshot (the gateway sends
  /// the whole list every time; merging deltas would invent order it never
  /// published). A snapshot at revision 0 with no entries is the gateway's
  /// "nothing here" marker, not a real clear.
  void _applyTodoSnapshot(Map payload, {bool force = false}) {
    final rev = payload['revision'];
    final revision = rev is num ? rev.toInt() : 0;
    final parsed = TodoItem.fromSnapshot(payload['todos']);
    if (parsed.isEmpty && revision == 0 && !force) return;
    if (parsed.isEmpty && _todos.isEmpty) return;
    // Monotonicity applies to a NON-EMPTY snapshot too, including one stamped
    // revision 0: the gateway's own cache keeps a snapshot only when
    // `state["revision"] >= cached["revision"]`
    // (`tui_gateway/tool_progress.py::_cache_todo_state`), so accepting a
    // revision-0 plan over a newer one would roll the list backwards on a
    // reconnect replay.
    if (parsed.isNotEmpty && revision < _todoRevision) return;
    _todos = parsed;
    if (revision != 0) _todoRevision = revision;
    _notify();
  }

  /// Fold one `subagent.*` relay into the branch table, keyed by the gateway's
  /// `subagent_id` (identity fields are optional on the wire, so a positional
  /// key keeps a batch of children distinguishable when they are absent).
  void _applySubagentEvent(GatewayEvent ev) {
    final p = ev.payload;
    final id = (p['subagent_id'] ?? '').toString();
    final childSid = (p['child_session_id'] ?? '').toString();
    // Prefer the gateway's own identity: the live relay always carries
    // `subagent_id` (its own suite asserts it —
    // `tests/gateway/test_session_subagent_live.py`). `task_index` is ALWAYS
    // present and defaults to 0 (`tool_progress.py:477`), so it separates
    // children only WITHIN one batch and must never be the primary key.
    final key = id.isNotEmpty
        ? id
        : childSid.isNotEmpty
            ? childSid
            : 'task-${p['task_index'] ?? 0}';
    final entry = _subagents.putIfAbsent(
        key, () => SubagentActivity(id: key, startedAt: DateTime.now()));
    final goal = (p['goal'] ?? ev.text ?? '').toString().trim();
    if (goal.isNotEmpty) entry.goal = goal;
    final model = (p['model'] ?? '').toString();
    if (model.isNotEmpty) entry.model = model;
    final tool = (p['tool_name'] ?? '').toString();
    if (tool.isNotEmpty) {
      entry.toolName = tool;
      entry.toolPreview = (p['tool_preview'] ?? ev.text ?? '').toString();
    }
    for (final pair in const [
      ['tool_count', 1],
      ['api_calls', 2],
      ['depth', 3],
      ['task_count', 4],
      ['task_index', 5],
    ]) {
      final v = p[pair[0]];
      if (v is num) {
        switch (pair[1]) {
          case 1:
            entry.toolCount = v.toInt();
            break;
          case 2:
            entry.apiCalls = v.toInt();
            break;
          case 3:
            entry.depth = v.toInt();
            break;
          case 4:
            entry.taskCount = v.toInt();
            break;
          case 5:
            entry.taskIndex = v.toInt();
            break;
        }
      }
    }
    final status = (p['status'] ?? '').toString();
    if (status.isNotEmpty) {
      entry.status = status;
    } else if (ev.type == 'subagent.spawn_requested') {
      // `tui_gateway/contracts/events.py`: spawn_requested means
      // "delegate_task accepted a child goal (before the child starts)". It is
      // an intent marker, not evidence of work running, so it must not drive
      // the panel's motion.
      entry.status = 'pending';
    } else if (ev.type == 'subagent.complete') {
      entry.status = 'completed';
    } else if (entry.pending) {
      // Any other lifecycle event (`start`, `tool`, `thinking`) is evidence the
      // child is actually running. A child accepted at `spawn_requested` must
      // not sit at "accepted" once the relay moved past it.
      entry.status = 'running';
    }
    if (entry.settled) {
      // A terminal status from the relay IS a report of how the child ended.
      // That includes a `subagent.complete` arriving AFTER a roster read had
      // already settled the row on absence: keeping the "nobody said how it
      // ended" note under a row whose outcome has just been published
      // contradicts the frame that carried the outcome.
      entry.outcomeKnown = true;
      entry.endedWithoutVerdict = false;
      entry.note = '';
    } else if (ev.type != 'subagent.complete') {
      // A live frame outranks the roster answer that stopped listing this child:
      // the frame arrived after that read, so the child is in flight again.
      entry.endedWithoutVerdict = false;
      entry.note = '';
    }
    final summary = (p['summary'] ?? '').toString().trim();
    if (summary.isNotEmpty) entry.summary = summary;
    entry.updatedAt = DateTime.now();
    _pruneActivity();
    _notify();
    // A live frame is evidence in the same sense a roster row is. A child this
    // app knows only from the relay still has to be reconciled against the
    // host's roster, because its terminal frame is exactly the frame that can
    // go to whichever transport was attached at that moment and never here.
    _syncSubagentPolling();
  }

  /// A side agent finished, or an agent-owned process spoke / closed.
  void _applyBackgroundEvent(GatewayEvent ev) {
    final p = ev.payload;
    switch (ev.type) {
      case 'background.complete':
      case 'btw.complete':
        {
          final task = (p['task_id'] ?? '').toString();
          if (task.isEmpty) return;
          final entry = _background.putIfAbsent(
              'side-$task',
              () => BackgroundActivity(
                  id: 'side-$task',
                  kind: ev.type == 'btw.complete' ? 'btw' : 'background'));
          final text = (p['text'] ?? ev.text).toString().trim();
          final question = (p['question'] ?? '').toString().trim();
          if (question.isNotEmpty) entry.label = question;
          if (text.isNotEmpty) entry.detail = text;
          entry.running = false;
          // The gateway published this job's answer, which is a statement about
          // how it ended (`gateway/session_tui_side.py`: a side agent's result
          // reaches clients only as this event). It is also how a FAILED one
          // arrives: the handler catches the exception and publishes the same
          // event with `text: 'error: <reason>'` (session_tui_side.py, the
          // `except Exception as exc` arm). There is no status field in the
          // payload (`tui_gateway/contracts/events.py`, SideAgentCompletePayload
          // = task_id/text/question), so the wording is the only evidence, and a
          // row that reads 'error: ...' cannot wear a completion check.
          entry.outcomeKnown = true;
          entry.failed = text.toLowerCase().startsWith('error:');
          entry.updatedAt = DateTime.now();
          _notify();
        }
        break;
      case 'agent.terminal.output':
        {
          final pid = (p['process_id'] ?? '').toString();
          if (pid.isEmpty) return;
          final entry = _background.putIfAbsent(
              'proc-$pid',
              () => BackgroundActivity(
                  id: 'proc-$pid',
                  kind: 'process',
                  label: 'Background process'));
          final chunk = (p['chunk'] ?? '').toString();
          if (chunk.trim().isNotEmpty) {
            // Keep the tail: this is a liveness line, not a log viewer.
            final merged = '${entry.detail}$chunk'.trim();
            entry.detail = merged.length <= 240
                ? merged
                : merged.substring(merged.length - 240);
          }
          if (!_processHostGone.contains('proc-$pid')) {
            entry.running = true;
          }
          entry.updatedAt = DateTime.now();
          _pruneActivity();
          _notify();
        }
        break;
      case 'terminal.close':
        {
          final pid = (p['process_id'] ?? '').toString();
          if (pid.isEmpty) return;
          final entry = _background['proc-$pid'];
          if (entry == null) return;
          // NOT process death. The executable meaning is "drop the read-only
          // tab; the process keeps running and its output keeps buffering"
          // (`tui_gateway/session_notifications.py:910-927`,
          // `tools/close_terminal_tool.py` schema text), even though the
          // contract model says "closed". The row stops claiming liveness —
          // this app has no further source for it — and says what happened.
          entry.running = false;
          // If the host already reported how this job ended, that answer
          // outranks this one: `terminal.close` says the tab went away, not that
          // the process is still there, and overwriting `exit 0` with a claim of
          // current ownership would contradict the registry.
          if (!entry.outcomeKnown) {
            entry.note = 'tab closed; process still owned by the host';
          }
          entry.updatedAt = DateTime.now();
          _notify();
        }
        break;
    }
    // A live frame is evidence too: a row this app knows only from output still
    // claims to be running, and something has to be scheduled to learn how it
    // ended. Without this the spinner sits until the next turn end or resume.
    _syncProcessPolling();
    _syncSubagentPolling();
  }

  void _clearActivityState() {
    // Unconditional on purpose. The watermark must go with the list: the
    // gateway's real clear is `{todos: [], revision: N>=1}`
    // (`tool_progress.py::_normalize_todo_state`), so `_todos` can be empty
    // while `_todoRevision` still sits at N. Leaving it there rejects every
    // snapshot of the NEXT conversation until its revision climbs past N, and
    // the panel shows no plan at all.
    _todos = const [];
    _todoRevision = 0;
    _subagents.clear();
    _background.clear();
    // Nothing to poll for once the rows are gone; a conversation switch must
    // not leave a timer asking about the previous conversation's processes or
    // children.
    _processPollTimer?.cancel();
    _processPollTimer = null;
    _processPollArmed = null;
    _cancelProcessReconcile();
    _processHostGone.clear();
    _subagentPollTimer?.cancel();
    _subagentPollTimer = null;
    _subagentPollArmed = null;
    // A read in flight for the outgoing conversation must not paint the incoming
    // one. The scope guard rejects the answer; clearing the slot here also lets
    // the new conversation ask immediately instead of waiting out the old read.
    _subagentRefreshInFlight = null;
    _subagentRefreshSid = null;
    _subagentTrailingRead = false;
    _subagentConfirmReads = 0;
    _subagentHostTotal = null;
    _subagentHostRunning = null;
    _subagentOverflow = 0;
    _subagentReadCount = 0;
  }

  /// Bound the branch tables. A long delegation batch or a busy background
  /// process would otherwise grow the maps (and the panel) without limit for
  /// the life of the connection. Settled rows go oldest-first; live rows are
  /// never dropped, so a running child cannot be evicted by its own noise.
  static const int _maxTrackedActivity = 24;

  void _pruneActivity() {
    if (_subagents.length > _maxTrackedActivity) {
      // Anything that is not live work is prunable — not only a row carrying a
      // terminal word. A child the roster stopped listing without ever saying
      // how it ended is over: it is neither running, settled nor pending
      // (`models.dart`), so under the old rule it could never be removed while
      // the genuinely finished rows were the only ones ever dropped, and the
      // map grew per switch in exactly the scenario the roster read exists for.
      final done = _subagents.values
          .where((s) => !s.running && !s.pending)
          .toList()
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      for (final s in done) {
        if (_subagents.length <= _maxTrackedActivity) break;
        _subagents.remove(s.id);
      }
    }
    if (_background.length > _maxTrackedActivity) {
      final done = _background.values.where((b) => !b.running).toList()
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      for (final b in done) {
        if (_background.length <= _maxTrackedActivity) break;
        _background.remove(b.id);
      }
    }
  }

  // ── Agent-owned background processes (panel hydration) ──────────────
  //
  // The live pair `agent.terminal.output` / `terminal.close` is not enough on
  // its own. `write_json` (`tui_gateway/server.py`) routes a session-scoped
  // event frame to the ONE transport attached to that session at that moment,
  // and this app attaches through the resume snapshot (message rows plus
  // `todo_state`) rather than the `session.events.since` ring those frames land
  // in. So a desktop viewer, a second client, or a phone whose OS reaped the app
  // during the night has no way to see a watcher that started while it was gone.
  // The Hermes desktop status stack does not depend on those frames either: it
  // asks the host (`tui_gateway/methods_tools.py` -> `_session_processes`,
  // scoped to the caller's session; declared result
  // `ProcessListResult.processes`). This store asks the same verb.
  String? _processRefreshSid;
  Future<void>? _processRefreshInFlight;

  // A read was asked for while another one was already running. An answer that
  // began before that request cannot describe what it asked about, so the newer
  // request is owed a read of its own instead of being folded into the old one.
  bool _processTrailingRead = false;

  // Reads are sequenced: an answer for a conversation the user left, and one
  // that arrives after a newer answer, change nothing. A→B→A reattaches the
  // original sid, so matching the sid alone is not enough.
  int _processReadSeq = 0;
  int _processAppliedSeq = 0;

  // The host has no such verb (`-32601`, `tui_gateway/rpc_dispatch.py`). That
  // is definitive: stop asking and keep what the live events gave.
  bool _processListUnsupported = false;

  // Consecutive reads that failed for a transient reason (a timeout, a socket
  // blip, an authority change). NOT a refusal: the poll backs off rather than
  // stopping, so one bad read does not silently abandon a quiet watcher.
  int _processListFailures = 0;

  // The last VALID host answer — a reply carrying the declared `processes` key.
  // Kept apart from the rows the live events produced, so the polling cadence
  // and the Settings line speak for the host and not for the merge.
  int? _processHostTotal;
  int? _processHostRunning;
  int _processOverflow = 0;

  // Ids the host's own answer reported as no longer running. A frame that
  // arrives after that verdict (out of order, or replayed on a reattach) must
  // not turn a recorded exit back into a spinner: the registry gives a restarted
  // process a NEW id, so a downed id never legitimately comes back.
  final Set<String> _processHostGone = <String>{};
  int _processPollCount = 0;
  Timer? _processPollTimer;
  Duration? _processPollArmed;

  // A bounded, low-frequency reconcile for SETTLED process rows. The registry
  // prunes a finished row silently after FINISHED_TTL_SECONDS (30 min) with no
  // event, and the fast poll stops once nothing is running, so without this a
  // settled row would stand forever after the host forgot it. One timer, only
  // while settled rows exist and the socket is open; it stops when the panel
  // empties and is cancelled on session clearing and disposal. Removal still
  // follows the host's omit (removal-on-omit), never a client-side TTL expiry.
  Timer? _processReconcileTimer;
  Duration? _processReconcileArmed;

  /// How often to re-ask while the host itself says something is running.
  /// Overridable so a test can watch the cadence without waiting five seconds.
  @visibleForTesting
  Duration processPollInterval = const Duration(seconds: 5);

  /// How often to ask while a turn is live and nothing has been seen yet. A
  /// background process announces nothing when it begins (`tools/
  /// process_registry.py` publishes on output and on close only), so a watcher
  /// started mid-turn needs discovery — at a cadence slow enough to be cheap
  /// next to the events already arriving.
  @visibleForTesting
  Duration processDiscoveryInterval = const Duration(seconds: 15);

  /// How often to reconcile settled process rows against the host so a silent
  /// registry prune is eventually observed. Deliberately slow: this is not a
  /// fast idle poll, only a bounded backstop for rows the host may forget.
  @visibleForTesting
  Duration processReconcileInterval = const Duration(seconds: 60);

  /// Test seam: whether the bounded settled-row reconcile timer is armed.
  @visibleForTesting
  bool get processReconcileArmedForTest => _processReconcileTimer != null;

  /// Diagnostics: what the host's own answer last said, in the host's terms.
  String get processesDiagnostics {
    if (_processListUnsupported) return 'process.list unsupported by the host';
    if (_processHostTotal == null) {
      if (_processListFailures > 0) {
        return 'process.list unanswered ($_processListFailures read failure(s))';
      }
      return 'process.list not answered yet';
    }
    final more = _processOverflow > 0 ? ' (+$_processOverflow not shown)' : '';
    final failed = _processListFailures > 0
        ? ' $_processListFailures earlier failure(s)'
        : '';
    // The read count is the part that says this app asked. A line that only
    // counts rows could be produced by an event alone, which is exactly the
    // 1.5.8 state that looked healthy while the host was never consulted.
    final reads =
        _processPollCount == 1 ? '1 read' : '$_processPollCount reads';
    return '${_processHostRunning ?? 0} running of $_processHostTotal '
        'listed after $reads$more$failed';
  }

  /// Ask the host which background processes this conversation owns.
  ///
  /// Best-effort and coalesced, but scoped to the conversation that asked: a
  /// read in flight for a DIFFERENT conversation is not an answer for this one,
  /// so it is not joined, and an answer for a conversation that is no longer on
  /// screen changes nothing.
  Future<void> refreshSessionProcesses() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (_client.state != GwConnectionState.open) return;
    // A host that has no such verb gets no further automatic asks; opening a
    // conversation re-probes it (see the reset in [_resetTrackedStatus]).
    if (_processListUnsupported) return;
    final inFlight = _processRefreshInFlight;
    if (inFlight != null && _processRefreshSid == sid) {
      _processTrailingRead = true;
      return inFlight;
    }
    final fut = _doRefreshSessionProcesses(sid);
    _processRefreshSid = sid;
    _processRefreshInFlight = fut;
    try {
      await fut;
    } finally {
      // Only the read that still owns the slot may clear it: a newer
      // conversation's read must not be unblocked by an old one finishing.
      if (identical(_processRefreshInFlight, fut)) {
        _processRefreshInFlight = null;
        _processRefreshSid = null;
        if (_processTrailingRead) {
          // Something asked while this read was running (an event, a turn
          // boundary), so that answer cannot describe what was asked. One
          // trailing read settles it - and only after the slot is free, or it
          // would join the very read that owed it.
          _processTrailingRead = false;
          unawaited(refreshSessionProcesses());
        }
      }
    }
  }

  Future<void> _doRefreshSessionProcesses(String sid) async {
    final seq = ++_processReadSeq;
    final readBegan = DateTime.now();
    Map<String, dynamic> res;
    try {
      // Same short timeout the host's own CLI tooling uses for this verb
      // (`hermes_cli/gateway_tools.py`): a panel refresh must not sit on a
      // hung request, because the in-flight guard would freeze the poll.
      res = await _client.request('process.list', {'session_id': sid}, 5000);
    } catch (error) {
      if (_disposed || sid != _activeSessionId || seq < _processAppliedSeq) {
        return; // stale: this read gets to report no verdict at all
      }
      _processAppliedSeq = seq;
      if (error is GatewayError && _isUnknownMethod(error)) {
        // Unknown method: definitive. A gateway without the verb gets no
        // further requests, and the rows stay as the live events left them.
        _processListUnsupported = true;
      } else {
        // A blip is not evidence about the process, and not a reason to stop
        // watching it.
        _processListFailures++;
      }
      _syncProcessPolling();
      return;
    }
    if (_disposed || sid != _activeSessionId || seq < _processAppliedSeq) {
      return; // stale after a switch, or an answer older than the last applied
    }
    _processAppliedSeq = seq;
    _processListFailures = 0;
    _processPollCount++;
    _applyProcessRows(res['processes'], readBegan: readBegan);
  }

  /// Fold the host's answer into the panel.
  ///
  /// An answer that carries the declared `processes` key is authoritative for
  /// this conversation, so a process the host no longer reports is dropped: the
  /// registry keeps finished processes only briefly, and a row kept after the
  /// host stopped listing it would be a phantom. An answer without the key (a
  /// sparse or older reply) is treated as "no information": the rows are left to
  /// the live events and the host report is forgotten, so a sparse reply cannot
  /// keep a poll alive on its own.
  /// [readBegan] is when this answer's read started. A row that reported itself
  /// by live event AFTER that moment is newer than the answer: the answer cannot
  /// describe it, so it is not treated as unlisted. Without that, a process that
  /// spoke during the read window would be erased by the reply that began
  /// before it spoke.
  void _applyProcessRows(Object? value, {DateTime? readBegan}) {
    if (value is! List) {
      _processHostTotal = null;
      _processHostRunning = null;
      _processOverflow = 0;
      _syncProcessPolling();
      return;
    }
    final listed = value.whereType<Map>().toList();
    final seen = <String>{};
    var kept = 0;
    var hostRunning = 0;
    _processOverflow = 0;
    for (final row in listed) {
      final pid = (row['session_id'] ?? '').toString();
      if (pid.isEmpty) continue;
      final id = 'proc-$pid';
      final status = (row['status'] ?? '').toString();
      if (status == 'running') hostRunning++;
      if (!_background.containsKey(id) && kept >= _maxTrackedActivity) {
        // A bound on what this phone renders, regardless of what the host
        // returns. The count survives; the detail does not.
        _processOverflow++;
        continue;
      }
      seen.add(id);
      kept++;
      final entry = _background.putIfAbsent(
          id, () => BackgroundActivity(id: id, kind: 'process'));
      final command = (row['command'] ?? '').toString().trim();
      if (command.isNotEmpty) {
        entry.label =
            command.length <= 120 ? command : '${command.substring(0, 120)}…';
      }
      final tail =
          (row['output_tail'] ?? row['output_preview'] ?? '').toString();
      for (final line in tail.split('\n').reversed) {
        final t = line.trim();
        if (t.isNotEmpty) {
          // A liveness line, not a log viewer: the panel shows the last word.
          entry.detail = t.length <= 240 ? t : t.substring(t.length - 240);
          break;
        }
      }
      final running = status == 'running';
      entry.running = running;
      if (running) {
        // The host reporting it alive supersedes an older note about this app
        // losing its liveness source.
        if (entry.note == 'idle since the last turn' ||
            entry.note == 'tab closed; process still owned by the host') {
          entry.note = '';
        }
        entry.failed = false;
        entry.outcomeKnown = false;
      } else {
        // `exit_code` / `completion_reason` appear once the registry has
        // observed the exit (`tools/process_registry.py`; a kill is recorded as
        // `exit_code: -15` / `completion_reason: "killed"`). This is the honest
        // completion wording the live pair can never give: a genuinely exiting
        // process publishes no event at all.
        final code = row['exit_code'];
        final reason = (row['completion_reason'] ?? '').toString();
        entry.note = code == null
            ? (reason.isEmpty ? 'ended' : reason)
            : 'exit $code${reason.isNotEmpty && reason != 'exited' ? ' ($reason)' : ''}';
        // A non-zero exit is a failed job, and the row's glyph has to say so
        // rather than showing a completion check next to "exit -15 (killed)".
        entry.failed = code is int && code != 0;
        entry.outcomeKnown = code is int;
      }
      entry.updatedAt = DateTime.now();
    }
    _background.removeWhere((id, e) =>
        e.kind == 'process' &&
        !seen.contains(id) &&
        !(readBegan != null && e.updatedAt.isAfter(readBegan)));
    _processHostGone
      ..clear()
      ..addAll(seen.where((id) => !(_background[id]?.running ?? false)));
    _processHostTotal = listed.length;
    _processHostRunning = hostRunning;
    _pruneActivity();
    _notify();
    _syncProcessPolling();
  }

  /// The poll follows evidence, never intent. It runs while the host's own last
  /// answer says a process is running, or while a turn is live AND that answer
  /// proved the host tracks processes for this conversation; it stops when the
  /// conversation has settled, when the host has no such verb, and when the
  /// socket is not open. Transient read failures back off instead of either
  /// stopping or hammering.
  void _syncProcessPolling() {
    final settled = _disposed ||
        _processListUnsupported ||
        _client.state != GwConnectionState.open;
    final hostRunning = (_processHostRunning ?? 0) > 0;
    // A row that claims to be running is evidence of a running process even when
    // the host's last answer did not list it (this app learned about it from a
    // live frame instead). Leaving the poll off would spin it forever.
    final localRunning =
        _background.values.any((e) => e.kind == 'process' && e.running);
    // Discovery is a question to a host that has answered this verb at least
    // once. A host that has never answered it has nothing to discover, and
    // asking every 15s through every turn would be a poll on faith: it would
    // hold a timer open in every conversation, on a phone, for a reply that
    // cannot arrive. Turn end and re-attach still ask.
    final discovering = !settled && _streaming && _processHostTotal != null;
    final hasProcessRows = _background.values.any((e) => e.kind == 'process');
    if (settled || (!hostRunning && !localRunning && !discovering)) {
      _processPollTimer?.cancel();
      _processPollTimer = null;
      _processPollArmed = null;
      // The fast poll is off. If settled rows still stand, keep ONE bounded
      // reconcile so the host's silent prune is eventually observed.
      _syncProcessReconcile(settled: settled, hasRows: hasProcessRows);
      return;
    }
    // A fast poll (running or discovery) already covers re-reading; no separate
    // reconcile is needed while it is armed.
    _cancelProcessReconcile();
    final base = (hostRunning || localRunning)
        ? processPollInterval
        : processDiscoveryInterval;
    final interval = _processListFailures == 0
        ? base
        : base * (1 << _processListFailures.clamp(0, 4));
    if (_processPollTimer != null && _processPollArmed == interval) return;
    _processPollTimer?.cancel();
    _processPollArmed = interval;
    _processPollTimer = Timer.periodic(interval, (_) {
      unawaited(refreshSessionProcesses());
    });
  }

  /// Arm or stop the bounded settled-row reconcile. It runs only while the
  /// connection can answer and at least one process row stands; it stops the
  /// moment the panel empties so an idle conversation holds no timer.
  void _syncProcessReconcile({required bool settled, required bool hasRows}) {
    if (settled || !hasRows) {
      _cancelProcessReconcile();
      return;
    }
    final interval = processReconcileInterval;
    if (_processReconcileTimer != null && _processReconcileArmed == interval) {
      return;
    }
    _processReconcileTimer?.cancel();
    _processReconcileArmed = interval;
    _processReconcileTimer = Timer.periodic(interval, (_) {
      unawaited(refreshSessionProcesses());
    });
  }

  void _cancelProcessReconcile() {
    _processReconcileTimer?.cancel();
    _processReconcileTimer = null;
    _processReconcileArmed = null;
  }

  // ── Delegated children (panel hydration) ─────────────────────────────
  //
  // A child's lifecycle is relayed onto the PARENT session's sid, and
  // `write_json` (`tui_gateway/server.py`) sends a session-scoped frame to the
  // one transport attached at that moment. A viewer that switched to another
  // conversation, or a phone the OS reaped overnight, never gets those frames
  // back, and the resume snapshot carries only the task list
  // (`_attach_todo_state`) — no child roster. So the panel lost its Delegated
  // section on a switch and never got it back.
  //
  // The host's own roster is the read that fixes it, and the desktop uses it
  // rather than the relay: `ui-tui/src/app/useMainApp.ts` polls `subagent.list`
  // next to `process.list` and drops an answer whose sid it no longer shows
  // (`agentRoster.ts::applyAgentSnapshot`). Same handler:
  // `tui_gateway/methods_subagents.py` -> `_visible_subagent_records`, declared
  // `SessionParams` -> `SubagentListResult {subagents, delegations}`.
  String? _subagentRefreshSid;
  Future<void>? _subagentRefreshInFlight;

  /// A read was asked for while another was running, so the running one cannot
  /// answer for it and the newer request is owed a read of its own.
  bool _subagentTrailingRead = false;

  /// Reads are sequenced: an answer for a conversation the user left, and one
  /// that arrives after a newer answer, change nothing.
  int _subagentReadSeq = 0;
  int _subagentAppliedSeq = 0;

  /// The host has no such verb (`-32601`). Definitive: stop asking, keep what
  /// the live relay gave.
  bool _subagentListUnsupported = false;

  /// Consecutive transient read failures (a timeout, a socket blip). NOT a
  /// refusal: the poll backs off rather than abandoning a running child.
  int _subagentListFailures = 0;

  /// The last VALID host answer, kept apart from the merged rows so Settings
  /// speaks for the host and not for the app's own guess.
  int? _subagentHostTotal;
  int? _subagentHostRunning;
  int _subagentOverflow = 0;

  /// Reads still owed to confirm rows this app settled on absence alone. The
  /// roster can miss a live child for one read (its lineage lookup reads the
  /// session DB), so a settle is never final on a single answer.
  int _subagentConfirmReads = 0;
  int _subagentReadCount = 0;
  Timer? _subagentPollTimer;
  Duration? _subagentPollArmed;

  /// How often to re-ask while the host itself says a child is running.
  @visibleForTesting
  Duration subagentPollInterval = const Duration(seconds: 5);

  /// Test seam: is a roster re-read currently scheduled? The absence of RPCs
  /// during an outage proves nothing on its own (the read early-returns on
  /// connection state), so the timer itself has to be observable.
  @visibleForTesting
  bool get subagentPollArmedForTest => _subagentPollTimer != null;

  /// Diagnostics: what the host's own roster last said, in the host's terms.
  /// Reports the READ count, not only the row count: a panel with rows cannot
  /// distinguish "the host has none" from "this app never asked".
  String get subagentsDiagnostics {
    if (_subagentListUnsupported) {
      return 'subagent.list unsupported by the host';
    }
    if (_subagentHostTotal == null) {
      if (_subagentListFailures > 0) {
        return 'subagent.list unanswered ($_subagentListFailures read failure(s))';
      }
      return 'subagent.list not answered yet';
    }
    final more =
        _subagentOverflow > 0 ? ' (+$_subagentOverflow not shown)' : '';
    final failed = _subagentListFailures > 0
        ? ' $_subagentListFailures earlier failure(s)'
        : '';
    final reads =
        _subagentReadCount == 1 ? '1 read' : '$_subagentReadCount reads';
    return '${_subagentHostRunning ?? 0} running of $_subagentHostTotal '
        'listed after $reads$more$failed';
  }

  /// Rows that are actual live work: in flight, or accepted and not started.
  /// Settings used to print the raw row count under the words "live work on
  /// screen", which claimed live work for a panel full of finished rows.
  int get liveSubagentCount =>
      _subagents.values.where((s) => s.running || s.pending).length;

  /// Same evidence rule for the side-agent/process rows.
  int get liveBackgroundCount =>
      _background.values.where((b) => b.running).length;

  /// The Settings "live work on screen" line, as content the store can be
  /// tested on: live-of-total for each kind, so a remembered row is never
  /// mistaken for work happening now.
  String get liveWorkDiagnostics => '$todosSettled/${todos.length} tasks, '
      '$liveSubagentCount of ${_subagents.length} delegated live, '
      '$liveBackgroundCount of ${_background.length} side live';

  /// Ask the host which children this conversation owns.
  ///
  /// Best-effort and coalesced, but scoped to the conversation that asked: a
  /// read in flight for a DIFFERENT conversation is not an answer for this one,
  /// and an answer for a conversation that is no longer on screen changes
  /// nothing.
  Future<void> refreshSessionSubagents() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (_client.state != GwConnectionState.open) return;
    if (_subagentListUnsupported) return;
    final inFlight = _subagentRefreshInFlight;
    if (inFlight != null && _subagentRefreshSid == sid) {
      _subagentTrailingRead = true;
      return inFlight;
    }
    final fut = _doRefreshSessionSubagents(sid);
    _subagentRefreshSid = sid;
    _subagentRefreshInFlight = fut;
    try {
      await fut;
    } finally {
      // Only the read that still owns the slot may clear it.
      if (identical(_subagentRefreshInFlight, fut)) {
        _subagentRefreshInFlight = null;
        _subagentRefreshSid = null;
        if (_subagentTrailingRead) {
          _subagentTrailingRead = false;
          unawaited(refreshSessionSubagents());
        }
      }
    }
  }

  Future<void> _doRefreshSessionSubagents(String sid) async {
    final seq = ++_subagentReadSeq;
    final readBegan = DateTime.now();
    Map<String, dynamic> res;
    try {
      // Same short timeout the process-panel read uses: a panel refresh must not
      // sit on a hung request, because the in-flight guard would freeze the poll.
      res = await _client.request('subagent.list', {'session_id': sid}, 5000);
    } catch (error) {
      if (_disposed || sid != _activeSessionId || seq < _subagentAppliedSeq) {
        return; // stale: this read gets to report no verdict at all
      }
      _subagentAppliedSeq = seq;
      if (error is GatewayError && _isUnknownMethod(error)) {
        _subagentListUnsupported = true;
      } else {
        _subagentListFailures++;
      }
      _syncSubagentPolling();
      return;
    }
    if (_disposed || sid != _activeSessionId || seq < _subagentAppliedSeq) {
      return;
    }
    _subagentAppliedSeq = seq;
    _subagentListFailures = 0;
    _subagentReadCount++;
    _applySubagentRows(res['subagents'], res['delegations'],
        readBegan: readBegan);
  }

  /// Fold the host's roster into the panel.
  ///
  /// Unlike a process list, an absent child is NOT deleted: the live roster
  /// forgets a child the moment it ends (`_active_subagents`), so a row this app
  /// saw complete is real history, and the desktop keeps event rows the same way
  /// (`agentRoster.ts::mergeAgentRoster`). A row still claiming to run while the
  /// host no longer lists it stops claiming that, and says it has no verdict
  /// rather than borrowing a completion check.
  ///
  /// [readBegan] is when this answer's read started: a row that reported itself
  /// by live frame after that moment is newer than the answer, so the answer
  /// cannot describe it.
  void _applySubagentRows(Object? value, Object? delegations,
      {DateTime? readBegan}) {
    if (value is! List) {
      // No declared roster: no information, and not a statement that nothing is
      // running. Sparse answers must not erase real work.
      _subagentHostTotal = null;
      _subagentHostRunning = null;
      _subagentOverflow = 0;
      _syncSubagentPolling();
      return;
    }
    final listed = value.whereType<Map>().toList();
    final seen = <String>{};
    var hostRunning = 0;
    var kept = 0;
    _subagentOverflow = 0;
    for (final row in listed) {
      // `subagent_id` is the roster's identity (`_SUBAGENT_SNAPSHOT_FIELDS`);
      // `child_session_id` is the fallback the same reply offers.
      final id = ((row['subagent_id'] ?? '').toString()).isNotEmpty
          ? row['subagent_id'].toString()
          : (row['child_session_id'] ?? '').toString();
      if (id.isEmpty) continue;
      final status = (row['status'] ?? '').toString();
      if (status == 'running' || status == 'queued') hostRunning++;
      if (!_subagents.containsKey(id) && kept >= _maxTrackedActivity) {
        _subagentOverflow++;
        continue;
      }
      seen.add(id);
      kept++;
      final started = row['started_at'];
      final startedAt = started is num
          ? DateTime.fromMillisecondsSinceEpoch((started * 1000).round())
          : null;
      final entry = _subagents.putIfAbsent(
          id, () => SubagentActivity(id: id, startedAt: startedAt));
      if (startedAt != null) entry.startedAt = startedAt;
      final goal = (row['goal'] ?? '').toString().trim();
      if (goal.isNotEmpty) entry.goal = goal;
      final model = (row['model'] ?? '').toString();
      if (model.isNotEmpty) entry.model = model;
      final tool = (row['last_tool'] ?? '').toString();
      if (tool.isNotEmpty) entry.toolName = tool;
      final depth = row['depth'];
      if (depth is num) entry.depth = depth.toInt();
      final toolCount = row['tool_count'];
      if (toolCount is num && toolCount.toInt() > entry.toolCount) {
        // Monotonic like the desktop (`Math.max(s.tool_count, previous)`): a
        // roster reply can be older than the relay frames already folded in.
        entry.toolCount = toolCount.toInt();
      }
      if (status.isNotEmpty) {
        if (SubagentActivity.terminalStatuses.contains(status)) {
          entry.status = status;
          entry.outcomeKnown = true;
          entry.endedWithoutVerdict = false;
          entry.note = '';
        } else if (!entry.settled) {
          // A live status in the roster can never un-settle a child this app
          // already saw finish.
          entry.status = status;
          entry.endedWithoutVerdict = false;
          entry.note = '';
        }
      }
      entry.updatedAt = DateTime.now();
    }
    var settledThisRead = false;
    for (final entry in _subagents.values) {
      if (seen.contains(entry.id) || !entry.running) continue;
      if (readBegan != null && entry.updatedAt.isAfter(readBegan)) continue;
      entry.endedWithoutVerdict = true;
      entry.outcomeKnown = false;
      entry.note = 'the host no longer lists it; how it ended was not reported';
      settledThisRead = true;
    }
    _applyFailedDelegations(delegations, budget: _maxTrackedActivity - kept);
    // A settle on absence alone gets confirmed, so a roster reply that missed a
    // live child for one read cannot end it for good.
    _subagentConfirmReads = settledThisRead
        ? 2
        : (_subagentConfirmReads > 0 ? _subagentConfirmReads - 1 : 0);
    _subagentHostTotal = listed.length;
    _subagentHostRunning = hostRunning;
    _pruneActivity();
    _notify();
    _syncSubagentPolling();
  }

  /// Failed async delegation tasks from the same reply. The live roster forgets
  /// an ended child entirely; `delegations` is the durable read
  /// (`tools/async_delegation.py::failed_delegations_for_session`, documented on
  /// `SubagentListResult`), which is how a child that died while this app was
  /// away still shows up — as the failure it was.
  void _applyFailedDelegations(Object? value, {required int budget}) {
    if (value is! List) return;
    var kept = 0;
    for (final row in value.whereType<Map>()) {
      final delegation = (row['delegation_id'] ?? '').toString();
      if (delegation.isEmpty) continue;
      final index =
          row['task_index'] is num ? (row['task_index'] as num).toInt() : 0;
      final id = '$delegation-$index';
      if (_subagents.containsKey(id)) continue;
      if (kept >= budget) {
        _subagentOverflow++;
        continue;
      }
      kept++;
      final dispatched = row['dispatched_at'];
      final completed = row['completed_at'];
      final entry = SubagentActivity(
        id: id,
        status: (row['status'] ?? 'failed').toString(),
        startedAt: dispatched is num
            ? DateTime.fromMillisecondsSinceEpoch((dispatched * 1000).round())
            : null,
        updatedAt: completed is num
            ? DateTime.fromMillisecondsSinceEpoch((completed * 1000).round())
            : null,
      );
      entry.goal = (row['goal'] ?? '').toString().trim();
      final error = (row['error'] ?? '').toString().trim();
      // The durable row says which task failed; the panel says why.
      entry.summary =
          error.isEmpty ? 'failed without a reported reason' : error;
      entry.outcomeKnown = true;
      _subagents[id] = entry;
    }
  }

  /// The poll follows evidence, never intent: it runs while the host's last
  /// answer says a child is running, while this app holds a row that claims to
  /// be running, or while a settle still needs confirming. It stops when the
  /// conversation settles, when the host has no such verb, and when the socket
  /// is not open.
  ///
  /// There is deliberately no discovery cadence here, unlike `process.list`: a
  /// delegated child announces itself on the relay (`subagent.spawn_requested`,
  /// `subagent.start`) as soon as it starts, and the open/switch/turn-end reads
  /// cover everything the relay missed. Holding a timer open in every idle
  /// conversation would be a poll on faith.
  void _syncSubagentPolling() {
    final settled = _disposed ||
        _subagentListUnsupported ||
        _client.state != GwConnectionState.open;
    final hostRunning = (_subagentHostRunning ?? 0) > 0;
    final localRunning = _subagents.values.any((e) => e.running);
    final confirming = !settled && _subagentConfirmReads > 0;
    if (settled || (!hostRunning && !localRunning && !confirming)) {
      _subagentPollTimer?.cancel();
      _subagentPollTimer = null;
      _subagentPollArmed = null;
      return;
    }
    final interval = _subagentListFailures == 0
        ? subagentPollInterval
        : subagentPollInterval * (1 << _subagentListFailures.clamp(0, 4));
    if (_subagentPollTimer != null && _subagentPollArmed == interval) return;
    _subagentPollTimer?.cancel();
    _subagentPollArmed = interval;
    _subagentPollTimer = Timer.periodic(interval, (_) {
      unawaited(refreshSessionSubagents());
    });
  }

  // ── Transcript photos (hydration) ────────────────────────────────────
  //
  // A photo the user sent lives on the HOST: the send path stages it with
  // `image.attach_bytes`, and the durable row names it with an
  // `@image:<staged path>` token
  // (`session_history.py::_build_persist_message_with_image_refs`). The only
  // bytes the app had were the ones that came out of the picker, kept in the
  // process-local `AttachmentCache` under that path — so a conversation switch,
  // an eviction, or an app restart left the row rendering "Image unavailable",
  // which is what was reported from the device. The host has the file the whole
  // time and
  // serves it (`http_service.dart::mediaBytes` -> `GET /api/media`); it simply
  // was never asked.
  //
  // So hydration asks. A path is re-asked when this app cannot show it and the
  // host has not actually refused it: the asked-once rule that stops a download
  // loop must not turn a cache eviction or a dead socket into a photo the user
  // can never see again.

  /// Reads issued by one hydration pass. A long transcript of photos must not
  /// turn opening a conversation into a download.
  static const int _maxImageFetchesPerPass = 12;

  /// Paths this connection has a definitive answer for: the host says it does
  /// not have the file, will not serve it, or answered with something that is
  /// not an image. Re-asking those spends the phone's data for the same reply.
  final Set<String> _imageRefused = <String>{};
  int _imageAsked = 0;
  int _imageShown = 0;

  /// Failure kinds, kept apart because they are different sentences. The host
  /// not having the file, the host refusing it, a payload that is not usable
  /// image data, and a read that never reached the host are not one bucket.
  int _imageHostMissing = 0;
  int _imageRefusedByHost = 0;
  int _imageUnusable = 0;
  int _imageUnread = 0;
  int _imageTooLarge = 0;

  /// Refs the loaded rows name that no pass has asked for yet, so "12 shown of
  /// 12 asked" cannot hide the rest of a long transcript.
  int _imageDeferred = 0;
  Future<void>? _imageRefreshInFlight;
  bool _imageTrailingPass = false;

  /// Diagnostics, in the same spirit as the process and roster lines: a panel
  /// that shows a photo cannot distinguish "the host has nothing" from "this app
  /// never asked", so the read counts are reported, not only the result.
  /// Settings labels this line, so the string must not repeat the label.
  String get imagesDiagnostics {
    if (_imageAsked == 0) {
      return _imageDeferred > 0
          ? '$_imageDeferred photo refs on screen, none asked yet'
          : 'no photo refs asked';
    }
    final parts = <String>['$_imageShown shown of $_imageAsked asked'];
    if (_imageHostMissing > 0) parts.add('$_imageHostMissing not on the host');
    if (_imageRefusedByHost > 0) {
      parts.add('$_imageRefusedByHost refused by the host');
    }
    if (_imageUnread > 0) parts.add('$_imageUnread could not be read');
    if (_imageUnusable > 0) parts.add('$_imageUnusable not usable image data');
    if (_imageTooLarge > 0) parts.add('$_imageTooLarge too large to keep here');
    if (_imageDeferred > 0) parts.add('$_imageDeferred not asked yet');
    return parts.join(', ');
  }

  /// True when the bubble can source this itself: an inline data URL or a real
  /// http(s) link the phone can reach. Those must NOT be proxied through the
  /// gateway (`/api/media` only reads this host's disk anyway).
  static bool _imageIsSelfSourced(String src) {
    if (src.startsWith('data:image/')) return true;
    final uri = Uri.tryParse(src);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// Fetch any photos the loaded rows name that this device cannot draw yet.
  ///
  /// Public so a test (and a later retry path) can await one pass; the store
  /// itself fires it unawaited after every hydration, which is what makes the
  /// photos come back on their own.
  Future<void> refreshTranscriptImages() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (_client.state != GwConnectionState.open) return;
    final inFlight = _imageRefreshInFlight;
    if (inFlight != null) {
      _imageTrailingPass = true;
      return inFlight;
    }
    final fut = _doRefreshTranscriptImages(sid);
    _imageRefreshInFlight = fut;
    try {
      await fut;
    } finally {
      if (identical(_imageRefreshInFlight, fut)) {
        _imageRefreshInFlight = null;
        if (_imageTrailingPass) {
          _imageTrailingPass = false;
          unawaited(refreshTranscriptImages());
        }
      }
    }
  }

  Future<void> _doRefreshTranscriptImages(String sid) async {
    final eligible = <String>[];
    final queued = <String>{};
    // Newest first. The transcript is reversed, so the refs at the END of
    // `_messages` are the ones on the user's screen; walking oldest-first spent
    // the cap on photos above the fold and left the visible ones blank.
    for (final m in _messages.reversed) {
      for (final ref in m.attachments) {
        if (!ref.startsWith('@image:')) continue;
        final src = ChatMessage.unwrapAttachmentRef(ref);
        if (src.isEmpty || _imageIsSelfSourced(src)) continue;
        if (_imageRefused.contains(src)) continue;
        // Bytes already here: nothing to ask. Bytes NOT here that this app once
        // fetched mean the cache pushed them out, and a bounded cache plus a
        // capped pass makes that normal. Re-ask rather than leave the row
        // reading "Image unavailable" for the rest of the session.
        if (AttachmentCache.bytesFor(src) != null) continue;
        if (!queued.add(src)) continue;
        eligible.add(src);
      }
    }
    final sources = eligible.take(_maxImageFetchesPerPass).toList();
    _imageDeferred = eligible.length - sources.length;
    if (sources.isEmpty) return;
    var changed = false;
    for (final src in sources) {
      if (_disposed) return;
      // The user moved on: stop spending. The incoming conversation's own
      // hydration asks for ITS photos.
      if (sid != _activeSessionId) return;
      _imageAsked++;
      final res = await _http.mediaBytes(src);
      if (_disposed) return;
      if (res.ok && res.bytes != null) {
        final bytes = res.bytes!;
        if (bytes.length > AttachmentCache.maxEntryBytes) {
          // The cache will not hold this one, and pretending otherwise would
          // promise a photo this device cannot draw. Asking again changes
          // nothing, so it joins the answered set.
          _imageTooLarge++;
          _imageRefused.add(src);
        } else {
          AttachmentCache.put(src, bytes);
          _imageShown++;
          changed = true;
        }
      } else {
        _noteImageFailure(src, res);
      }
    }
    // Bytes are path-keyed, so a late answer is still true for the conversation
    // that asked; only the repaint is gated on it still being on screen.
    if (changed && !_disposed && sid == _activeSessionId) _notify();
  }

  /// Bucket a failed photo read by the answer the host actually gave.
  ///
  /// `MediaBytes` carries `status` and `detail` precisely so these stay apart:
  /// folding every failure into one number and calling it "unavailable on the
  /// host" reports the host's verdict for failures the host never made, which
  /// is the inversion this class exists to prevent.
  void _noteImageFailure(String src, MediaBytes res) {
    final status = res.status;
    if (status == null) {
      // No HTTP answer at all: a dead socket, a hung dial, a name that would
      // not resolve. That is this app's read failing, not the host saying the
      // file is gone, so it stays askable.
      _imageUnread++;
      return;
    }
    if (status == 404) {
      _imageHostMissing++;
      _imageRefused.add(src);
      return;
    }
    if (status == 413 || status == 415 || status == 401 || status == 403) {
      // The host has it and will not serve it, or will not serve it to this
      // caller: definitive for this connection, and re-asked only when a new
      // connection starts.
      _imageRefusedByHost++;
      _imageRefused.add(src);
      return;
    }
    if (status == 200) {
      // The host answered and the payload was not usable image data.
      _imageUnusable++;
      _imageRefused.add(src);
      return;
    }
    // 5xx and anything else unexpected: the host had a problem, not the file.
    _imageUnread++;
  }

  /// A new connection may face a different host (or files that appeared since),
  /// so the answered-once rule restarts at the connection boundary. This runs on
  /// connect, on reauth, and on a recovered socket: a photo whose read failed
  /// while the line was down is not a photo the host lost.
  void _resetImageHydration() {
    final host = config.url;
    if (_lastMediaHost != null && _lastMediaHost != host) {
      // The byte cache is process-global and keyed by the host's own path, so a
      // different gateway can collide with the previous one's bytes under the
      // same `/…/.hermes/images/…` name. Drop them on a real host change.
      AttachmentCache.clear();
    }
    _lastMediaHost = host;
    _imageRefused.clear();
    _imageAsked = 0;
    _imageShown = 0;
    _imageHostMissing = 0;
    _imageRefusedByHost = 0;
    _imageUnusable = 0;
    _imageUnread = 0;
    _imageTooLarge = 0;
    _imageDeferred = 0;
    _imageTrailingPass = false;
  }

  String? _lastMediaHost;

  /// Take the activity state that a resume/create snapshot carries.
  ///
  /// The task list is the piece the gateway attaches to a snapshot
  /// (`tui_gateway/session_registry.py::_attach_todo_state`); it is not part of
  /// the message rows, so a hydrator that ignores it shows an open conversation
  /// with no plan until the next `todo.updated`. A snapshot without the key
  /// simply leaves the list to fill from live events.
  void _hydrateActivityFromSnapshot(Map res) {
    final state = res['todo_state'];
    if (state is Map) _applyTodoSnapshot(state, force: true);
  }

  // ── Persistent long-horizon goal (composer status parity) ─────────
  // A `/goal <text>` goal persists across many turns. Its live state is read
  // on demand via the read-only `slash.exec {command:'goal status'}` RPC and
  // parsed into [activeGoal] — the same mechanism and output strings the
  // Hermes desktop uses. The transcript renders it as a persistent bar above
  // the composer. Goal state is per-active-session and is cleared on a
  // conversation switch (each session has its own goal).
  GoalStatus? _activeGoal;
  GoalStatus? get activeGoal => _activeGoal;

  /// Serialize concurrent `goal status` pulls so a slow response can never
  /// overwrite a fresher one. Coalescing is keyed to the session that asked:
  /// a request for a DIFFERENT conversation owes its own read rather than
  /// joining one that can only answer for the old session.
  Future<void>? _goalRefreshInFlight;
  String? _goalRefreshSid;

  /// Freshness tokens for goal state, mirroring the process panel's seq pair.
  /// A read captures [_goalReadSeq] before it asks and may apply only if no
  /// newer verdict (a later read or an authoritative session.control.update)
  /// has been applied since. NEVER reset these at a connection or session
  /// boundary: zeroing them lets a pre-boundary answer apply last and raise
  /// the watermark above every later read.
  int _goalReadSeq = 0;
  int _goalAppliedSeq = 0;

  /// Best-effort refresh of the active session's goal bar. Returns immediately
  /// (and no-ops) when there is no live session. Swallows all errors: an
  /// older gateway without `/goal status`, a transport blip, or a draft
  /// session simply leaves the bar unchanged.
  Future<void> refreshGoal() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty || _loadingSession) return;
    if (_client.state != GwConnectionState.open) return;
    // Coalesce only a same-session in-flight pull. A different session must
    // owe its own read; joining the old one would discard its answer (wrong
    // sid) and never ask about the conversation now on screen.
    final inFlight = _goalRefreshInFlight;
    if (inFlight != null && _goalRefreshSid == sid) return inFlight;
    final fut = _doRefreshGoal(sid);
    _goalRefreshSid = sid;
    _goalRefreshInFlight = fut;
    try {
      await fut;
    } finally {
      if (identical(_goalRefreshInFlight, fut)) {
        _goalRefreshInFlight = null;
        _goalRefreshSid = null;
      }
    }
  }

  Future<void> _doRefreshGoal(String sid) async {
    final seq = ++_goalReadSeq;
    try {
      final res = await _client
          .request('slash.exec', {'session_id': sid, 'command': 'goal status'});
      // Stale after a switch, or superseded by a newer authoritative verdict
      // (a session.control.update event or a later read) while in flight.
      if (_disposed || sid != _activeSessionId || seq < _goalAppliedSeq) return;
      _goalAppliedSeq = seq;
      final output = (res['output'] ?? '').toString();
      final result = parseGoalStatusText(output);
      if (result is GoalParseNone) {
        // No goal / cleared — reflect that (drop the bar if one is showing).
        if (_activeGoal != null) {
          _activeGoal = null;
          _notify();
        }
      } else if (result is GoalParseValue) {
        // Reflect the gateway's current goal, whatever its state. A `done`
        // goal stays visible (green "done") until the user dismisses it with
        // the bar's X button (which sends `/goal clear`) — the bar is an
        // honest mirror of the gateway, and dismissing it is an explicit act.
        final goal = result.goal;
        final cur = _activeGoal;
        if (cur == null ||
            cur.title != goal.title ||
            cur.status != goal.status ||
            cur.detail != goal.detail) {
          _activeGoal = goal;
          _notify();
        }
      }
      // GoalParseUnchanged: keep the previous state (unrecognized line).
    } catch (_) {
      // Best-effort: never surface a goal-fetch failure as an error state.
    }
  }

  /// Apply the goal portion of an authoritative `session.control.update`
  /// snapshot. A present `goal: null` is an authoritative clear (drop the bar);
  /// an ABSENT goal key is a sparse payload carrying no goal information and
  /// keeps the current bar. A `done` goal stays visible until explicit dismiss
  /// (round11); only a clear drops it. The GoalStatus model carries no
  /// subgoals/gates fields, so only title/status/detail are mapped.
  void _applyControlGoal(Map<dynamic, dynamic> control) {
    if (!control.containsKey('goal')) return; // sparse: no information
    final goal = control['goal'];
    // This event is the newest verdict: raise the applied watermark above any
    // read already in flight so a stale answer cannot resurrect an older goal.
    _goalAppliedSeq = ++_goalReadSeq;
    if (goal == null) {
      if (_activeGoal != null) {
        _activeGoal = null;
        _notify();
      }
      return;
    }
    if (goal is! Map) return; // malformed: keep current state
    final title = (goal['title'] ?? '').toString().trim();
    final status = (goal['status'] ?? '').toString();
    if (title.isEmpty || status.isEmpty) return;
    String? detail;
    final used = goal['turns_used'];
    final max = goal['max_turns'];
    if (used is num && max is num && max > 0) {
      detail = '${used.toInt()}/${max.toInt()} turns';
    }
    final next = GoalStatus(
        status: status,
        title: title,
        detail: detail,
        updatedAt: DateTime.now());
    final cur = _activeGoal;
    if (cur == null ||
        cur.title != next.title ||
        cur.status != next.status ||
        cur.detail != next.detail) {
      _activeGoal = next;
      _notify();
    }
  }

  /// Dismiss the goal bar: send `/goal clear` to the gateway (the authoritative
  /// action — the gateway keeps a finished goal around until it's cleared, so
  /// this is what actually makes it go away) and drop the local bar. The
  /// command runs immediately (dispatch) even mid-turn.
  Future<void> dismissGoal() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    // Drop the bar now (optimistic) so the X responds instantly.
    if (_activeGoal != null) {
      _activeGoal = null;
      _notify();
    }
    try {
      await _client
          .request('slash.exec', {'session_id': sid, 'command': 'goal clear'});
    } catch (_) {
      // Best-effort. If it failed, the next refresh will restore the bar.
    }
  }

  /// Drop the goal bar (used on conversation switch). Idempotent; notifies
  /// only on change.
  void clearGoal() {
    if (_activeGoal != null) {
      _activeGoal = null;
      _notify();
    }
  }

  /// Test seam: install a goal directly without a gateway round-trip, so the
  /// goal bar UI can be exercised in isolation. Production code only sets the
  /// goal through [refreshGoal]/[clearGoal].
  @visibleForTesting
  void setGoalForTest(GoalStatus? goal) {
    _activeGoal = goal;
    _notify();
  }

  // The roster owns server pins after the host supplies a pin flag. Older
  // sidecars keep the same host-keyed local preference, never a second vote
  // over an explicit server false.
  final Set<String> _pinned = {};
  final Map<String, bool> _pendingPins = {};
  bool _serverPins = false;
  Future<void>? _localPinsLoad;
  Future<bool>? _pinMigration;
  bool _pinMigrationChecked = false;
  String get _pinHost =>
      Uri.tryParse(config.baseUrl)?.host ?? config.baseUrl.trim();
  String get _pinsKey => 'talaria.pins.$_pinHost';
  String get _pinsMigratedKey => 'talaria.serverPinsMigrated.$_pinHost';
  Set<String> get pinnedIds => Set.unmodifiable(_pinned);

  /// True when the conversation with stored id [id] is pinned to the top.
  bool isPinned(String id) => _pinned.contains(id);

  // ── Session categories (client-side display preference) ───────────
  // The gateway keeps ONE session list and cannot filter it by source, so
  // every client sees cron jobs, subagent runs, Telegram and API sessions
  // mixed in with the conversations a person actually had. On a gateway in
  // normal use those outnumber human conversations several times over, which
  // is what buries the human ones. So the roster hides the recognised
  // non-human sources by default and offers a way to show them.
  //
  // Same shape as the pin set: the store owns the pure flag and the
  // segmentation logic (unit-testable, no SharedPreferences), and the
  // sessions sheet owns persistence, keyed to the gateway host.
  bool _showBackgroundSessions = false;
  bool get showBackgroundSessions => _showBackgroundSessions;

  /// Show or hide the recognised non-human conversations in the roster.
  void setShowBackgroundSessions(bool value) {
    if (_showBackgroundSessions == value) return;
    _showBackgroundSessions = value;
    notifyListeners();
  }

  /// How many rows the roster is currently holding back, for the toggle label.
  /// Zero once they are being shown, because then nothing is held back. Pinned
  /// rows are never held back, so they never count.
  int hiddenBackgroundCount(List<SessionRow> sessions) {
    if (_showBackgroundSessions) return 0;
    return sessions
        .where((s) =>
            isBackgroundSessionSource(s.source) && !_pinned.contains(s.id))
        .length;
  }

  /// Replace or add to the pin set and notify only when membership changes.
  void applyPinned(Iterable<String> ids, {bool clear = false}) {
    final next = <String>{
      if (!clear) ..._pinned,
      ...ids.where((id) => id.isNotEmpty),
    };
    if (setEquals(next, _pinned)) return;
    _pinned
      ..clear()
      ..addAll(next);
    _notify();
  }

  /// Toggle the pinned state of the conversation with stored id [id].
  /// Returns the new pinned state. Pure (no I/O); the caller persists.
  bool togglePin(String id) {
    final now = _pinned.contains(id) ? false : true;
    if (now) {
      _pinned.add(id);
    } else {
      _pinned.remove(id);
    }
    _notify();
    return now;
  }

  Future<void> _loadLocalPins() => _localPinsLoad ??= () async {
        try {
          final prefs = await SharedPreferences.getInstance();
          final ids = prefs.getStringList(_pinsKey);
          if (!_disposed && !_serverPins && ids != null) {
            applyPinned(ids, clear: true);
          }
        } catch (_) {
          // Local pins remain usable if preference storage is unavailable.
        }
      }();

  /// Hydrate the host-keyed local pin set for the picker. Local mode only;
  /// server pins arrive with the roster. The sheet fires this on open, the
  /// same place the local set has always been read, so a plain roster refresh
  /// never waits on preference storage.
  Future<void> hydrateLocalPins() async {
    if (!_serverPins) await _loadLocalPins();
  }

  Future<void> _saveLocalPins() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_pinsKey, _pinned.toList());
    } catch (_) {
      // Keep the local change in memory.
    }
  }

  void _syncServerPins() {
    applyPinned([
      for (final row in _sessions)
        if (_pendingPins[row.id] ?? row.pinned ?? false) row.id,
    ], clear: true);
  }

  /// Set a roster pin, returning a message suitable for the picker on failure.
  Future<String?> setPinned(String id, bool pinned) async {
    if (!_serverPins) await _loadLocalPins();
    if (_disposed) return null;
    if (!_serverPins) {
      if (isPinned(id) != pinned) togglePin(id);
      await _saveLocalPins();
      return null;
    }
    if (_pinMigration case final migration?) await migration;
    if (_disposed) return null;
    if (_pendingPins.containsKey(id)) {
      return 'A pin change is already in progress.';
    }
    final index = _sessions.indexWhere((row) => row.id == id);
    if (index < 0) return 'Could not update pin: not_found';
    final revision = _sessions[index].runtimeRevision;
    _pendingPins[id] = pinned;
    _syncServerPins();
    try {
      await _writeSidebarPin(id, pinned, revision);
      return null;
    } catch (e) {
      final reason = e is GatewayError ? _refusalReason(e) : null;
      return 'Could not update pin: ${reason ?? _shortError(e)}';
    } finally {
      _pendingPins.remove(id);
      if (!_disposed) {
        _syncServerPins();
        unawaited(loadSessions());
      }
    }
  }

  Future<void> _writeSidebarPin(String id, bool pinned, int? revision) async {
    final known = revision ?? await _http.sidebarRevision(id);
    if (_disposed) throw GatewayError('Conversation roster is closed');
    var fence = known ?? 0;
    Future<Map<String, dynamic>> send() => _mutate(
          'sidebar',
          {'pinned': pinned},
          sessionId: id,
          expectedRevision: fence,
          retryStale: false,
        );
    Map<String, dynamic> receipt;
    try {
      receipt = await send();
    } on GatewayError catch (e) {
      final data = e.data;
      final fresh = data is Map ? data['revision'] : null;
      if (e.code != 4001 ||
          _refusalReason(e) != 'revision_conflict' ||
          fresh is! int ||
          fresh <= fence) {
        rethrow;
      }
      // WS-only picker pages can omit the fence. An initial zero CAS cannot
      // write a nonzero row; its definite refusal supplies the exact fence for
      // one NEW write. A conflict on a known fence is surfaced, never retried.
      if (known != null) {
        _updatePinRow(id, fresh);
        rethrow;
      }
      fence = fresh;
      receipt = await send();
    }
    final committed = receipt['revision'];
    if (receipt['session_id'] != id ||
        receipt['operation'] != 'sidebar' ||
        receipt['pinned'] != pinned ||
        committed is! int ||
        committed < fence) {
      throw GatewayError('Gateway returned a mismatched sidebar receipt');
    }
    if (_disposed) return;
    // A roster read already underway may have been served before this commit.
    ++_rosterFetchSeq;
    _updatePinRow(id, committed, pinned: pinned);
    if (committed > (_revisions[id] ?? -1)) _revisions[id] = committed;
    if (id == _activeSessionId && committed > (_revision ?? -1)) {
      _revision = committed;
    }
  }

  void _updatePinRow(String id, int revision, {bool? pinned}) {
    final index = _sessions.indexWhere((row) => row.id == id);
    if (index < 0) return;
    final row = _sessions[index];
    if (revision < (row.runtimeRevision ?? -1)) return;
    _sessions[index] = row.copyWithSidebar(pinned: pinned, revision: revision);
  }

  Future<bool> _migrateLocalPins() async {
    var wrote = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ids =
          prefs.getStringList(_pinsKey)?.where((id) => id.isNotEmpty).toSet();
      final alreadyMigrated = prefs.getBool(_pinsMigratedKey) == true;
      // Do not repeat attempted writes in this store if saving the marker fails.
      _pinMigrationChecked = true;
      if (ids == null || ids.isEmpty || alreadyMigrated) return false;
      for (final id in ids) {
        if (_disposed) return wrote;
        final index = _sessions.indexWhere((row) => row.id == id);
        try {
          final revision = index < 0 ? null : _sessions[index].runtimeRevision;
          await _writeSidebarPin(id, true, revision);
          wrote = true;
          if (!_disposed) _syncServerPins();
        } catch (e) {
          final reason = e is GatewayError ? _refusalReason(e) : null;
          if (reason != 'not_found') {
            debugPrint(
                'Could not migrate local pin: ${reason ?? _shortError(e)}');
          }
        }
      }
      if (!_disposed && await prefs.setBool(_pinsMigratedKey, true)) {
        await prefs.remove(_pinsKey);
      }
    } catch (_) {
      // A preference failure must not change which pins the server reports.
    }
    return wrote;
  }

  Future<void> _refreshPinMode() async {
    if (!_serverPins) {
      // Local pins hydrate on picker open / toggle, not on the roster read
      // path, so a session list refresh never blocks on preference storage.
      return;
    }
    if (_pinMigration case final migration?) {
      await migration;
      return;
    }
    if (_pinMigrationChecked) return;
    final migration = _migrateLocalPins();
    _pinMigration = migration;
    final wrote = await migration;
    _pinMigration = null;
    if (wrote && !_disposed) await loadSessions();
  }

  void _discardDeletedPin(String id) {
    // In-memory only, as today: the next local save (or the one-time
    // migration, which tolerates not_found) retires the stored entry. A
    // delete must not block on preference storage.
    if (_pinned.remove(id)) _notify();
  }

  // ── Roster segmentation (pinned + time buckets) ───────────────────
  /// Time-bucket label for a conversation's [unixSeconds] LAST-ACTIVITY
  /// stamp, or null when it has no timestamp (those rows fall into 'Older').
  /// Callers pass [SessionRow.effectiveActivity], not the creation time: a
  /// conversation answered today belongs in Today no matter when it started
  /// (Hermes Desktop's sidebar has bucketed this way all along; the WS
  /// session.list row just never carried the stamp to make it possible).
  static String? _rosterTimeBucket(double unixSeconds) {
    if (unixSeconds <= 0) return null;
    final d = DateTime.fromMillisecondsSinceEpoch((unixSeconds * 1000).round());
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(d.year, d.month, d.day);
    final days = today.difference(that).inDays;
    if (days < 0) return 'Today'; // clock skew guard — treat as current
    if (days == 0) return 'Today';
    if (days == 1) return 'Yesterday';
    if (days <= 7) return 'This week';
    if (days <= 31) return 'This month';
    return 'Older';
  }

  /// Order the stored-session roster into display segments: the PINNED group
  /// first (most recent first, the gateway's own order), then one segment per
  /// time bucket in newest-first order (Today, Yesterday, This week, This
  /// month, Older), each preserving the gateway's most-recent-first order.
  ///
  /// Conversations from a recognised non-human source (cron, subagent runs,
  /// Telegram, API callers, the rest of the platforms) are held back unless
  /// [showBackgroundSessions] is on, in which case they follow the human
  /// segments grouped by source label. A PINNED row is never held back: pinning
  /// is an explicit act by the person using the app, so it outranks the
  /// category default. Pure and side-effect free — safe to call every build.
  List<RosterSegment> segmentedSessions(List<SessionRow> sessions) {
    final pinnedRows = <SessionRow>[];
    final byBucket = <String, List<SessionRow>>{
      'Today': [],
      'Yesterday': [],
      'This week': [],
      'This month': [],
      'Older': [],
    };
    final byCategory = <String, List<SessionRow>>{};
    for (final s in sessions) {
      if (_pinned.contains(s.id)) {
        pinnedRows.add(s);
        continue;
      }
      final category = sessionCategoryLabel(s.source);
      if (category != null) {
        // With the human roster showing, these are held back entirely. With the
        // automation view on they are the content.
        if (!_showBackgroundSessions) continue;
        byCategory.putIfAbsent(category, () => <SessionRow>[]).add(s);
        continue;
      }
      // A human conversation, which the automation view does not show: the two
      // are separate views rather than one appended list.
      if (_showBackgroundSessions) continue;
      final bucket = _rosterTimeBucket(s.effectiveActivity) ?? 'Older';
      byBucket[bucket]!.add(s);
    }
    final out = <RosterSegment>[];
    // Pinned leads BOTH views: a pin is an explicit act and outranks the view.
    if (pinnedRows.isNotEmpty) {
      pinnedRows
          .sort((a, b) => b.effectiveActivity.compareTo(a.effectiveActivity));
      out.add(RosterSegment('', pinnedRows));
    }
    if (_showBackgroundSessions) {
      final labels = byCategory.keys.toList()
        ..sort((a, b) {
          final rank = sessionCategoryRank(a).compareTo(sessionCategoryRank(b));
          return rank != 0 ? rank : a.compareTo(b);
        });
      for (final label in labels) {
        final rows = byCategory[label]!
          ..sort((a, b) => b.effectiveActivity.compareTo(a.effectiveActivity));
        out.add(RosterSegment(label, rows));
      }
    } else {
      for (final label in byBucket.keys) {
        final rows = byBucket[label]!
          // Most recent REPLY first inside a bucket. The REST roster
          // already arrives in this order (order=recent), but the WS
          // fallback and pinned back-fill can arrive in other orders, and
          // an explicit sort keeps the two paths identical.
          ..sort((a, b) => b.effectiveActivity.compareTo(a.effectiveActivity));
        if (rows.isNotEmpty) out.add(RosterSegment(label, rows));
      }
    }
    return out;
  }

  // Models / profiles (Settings)
  List<ModelOption> _models = [];
  List<ModelOption> get models => List.unmodifiable(_models);

  // ── Live "current model" tracking ─────────────────────────────────
  // The gateway bakes `is_current` into model.options ONCE at load time, and
  // `config.set model` returns only {key, value} (no provider). So the picker
  // recomputes the checkmark live from these fields instead of trusting the
  // frozen ModelOption.isCurrent — which is why the old checkmark never moved
  // after a switch. [currentModelSlug]/[currentModelProvider] are the bare
  // slug + provider of the model actually in use right now.
  String _currentModel = '';
  String get currentModel => _currentModel;
  String _currentModelSlug = '';
  String get currentModelSlug => _currentModelSlug;
  String _currentModelProvider = '';
  String get currentModelProvider => _currentModelProvider;

  /// Split a bare model reference (e.g. `gpt-4o` or `vendor/model`) into
  /// (providerSlug, modelSlug). Empty provider when there is no `/` prefix.
  static ({String slug, String provider}) splitModelRef(String ref) {
    final i = ref.indexOf('/');
    if (i <= 0) return (slug: ref, provider: '');
    return (provider: ref.substring(0, i), slug: ref.substring(i + 1));
  }

  /// The picker's identity key for a model row (`provider:slug`). Used as the
  /// bookmark key so the same model under two providers stays distinct.
  String modelKey(ModelOption m) => '${m.provider ?? ''}:${m.slug}';

  /// The live model identity of the current row. The picker uses this to mark
  /// the checkmark (and pin the current group), so it follows `setModel` and
  /// gateway `session.info` updates.
  bool modelIsCurrent(ModelOption m) {
    if (m.bare.isEmpty) return false;
    if (_currentModelSlug.isEmpty) return m.isCurrent;
    if (m.bare != _currentModelSlug) return false;
    final p = m.provider ?? '';
    return _currentModelProvider.isEmpty || p == _currentModelProvider;
  }

  /// A provider group is "current" when it contains the live model.
  bool providerIsCurrent(ProviderGroup g) => g.models.any(modelIsCurrent);

  /// Set the live current-model identity from a gateway `session.info` /
  /// resume `info` (model + provider). Falls back to splitting the model ref
  /// when no provider is supplied.
  void setLiveModel(String model, {String? provider}) {
    final bare = model.trim();
    _currentModel = bare;
    final p = (provider ?? '').trim();
    if (p.isNotEmpty) {
      _currentModelProvider = p;
      // Strip the `provider/` prefix when the provider is known, so the
      // slug matches the ModelOption.bare that the gateway built from the
      // per-provider model list.
      final prefix = '$p/';
      _currentModelSlug =
          bare.startsWith(prefix) ? bare.substring(prefix.length) : bare;
    } else {
      final split = splitModelRef(bare);
      _currentModelProvider = split.provider;
      _currentModelSlug = split.slug;
    }
    _notify();
  }

  // ── Live model quick-config (header popover) ──────────────────────
  // The gateway's `session.info` payload carries the session's effective
  // `reasoning_effort` ('' = profile default, 'none' = thinking off, or a
  // level), and `config.get fast` reports the service tier. The header's
  // model-name menu edits these LIVE (session-scoped config.set), which
  // applies to the next turn immediately — no restart, no settings round-trip.
  static const reasoningLevels = [
    'minimal',
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
    'ultra'
  ];
  static const defaultReasoningEffort = 'medium';
  String _reasoningEffort = '';
  String get reasoningEffort => _reasoningEffort;
  bool get thinkingEnabled =>
      _reasoningEffort.isNotEmpty && _reasoningEffort != 'none';
  String _fastMode = '';
  String get fastMode => _fastMode;

  /// The gateway's `config.get fast` reports `'fast'` (priority tier) or
  /// `'normal'`; session.info echoes `service_tier: 'priority'|''`. Both are
  /// normalized to this vocabulary here.
  bool get fastEnabled => _fastMode == 'fast';
  bool _modelConfigLoaded = false;

  /// Whether reasoning traces are shown at all (the gateway `reasoning`
  /// DISPLAY switch, independent of whether the model actually thinks). The
  /// Settings "reasoning" toggle is this knob: `hide` collapses every trace
  /// out of the view. Default is show. Distinct from [reasoningEffort], which
  /// decides if/ how much the model thinks.
  bool _showReasoning = true;
  bool get showReasoning => _showReasoning;

  /// Did the gateway confirm that the SESSION flag matching [_showReasoning]
  /// is actually set on the runtime this conversation runs on? Written by
  /// [_applySessionReasoningFlag] from the gateway's own reply, cleared on a
  /// toggle, a session switch, or any attach that could hand back a different
  /// runtime. While it is false, [_ensureSessionReasoningFlagBeforeTurn]
  /// re-writes it before the next send.
  // Confirmation is scoped to (runtime sid, value), not a bare bool. The flag
  // is runtime state (`gateway/session_busy_controls.py::show_reasoning_config`),
  // a re-resume hands back a DIFFERENT sid, and the user's toggle changes the
  // value we expect. An echo for a sid we no longer hold — or for a value the
  // user has since changed — proves nothing about the runtime that is about to
  // run the turn.
  String? _reasoningFlagSid;
  String _reasoningFlagValue = '';

  /// True only while the runtime currently active holds the value this app wants.
  bool get reasoningFlagConfirmed =>
      _reasoningFlagSid != null &&
      _reasoningFlagSid == _activeSessionId &&
      _reasoningFlagValue == (_showReasoning ? '1' : '0');

  /// Which runtime the confirmation belongs to (null when nothing is
  /// confirmed). Surfaced for diagnostics: "the flag is set" is meaningless
  /// unless it says SET ON THE RUNTIME THAT WILL RUN THE TURN.
  String? get reasoningFlagRuntimeId =>
      reasoningFlagConfirmed ? _reasoningFlagSid : null;

  void _confirmReasoningFlag(String sid, String value) {
    _reasoningFlagSid = sid;
    _reasoningFlagValue = value;
  }

  void _invalidateReasoningFlag() {
    _reasoningFlagSid = null;
    _reasoningFlagValue = '';
  }

  // Live-reasoning diagnostics for the current/last turn. The two possible
  // causes of "traces only appear at the end" look identical on screen — the
  // gateway streamed nothing, or the app streamed and failed to paint — and
  // the app cannot see the gateway's side without these numbers. They count
  // what actually arrived on the wire, so one screenshot settles it.
  // Set when an admission started a fresh turn whose first `message.start` has
  // not arrived yet. See the `message.start` case for why the roll cannot happen
  // at submit time.
  bool _reasoningTurnRollPending = false;
  int _reasoningDeltasThisTurn = 0;
  int _reasoningCharsThisTurn = 0;
  int _reasoningDeltasLastTurn = 0;
  int _reasoningCharsLastTurn = 0;
  int get reasoningDeltasThisTurn => _reasoningDeltasThisTurn;
  int get reasoningCharsThisTurn => _reasoningCharsThisTurn;
  int get reasoningDeltasLastTurn => _reasoningDeltasLastTurn;
  int get reasoningCharsLastTurn => _reasoningCharsLastTurn;

  void _noteReasoningDelta(GatewayEvent ev) {
    _reasoningDeltasThisTurn++;
    _reasoningCharsThisTurn += ev.text.length;
  }

  /// Roll the per-turn counters at the START of a turn, keeping the previous
  /// turn's numbers readable while the new one runs.
  void _beginReasoningTurnCounters() {
    if (_reasoningDeltasThisTurn > 0 || _reasoningCharsThisTurn > 0) {
      _reasoningDeltasLastTurn = _reasoningDeltasThisTurn;
      _reasoningCharsLastTurn = _reasoningCharsThisTurn;
    }
    _reasoningDeltasThisTurn = 0;
    _reasoningCharsThisTurn = 0;
  }

  @visibleForTesting
  void resetReasoningCountersForTest() {
    _reasoningDeltasThisTurn = 0;
    _reasoningCharsThisTurn = 0;
    _reasoningDeltasLastTurn = 0;
    _reasoningCharsLastTurn = 0;
  }

  /// Fresh read of the reasoning DISPLAY switch (show/hide). Called when the
  /// model quick-config opens so the trace-visibility reflects the live value
  /// (loadModelConfig is one-shot and only reads the effort).
  Future<void> refreshReasoningDisplay() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('config.get', {
        'key': 'reasoning',
        'session_id': _activeSessionId ?? '',
      });
      final d = (res['display'] ?? '').toString();
      final visible = d != 'hide';
      if (visible != _showReasoning) {
        _setShowReasoning(visible);
        if (!_disposed) _notify();
      }
    } catch (_) {
      // Best-effort: keep the current value.
    }
  }

  /// The session's /busy mode (`interrupt` | `queue` | `steer`), read from the
  /// gateway. Null means "not known" (unread, or a legacy gateway that does not
  /// serve `config.get key=busy`): the send path then behaves exactly as it
  /// always has and issues a bare `prompt.submit`.
  ///
  /// On a canonical gateway the mode is applied CLIENT-side (round 73):
  /// `prompt.submit` always admits mid-turn text to the FIFO with status
  /// `queued` regardless of the mode, so steer/interrupt must instead go
  /// through `session.steer` / `session.redirect`. A legacy sidecar still
  /// applies the mode server-side, so its path is left as a bare submit.
  String? _busyInputMode;

  /// The /busy mode for UI affordances. An unread or legacy session reads as
  /// `queue`, the no-client-routing default.
  String get busyInputMode => _busyInputMode ?? 'queue';

  /// Fresh read of the session's /busy mode. Mirrors [refreshReasoningDisplay]:
  /// best-effort, and on any failure (including a legacy gateway's
  /// unknown-method) leaves the mode unknown so the send path stays a bare
  /// submit. Called on resume/attach and after a `/busy` dispatch.
  Future<void> refreshBusyInputMode() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('config.get', {
        'key': 'busy',
        'session_id': _activeSessionId ?? '',
      });
      final value = (res['value'] ?? '').toString();
      if (value == 'interrupt' || value == 'steer' || value == 'queue') {
        if (value != _busyInputMode) {
          _busyInputMode = value;
          if (!_disposed) _notify();
        }
      }
    } catch (_) {
      // Best-effort: an unreadable or legacy mode means "behave as today".
    }
  }

  /// Sticky "this transcript was just (re)opened — scroll to the newest
  /// message" flag consumed by the conversation view.
  ///
  /// It is STICKY on purpose: the jump can only happen after the transcript is
  /// actually hydrated and laid out, and hydration arrives in a LATER
  /// notification than the one that flips the session id (resume returns the
  /// session id, clears the transcript, hydrates, THEN notifies). A one-shot
  /// per-session-id trigger measured a still-empty list (maxScrollExtent 0),
  /// no-oped, and was never retried — which is why reopened conversations
  /// landed at the top instead of the last message. The UI consumes the flag
  /// on the first notification where the list actually has scrollable content;
  /// until then every later notification retries it. A fresh conversation
  /// (empty transcript) consumes it immediately.
  bool _pendingJumpToBottom = false;
  bool get pendingJumpToBottom => _pendingJumpToBottom;

  /// The UI calls this after performing (or intentionally skipping) the jump.
  void consumeJumpToBottom() {
    if (_pendingJumpToBottom) {
      _pendingJumpToBottom = false;
    }
  }

  @visibleForTesting
  set reasoningEffortForTest(String v) {
    _reasoningEffort = v;
    _notify();
  }

  @visibleForTesting
  void resetModelConfigLoadedForTest() {
    _modelConfigLoaded = false;
  }

  /// Pull the session's live thinking/fast config. Fire-and-forget; the menu
  /// renders '—' placeholders until the first read lands.
  ///
  /// `config.get reasoning` returns `{value: <effort>, display: show|hide}` —
  /// the EFFORT (minimal/low/medium/high/xhigh/max/ultra/none) is in `value`;
  /// `display` is the separate show/hide visibility switch. The generic
  /// `configGet` helper prefers `display`, which would be wrong here, so read
  /// the raw value directly.
  Future<void> loadModelConfig() async {
    if (_modelConfigLoaded) return;
    _modelConfigLoaded = true;
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('config.get', {
        'key': 'reasoning',
        'session_id': _activeSessionId ?? '',
      });
      final v = res['value'];
      if (v is String && v.isNotEmpty) _reasoningEffort = v;
      // Also seed the trace-visibility (display: show/hide) so the first open
      // of the menu reflects whether traces are currently shown.
      final d = (res['display'] ?? '').toString();
      if (d.isNotEmpty) _setShowReasoning(d != 'hide');
      await _readSessionReasoningFlag();
      final f = await _client.request('config.get', {
        'key': 'fast',
        'session_id': _activeSessionId ?? '',
      });
      final fv = (f['value'] ?? f['display'])?.toString() ?? '';
      if (fv.isNotEmpty) _fastMode = fv;
    } catch (_) {
      // Best-effort: the session.info echo will correct these live anyway.
    }
    if (!_disposed) _notify();
  }

  /// Re-read the `reasoning` config authoritatively and refresh BOTH local
  /// mirrors: [reasoningEffort] (the `value`, = the model's thinking level) and
  /// [showReasoning] (the `display`, = whether traces render). Used after any
  /// `config.set reasoning` so a quick-config effort change and a Settings
  /// display change can't desync the two, and the transcript updates live.
  Future<void> _resyncReasoning() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('config.get', {
        'key': 'reasoning',
        'session_id': _activeSessionId ?? '',
      });
      final v = res['value'];
      if (v is String) {
        final effort = v.isEmpty ? '' : v;
        if (effort != _reasoningEffort) _reasoningEffort = effort;
      }
      final d = (res['display'] ?? '').toString();
      if (d.isNotEmpty) _setShowReasoning(d != 'hide');
      await _readSessionReasoningFlag();
    } catch (_) {
      // Best-effort: the session.info echo keeps the effort mirror live too.
    }
  }

  /// Toggle trace VISIBILITY (the gateway `reasoning` display switch:
  /// `config.set reasoning show|hide`). Distinct from [setReasoning], which
  /// sets the effort level (whether the model thinks at all). The gateway
  /// writes `display.show_reasoning` (global) AND the active session's
  /// `show_reasoning`, then reports back the normalized word. The store
  /// mirrors it locally immediately and re-reads authoritatively (via
  /// [_resyncReasoning]) so the transcript re-derives every message's
  /// `effectiveReasoning` live. Display-only: the raw trace text always stays
  /// in `ChatMessage.reasoning`, so hiding never destroys anything and
  /// re-showing restores every trace.
  Future<String> setReasoningDisplay(bool show) async {
    _setShowReasoning(show);
    _notify();
    if (_canonical && (_activeSessionId ?? '').isNotEmpty) {
      // The canonical home for this switch is the SESSION flag the gateway's
      // turn reads; `config.set reasoning` is the model-effort key there.
      try {
        final value = show ? '1' : '0';
        final res = await _client.request('config.set', {
          'session_id': _activeSessionId,
          'key': 'show_reasoning',
          'value': value,
        });
        final v = res['value']?.toString() ?? '';
        if (v == '1' || v == '0') {
          final local = _showReasoning;
          _setShowReasoning(v == '1');
          // Confirmed only when the ACTIVE runtime now holds what this app
          // asked for. An echo naming a runtime we no longer address, or a
          // value the user has since changed, proves nothing about the turn
          // that is about to run.
          final writtenSid = _activeSessionId;
          if (writtenSid != null &&
              writtenSid.isNotEmpty &&
              v == (local ? '1' : '0')) {
            _confirmReasoningFlag(writtenSid, v);
          } else {
            _invalidateReasoningFlag();
          }
        }
        _notify();
        return _showReasoning ? 'show' : 'hide';
      } catch (e) {
        return _shortError(e);
      }
    }
    return configSet('reasoning', show ? 'show' : 'hide');
  }

  /// Set the session's reasoning effort ('' = profile default, 'none' =
  /// thinking off, or one of [reasoningLevels]). Session-scoped: the
  /// gateway's `config.set reasoning` writes the session runtime, applies it
  /// to the live agent for the NEXT turn, and emits a `session.info` echo.
  Future<String> setReasoning(String level) async {
    _reasoningEffort = level;
    _notify();
    return configSet('reasoning', level);
  }

  /// Toggle fast (priority service tier) on or off, session-scoped.
  Future<String> setFast(bool enabled) async {
    // Normalized local vocabulary: 'fast' on, 'normal' off (config.get fast
    // reports these; fastEnabled compares against 'fast').
    _fastMode = enabled ? 'fast' : 'normal';
    _notify();
    return configSet('fast', enabled ? 'fast' : 'normal');
  }

  // ── Picker UI persistence (bookmarks + open/closed state) ─────────
  // Stored per connected gateway so different gateways keep separate picker
  // layouts. Keyed by the gateway base URL (not the credential path, which
  // can differ across hosts).
  static const _pfx = 'talaria.modelpicker.';
  String _pickerKey = '';
  Future<SharedPreferences> _prefs() async {
    // Key the picker state to the gateway host so different gateways keep
    // separate bookmarks and layouts.
    final host = Uri.tryParse(config.baseUrl)?.host ?? config.baseUrl.trim();
    _pickerKey = '$_pfx$host.';
    return SharedPreferences.getInstance();
  }

  final Set<String> _bookmarked = {};
  Set<String> get bookmarked => Set.unmodifiable(_bookmarked);
  final Set<String> _collapsedProviders = {};
  Set<String> get collapsedProviders => Set.unmodifiable(_collapsedProviders);
  bool _pickerPrefsLoaded = false;
  bool _pickerPrefsLoading = false;
  int _bookmarkRevision = 0;
  int _collapseRevision = 0;

  /// Load the picker's persisted bookmarks + collapsed-state for this gateway.
  /// Best-effort: a missing/corrupt preference file simply yields a fresh
  /// picker. Idempotent (a second call is a no-op once loaded).
  Future<void> loadPickerState() async {
    if (_pickerPrefsLoaded || _pickerPrefsLoading) return;
    _pickerPrefsLoading = true;
    final bookmarkRevision = _bookmarkRevision;
    final collapseRevision = _collapseRevision;
    try {
      final prefs = await _prefs();
      final bm = prefs.getStringList('${_pickerKey}bookmarks') ?? const [];
      if (bookmarkRevision == _bookmarkRevision) {
        _bookmarked
          ..clear()
          ..addAll(bm);
      }
      final col = prefs.getStringList('${_pickerKey}collapsed') ?? const [];
      if (collapseRevision == _collapseRevision) {
        _collapsedProviders
          ..clear()
          ..addAll(col);
      }
      _pickerPrefsLoaded = true;
    } catch (_) {
      // Persistence is best-effort; keep any in-memory choices intact.
    } finally {
      _pickerPrefsLoading = false;
      _notify();
    }
  }

  Future<void> _savePickerPrefs() async {
    try {
      final prefs = await _prefs();
      await prefs.setStringList('${_pickerKey}bookmarks', _bookmarked.toList());
      await prefs.setStringList(
          '${_pickerKey}collapsed', _collapsedProviders.toList());
    } catch (_) {
      // Persistence is best-effort; the in-memory state is the source of truth.
    }
  }

  /// Bookmark (or un-bookmark) a model by `provider:slug` key. Bookmarked
  /// models float to the top of the picker, above every provider group.
  void toggleBookmark(String modelKey) {
    _bookmarkRevision++;
    if (_bookmarked.contains(modelKey)) {
      _bookmarked.remove(modelKey);
    } else {
      _bookmarked.add(modelKey);
    }
    unawaited(_savePickerPrefs());
    _notify();
  }

  /// Remember whether a provider category is collapsed. `null` means "default
  /// (open)". Persisted so the picker restores the user's layout on return.
  void setProviderCollapsed(String providerSlug, bool collapsed) {
    _collapseRevision++;
    if (collapsed) {
      _collapsedProviders.add(providerSlug);
    } else {
      _collapsedProviders.remove(providerSlug);
    }
    unawaited(_savePickerPrefs());
    _notify();
  }

  bool isProviderCollapsed(String providerSlug) =>
      _collapsedProviders.contains(providerSlug);

  /// Models the user bookmarked, in bookmark order (top-to-bottom).
  List<ModelOption> get bookmarkedModels {
    final byKey = {for (final m in _models) '${m.provider ?? ''}:${m.slug}': m};
    final out = <ModelOption>[];
    for (final k in _bookmarked) {
      final m = byKey[k];
      if (m != null) out.add(m);
    }
    return out;
  }

  /// Models grouped by provider, with the live-current group pinned to the
  /// top and first-seen order preserved for the rest. Powers the settings'
  /// per-provider collapsible categories (a flat list is hard to navigate once
  /// several providers are linked).
  List<ProviderGroup> get providerGroups {
    final bySlug = <String, ProviderGroup>{};
    final order = <String>[];
    for (final m in _models) {
      final key = (m.provider?.isNotEmpty ?? false) ? m.provider! : '_default';
      ProviderGroup? g = bySlug[key];
      if (g == null) {
        g = ProviderGroup(
          slug: key == '_default' ? 'models' : key,
          name: (m.providerName?.isNotEmpty ?? false)
              ? m.providerName!
              : (key == '_default' ? 'Models' : key),
          models: [],
        );
        bySlug[key] = g;
        order.add(key);
      }
      g.models.add(m);
    }
    final groups = order.map((k) => bySlug[k]!).toList();
    // Pin the live-current group to the top so the active model is visible
    // first, keeping first-seen order for the rest. A stable partition (NOT
    // List.sort, which is unstable in Dart and would reshuffle non-current
    // providers non-deterministically).
    final currentGroups = groups.where(providerIsCurrent).toList();
    final rest = groups.where((g) => !providerIsCurrent(g)).toList();
    return [...currentGroups, ...rest];
  }

  List<ProfileInfo> _profiles = [];
  List<ProfileInfo> get profiles => List.unmodifiable(_profiles);

  StreamSubscription<GatewayEvent>? _eventSub;
  bool _disposed = false;

  /// Teardown already happened. Anything still holding this store (a queued
  /// continuation, a test) must not resurrect it or assume its timers are dead.
  bool get isDisposed => _disposed;

  // ── Connection ─────────────────────────────────────────────────────

  Future<ProbeResult> probe() => _http.testConnection();

  /// Re-authorize the CURRENT connection in place: swap the credential the
  /// live transport dials with and re-attach to the conversation the user
  /// already has open. The transcript, queued work, and session selection
  /// stay owned by this store - only the socket is re-dialed. This is the
  /// Home "Sign in again" path; the Settings reconnect (which replaces the
  /// whole store and opens a fresh conversation) must not be used for it.
  Future<bool> reauthInPlace(String newBearer) async {
    config.oauthToken = newBearer;
    _authError = null;
    _connectError = null;
    _pendingCardRequestId = null;
    _pendingValueRequests.clear();
    try {
      await _client.connect(isReconnect: true);
    } catch (e) {
      final authRejected = e is GatewayAuthError;
      if (authRejected) _authError = e;
      _connectError = authRejected ? reauthExplanation : e.toString();
      notifyListeners();
      return false;
    }
    // Transport is back: refresh the picker roster and re-attach the open
    // conversation. Resuming the SAME stored id keeps the transcript rows
    // (see shouldClearTranscriptOnSwitch); only the runtime id is renewed.
    unawaited(loadSessions());
    final stored = _activeStoredSessionId;
    if (stored != null && stored.isNotEmpty) {
      // The transport went away and came back: this is a new connection, and the
      // photos this app asked about belong to the old one's answer.
      _resetImageHydration();
      await resumeSession(stored, silent: true);
    }
    _connectError = null;
    notifyListeners();
    return _client.state == GwConnectionState.open;
  }

  Future<void> connect() async {
    _connectError = null;
    _protocolProbed = false;
    // A fresh connection may face a different host, or files that appeared since
    // the last one, so the asked-once rule for transcript photos restarts here.
    _resetImageHydration();
    notifyListeners();
    try {
      await _client.connect();
      // Restore anything queued before the app closed.
      unawaited(_loadQueuedPrompts());
      // Pull the session roster for the picker, then start on a FRESH
      // conversation by default. The old behavior auto-resumed the most
      // recent stored session, which made the app open to a stale
      // conversation on first launch and re-open the same one whenever a
      // backgrounded socket reconnected. Past sessions remain one tap
      // away in the Sessions sheet.
      await loadSessions();
      // A canonical gateway enforces a CLOSED param set on this verb
      // (`tui_gateway/contracts/canonical_sessions.py`) and answers an unknown
      // key with `4001 invalid_params` before the handler runs.
      // `close_on_disconnect` is legal only on the older sidecar contract
      // (`contracts/sessions.py`), so sending it aborts the entire connect on a
      // current gateway — that is what broke sign-in for every user in Nov 2026
      // while Desktop kept working. The app's keep-alive is its own foreground
      // service, never this flag, so there is nothing to lose by dropping it.
      final res = await _client.request('session.create', {'hidden': false});
      final sid = res['session_id'] as String? ?? '';
      if (sid.isEmpty) {
        // Gateway returned no id (e.g. transient); fall back to a local
        // draft so the composer still works and the first prompt lazily
        // creates the session.
        await _newSessionDraft();
        return;
      }
      _activeSessionId = sid;
      _verifiedLiveSessionId = sid;
      // `stored_session_id` is the only spelling this verb answers: the sidecar
      // maps its internal `session_key` INTO that key
      // (`tui_gateway/methods_session.py::_create_session`), and the canonical
      // snapshot declares it. A `session_key` fallback here would be reading a
      // field no create handler emits — `scripts/check_result_shapes.py` says so.
      // (Resume genuinely does answer `session_key`; that site keeps its
      // fallback.)
      final stored = (res['stored_session_id'] ?? '').toString();
      _activeStoredSessionId = stored.isEmpty ? null : stored;
      _attachedStoredId = _activeStoredSessionId;
      // The authority's create answers with the resume snapshot. Recording it
      // is what teaches this store the gateway is canonical: skipping this
      // left a cold start believing the backend was a legacy sidecar, so the
      // first delete/rename from the roster called `session.delete`/`title`
      // and got `unknown_method` from a gateway that serves the authority.
      _noteSnapshot(res);
      _noteExecutionGeneration(res);
      // The create reply IS the resume snapshot, and the task list is not the
      // only thing on it: `pending` names a turn the previous owner died holding
      // (`recover_session_inputs`), which blocks the whole queue behind it. Read
      // it here so a conversation opened onto that state is recognised as
      // blocked rather than shown as freshly idle.
      _notePending(res);
      _messages.clear();
      _transcriptEpoch++;
      _streaming = false;
      _statusLine = '';
      _resetTrackedStatus();
      // An app-created session is not a TUI/Desktop launch, so the gateway's
      // launch default for live reasoning is OFF. Make the session match this
      // app's toggle or the turn installs no reasoning sink at all. AFTER the
      // status reset: the reset deliberately drops the previous runtime's
      // confirmation, and writing first let that reset erase the proof.
      await _applySessionReasoningFlag(sid);
      // The create answer is the resume snapshot, and the task list rides on
      // it (`todo_state`). It is not in the message rows, so this is the only
      // chance to show a plan that already exists.
      _hydrateActivityFromSnapshot(res);
      // A background process may have started while this app was away, and the
      // live event that would have shown it went to whoever was attached then.
      // Ask the host what this conversation owns (its answer, not a replay).
      unawaited(refreshSessionProcesses());
      unawaited(refreshSessionSubagents());
      // Keep the process alive so an idle backgrounded socket is not torn
      // down by the OS (the foreground service is the keep-alive, not a
      // turn lifetime).
      unawaited(_fg.start());
      if (!_disposed) notifyListeners();
    } catch (e) {
      final authRejected = e is GatewayAuthError;
      if (authRejected) {
        _authError = e;
        // Drop any queued live-request state: the next established connection
        // re-arms from the gateway snapshot, and stale ids would suppress it.
        _pendingCardRequestId = null;
        _pendingValueRequests.clear();
      }
      if (authRejected && e.sessionExpired) {
        // The server itself declared the session dead. Invalidate BOTH copies
        // of the native credential: the live config bearer (so no later dial
        // can replay a dead token) and the record for the sign-in screen (so
        // it explains instead of pre-filling garbage). A manually pasted
        // bearer has no stored set to clear - the reason marker still makes
        // the screen honest. The stored-side cleanup is BOUND to the token
        // this dial presented: a late cleanup must never delete a credential
        // the user signed in with in the meantime.
        final presented = config.oauthToken;
        config.oauthToken = '';
        unawaited(_invalidateStoredOAuth(e, presented));
      }
      // The client already parked in authRequired for a rejected credential;
      // do NOT overwrite that with generic error — the UI branches on it.
      _connectError = authRejected ? reauthExplanation : e.toString();
      _conn = authRejected
          ? GwConnectionState.authRequired
          : GwConnectionState.error;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _invalidateStoredOAuth(
      GatewayAuthError e, String presentedAccessToken) async {
    final runner = _oauth;
    if (runner == null) return;
    try {
      // Belt (round 73): a session_expired rejection for the known-expired
      // token left by a transport-failed refresh must not burn a vault set
      // that still holds a valid refresh token. The pre-dial refresh already
      // refuses to present that token; if a rejection for it arrives anyway
      // (a parked/background dial), keep the refreshable set and its marker
      // untouched. Genuine rejections of any other token still invalidate.
      if (presentedAccessToken.isNotEmpty &&
          presentedAccessToken == _transportDeadToken) {
        final current = await runner.store.load(config.baseUrl);
        if (current != null && current.refreshToken.isNotEmpty) {
          return;
        }
      }
      await runner.store.invalidateRejected(
        config.baseUrl,
        expectedAccessToken: presentedAccessToken,
        reason: e.sessionExpired ? 'session_expired' : 'credential_rejected',
      );
    } catch (_) {
      // Secure storage failure must not change the connection outcome.
    }
  }

  void _onState(GwConnectionState s) {
    _conn = s;
    if (s == GwConnectionState.authRequired) {
      // A rejection the CLIENT itself detected (a background backoff dial, or
      // the WS-layer 4401 close) reaches the store through stateChanges, not
      // through connect's catch. Invalidate here too: a dead bearer left in
      // the live config gets re-presented by every later dial, and the
      // stored set would keep pre-filling on the sign-in screen.
      final e = _client.authFailure;
      _authError = e;
      _pendingCardRequestId = null;
      _pendingValueRequests.clear();
      _connectError = e != null ? reauthExplanation : null;
      _streaming = false;
      _statusLine = '';
      if (e != null && e.sessionExpired) {
        final presented = config.oauthToken;
        config.oauthToken = '';
        unawaited(_invalidateStoredOAuth(e, presented));
      }
    }
    if (s == GwConnectionState.reconnecting) {
      _streaming = false;
      _statusLine = 'Connection lost — reconnecting…';
      _recovered = true;
    }
    if (s == GwConnectionState.open && _recovered) {
      // Came back after a reconnect: refresh the roster and keep the process
      // alive. Deliberately does NOT re-resume the active session — re-running
      // session.resume on every reconnect is what made the app snap back to a
      // stale conversation after backgrounding. The current conversation is
      // preserved (its live session id still exists on the gateway), and any
      // events missed while offline are re-delivered by the replay watermark.
      _recovered = false;
      unawaited(_reloadAfterReconnect());
    }
    if (s == GwConnectionState.closed) {
      // Manual teardown (user disconnect / dispose): drop the keep-alive.
      _streaming = false;
      _statusLine = '';
      _authError = null;
      unawaited(_fg.stop());
    } else if (s == GwConnectionState.error) {
      // Transient dial failure during a reconnect episode. Keep the process
      // alive so the backoff retry can recover the socket in the background;
      // the keep-alive foreground service must NOT be dropped here.
      _streaming = false;
    }
    if (s != GwConnectionState.open) {
      ++_turnRosterSeq;
      ++_backgroundRosterSeq;
      // A dropped socket detaches the runtime id on the gateway, so the id we
      // were handed is no longer evidence of a live session.
      _verifiedLiveSessionId = null;
    }
    if (s == GwConnectionState.open) {
      // Global sessions.changed frames have no replay watermark. If another
      // client committed while this socket was offline, force one read-only
      // history refresh when the connection recovers.
      if (_activeSessionId != null) _sessRefreshPending = true;
      _scheduleSessionRefresh();
      // A turn may have been running while the socket was down (another
      // client's turn, or this one's events replayed): reconcile the local
      // streaming flag against the authoritative status right away.
      _lastStatusPollAt = 0;
      unawaited(reconcileActiveTurnStatus());
    }
    // The poll belongs to an open socket. A reconnect episode must not leave a
    // periodic read firing at a transport that cannot answer: every attempt
    // counts as a failure and backs the cadence further out, so a socket that
    // never returns keeps a timer alive on the phone indefinitely. A socket that
    // did come back has to be allowed to start asking again while the evidence
    // still says work is running.
    _syncProcessPolling();
    _syncSubagentPolling();
    if (!_disposed) notifyListeners();
  }

  bool _recovered = false;

  Future<void> _reloadAfterReconnect() async {
    if (_client.state != GwConnectionState.open) return;
    // The socket is back: clear the reconnect banner. It was set on the
    // `reconnecting` transition and never cleared before, so a recovered
    // view could show "Connected" in the header and "Connection lost —
    // reconnecting…" at the bottom of the transcript at the same time.
    _statusLine = '';
    // The answered-once rule for transcript photos restarts here, exactly as it
    // does at connect(): a photo whose read failed while the line was down is
    // not a photo the host lost, and without this that failure stayed burned
    // for the rest of the connection.
    _resetImageHydration();
    // A dropped socket DETACHED every subscription it held. The replay read is
    // a cursor catch-up, not an attach, so without this resume the recovered
    // socket has no live events for the conversation on screen: no deltas, no
    // completion, no prompts. Silent, so the transcript does not flash a
    // loading state or move the reader.
    final stored = _activeStoredSessionId;
    if (stored != null && stored.isNotEmpty) {
      await resumeSession(stored, silent: true);
    }
    await loadSessions();
    // Keep the socket alive while the app is backgrounded.
    unawaited(_fg.start());
    if (!_disposed) notifyListeners();
  }

  /// The gateway DETACHES a session's runtime when a client's WebSocket
  /// disconnects and orphans/reaps it shortly after (server.py `_sess_nowait`
  /// documents the protocol: a stale runtime id gets 4001 "session not found"
  /// and "the client should session.resume the STORED id"). After a
  /// backgrounded phone reconnects, the store's `_activeSessionId` is
  /// typically exactly such a stale id — the transcript still shows the
  /// reloaded conversation, but every runtime-scoped RPC (prompt.submit,
  /// session.active_list, session.interrupt) is rejected until this recovery
  /// re-attaches it under a fresh runtime id.
  ///
  /// Silent on purpose: this is plumbing, not a user navigation — the
  /// transcript must not flash a reload spinner or re-jump. The resume's
  /// `pendingJumpToBottom` is consumed immediately (the view is already
  /// showing this conversation). Failures are swallowed.
  ///
  /// Throttled: a conversation whose stored session the gateway can no longer
  /// resume must not re-issue an RPC on every reconcile tick (`sessions.changed`
  /// fires ~2/s), so at most one automatic attempt is made per
  /// [_staleRecoveryCooldown].
  static const _staleRecoveryCooldown = Duration(seconds: 10);
  DateTime? _lastStaleRecoveryAt;
  bool _recoveringStale = false;

  bool _staleRecoveryDue() {
    if (_recoveringStale) return false;
    final last = _lastStaleRecoveryAt;
    if (last == null) return true;
    return DateTime.now().difference(last) >= _staleRecoveryCooldown;
  }

  /// Re-attach a stored conversation whose runtime id no longer resolves.
  /// Returns true when a live session was established (or a re-attach is
  /// already in flight and owns it), false when the attempt failed — callers
  /// that MUST have a live session (a model switch) treat false as "cannot
  /// target this conversation" rather than sending a request that the gateway
  /// will answer with a success envelope while applying nothing.
  Future<bool> _recoverStaleActiveSession(String storedId) async {
    if (storedId.isEmpty) return false;
    if (_client.state != GwConnectionState.open) return false;
    // A re-resume in flight (user or previous 4001) already owns the
    // transcript transition — a racing duplicate would clear it twice.
    if (_loadingSession || _recoveringStale || _disposed) return true;
    _recoveringStale = true;
    _lastStaleRecoveryAt = DateTime.now();
    try {
      // resumeSession reports whether it actually established a live session;
      // it handles its own failures, so its return value (not an exception) is
      // the signal a caller needs.
      final ok = await resumeSession(storedId, silent: true);
      _pendingJumpToBottom = false;
      return ok;
    } catch (_) {
      // Best-effort; the cooldown gates the next attempt.
      return false;
    } finally {
      _recoveringStale = false;
    }
  }

  /// Run a session-scoped request, recovering ONCE from a stale runtime id.
  ///
  /// The gateway answers 4001 ("session not found") when the runtime id in hand
  /// no longer resolves: the gateway restarted, or the session ended under us.
  /// Every transcript RPC already recovered from that, but the attach RPCs did
  /// not, so attaching a file failed with a bare session-not-found, and the
  /// SEND that followed then looked like the broken step.
  /// Whether the ACTIVE conversation still has a runtime session the gateway
  /// knows about.
  ///
  /// A stored session key is not liveness. After a WebSocket drop the gateway
  /// reaps the runtime id, and the transcript can still be on screen from
  /// history while the id it carries is dead. Anything deciding whether to
  /// re-attach must ask THIS, not whether the conversation looks open.
  /// Whether a switch to [id] must drop the transcript currently on screen.
  ///
  /// True only when a DIFFERENT conversation's messages are being displayed: a
  /// stale-runtime recovery resumes the same conversation and must keep them.
  /// This is what makes the loading state visible during a switch, instead of
  /// the old conversation sitting there until the new history lands.
  @visibleForTesting
  static bool shouldClearTranscriptOnSwitch(String? current, String id) =>
      current != id;

  /// Whether the conversation on screen is still the one a given send targeted.
  ///
  /// The stored key is the stable identity; a runtime id is only meaningful
  /// while the conversation has never been stored (a draft), where a switch
  /// necessarily produces a different runtime id. A recovery re-attaching the
  /// SAME stored conversation therefore still counts as the same target.
  bool _isSameSendTarget(String? stored, String? sid) =>
      _activeStoredSessionId == stored &&
      (stored != null || _activeSessionId == sid);

  bool get activeSessionIsLive =>
      _activeSessionId != null &&
      _activeSessionId!.isNotEmpty &&
      _activeSessionId == _verifiedLiveSessionId;

  Future<Map<String, dynamic>> _sessionRequest(
      String method, Map<String, dynamic> Function(String sid) build,
      {int timeoutMs = 120000, void Function()? onRecover}) async {
    final sid = await _ensureSession();
    if (sid == null || sid.isEmpty) {
      throw GatewayError('no live session to target');
    }
    try {
      return await _client.request(method, build(sid), timeoutMs);
    } on GatewayError catch (e) {
      // 4001 is overloaded, and the two meanings pull in opposite directions.
      // The sidecar answers 4001 "session not found" for a reaped runtime, which
      // is recoverable by re-resuming on the STORED id and retrying. The
      // canonical dispatcher answers 4001 invalid_params when our own payload
      // fails its closed contract — re-resuming fixes nothing and resending a
      // refused request risks running a write twice. Only the first gets the
      // recovery.
      if (e.code != 4001 || e.isParamRefusal) rethrow;
      final stored = _activeStoredSessionId;
      if (stored == null || stored.isEmpty) rethrow;
      if (!await _recoverStaleActiveSession(stored)) rethrow;
      final fresh = _activeSessionId;
      if (fresh == null || fresh.isEmpty) rethrow;
      // A re-resume bumps the caller's generation counters. Tell the caller to
      // re-baseline, otherwise a caller guarding on "did the lifecycle change
      // under me" discards a request that actually succeeded, which is the same
      // silent-failure shape this recovery exists to remove.
      onRecover?.call();
      return await _client.request(method, build(fresh), timeoutMs);
    }
  }

  // ── Attachment limits ──────────────────────────────────────────────
  // The gateway raises its websocket frame limit for attachments to 384 MiB
  // (`hermes_cli/web_server.py::_DESKTOP_ATTACHMENT_WS_MAX_BYTES`). A data URL
  // inflates the bytes by 4/3, so cap the FILE below that with room for the
  // JSON envelope: above it the frame is rejected and the socket closes, which
  // reads as "nothing happened".
  static const int maxAttachBytes = 256 * 1024 * 1024;

  /// Why the last attach failed, for the UI to show and then clear. Null when
  /// the last attach succeeded.
  String? _attachError;
  String? get attachError => _attachError;
  void clearAttachError() {
    if (_attachError == null) return;
    _attachError = null;
    _notify();
  }

  static String humanSize(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes bytes';
  }

  // ── Event wiring ───────────────────────────────────────────────────

  void _wireEvents() {
    _eventSub = _client.events.listen(_onEvent);
    _requestSub = _client.serverRequests.listen(_onServerRequest);
  }

  // ── Requests the gateway needs ANSWERED ────────────────────────────
  // Approvals, the sudo password and secret prompts arrive as server→client
  // request frames, not events, and the gateway blocks the agent until each is
  // answered. The app had no channel for them at all, so no approval dialog or
  // sudo prompt could ever appear and the turn sat until the gateway's own
  // timeout.
  //
  // VALUE prompts (sudo/secret/vault) QUEUE (issue #31 remainder). There is
  // one card on screen, so the head of the queue is what it shows; a second
  // prompt used to REPLACE the first unconditionally, and the replaced request
  // was never answered - its agent waited out the gateway timeout while the
  // user believed they had a card. Queue order is arrival order.
  final List<ServerRequest> _pendingValueRequests = [];
  StreamSubscription<ServerRequest>? _requestSub;

  /// True when this request id is already shown or queued. Guards against a
  /// duplicate re-arm: resume's `open_requests` and a reconnect's
  /// `session.events.since` replay can both deliver the same open request,
  /// and a duplicate card could never be answered (only the real request is
  /// on the gateway).
  bool _requestKnown(Object id) {
    final s = id.toString();
    if (_pendingCardRequestId == s) return true;
    for (final r in _pendingValueRequests) {
      if (r.id.toString() == s) return true;
    }
    return false;
  }

  /// The sudo/secret prompt waiting on the user, if any (queue head).
  ServerRequest? get pendingValueRequest =>
      _pendingValueRequests.isEmpty ? null : _pendingValueRequests.first;

  /// The whole unanswered value-prompt queue. The card shows the head; the
  /// UI counts the rest so a queued prompt is never invisible.
  List<ServerRequest> get pendingValueRequests =>
      List.unmodifiable(_pendingValueRequests);

  /// The server-request id of the approval/clarify card (the gateway's
  /// `srq-...` id, distinct from the card payload's `request_id`). The
  /// withdrawal event `request.cancel` names THIS id, so a cancel for another
  /// request cannot tear this card down.
  String? _pendingCardRequestId;

  /// The session's EFFECTIVE approval bypass, straight from the gateway.
  ///
  /// The gateway ORs three sources for this (the per-session flag that /yolo
  /// sets, the process-wide --yolo, and `approvals.mode: off`), so the session
  /// flag alone can read "off" while the gateway is auto-approving everything.
  /// Taken from session.info rather than tracked locally, because a guess here
  /// is worse than nothing: the whole point is knowing whether approvals are
  /// really being skipped.
  bool _yoloActive = false;
  bool get yoloActive => _yoloActive;

  /// Toggle the SESSION yolo flag through the gateway's verified config.set
  /// path, then trust the ANSWER (and its session.info echo, which the event
  /// handler already applies). Verify the TARGET, not the command echo: the
  /// gateway computes `yolo` from three sources (session flag, process flag,
  /// approvals.mode: off), so the reply value is the truth about whether
  /// approvals are actually being skipped.
  Future<void> _toggleSessionYolo(String sid, String arg) async {
    try {
      final res = await _client.request('config.set',
          {'key': 'yolo', 'session_id': sid, if (arg.isNotEmpty) 'value': arg});
      final value = (res['value'] ?? '').toString();
      if (value == '1' || value == '0') {
        final on = value == '1';
        if (on != _yoloActive) {
          _yoloActive = on;
          _notify();
        }
        if (!_notices.isClosed) {
          _notices.add(on
              ? 'YOLO is ON for this conversation — dangerous commands run '
                  'without asking.'
              : 'YOLO is OFF — dangerous commands will ask first.');
        }
      } else {
        // An answer with no verifiable value: re-read the flag from the next
        // session.info rather than guessing which way the toggle moved.
        _statusLine = 'YOLO state unconfirmed — waiting for the gateway to report it';
        _notify();
      }
    } catch (e) {
      _fail('Could not change YOLO: ${_shortError(e)}');
    }
  }

  void _onServerRequest(ServerRequest req) {
    if (_requestKnown(req.id)) return;
    switch (req.method) {
      case 'approval':
        {
          // An approval belongs to ONE conversation. The card is scoped to it:
          // showing another session's decision in whatever conversation happens
          // to be open would put a decision in front of the user for a
          // conversation they are not looking at. Anything else arrives as a
          // notification instead.
          // ALWAYS show the card. Suppressing a prompt the user cannot see leaves
          // the agent blocked, or withdrawn entirely ("the attached client cannot
          // answer approval requests"), and the request's session id is not
          // guaranteed to be in the same id space as ours. Showing one decision
          // beside the wrong conversation is a far smaller harm than a prompt
          // that never appears. (An earlier version scoped this by session id;
          // it is what silently hid these prompts.)
          _pendingRequest = GatewayEvent(
            type: 'approval.request',
            sessionId: req.sessionId,
            payload: req.params,
          );
          _pendingCardRequestId = req.id.toString();
          _statusLine = 'Waiting for your input…';
          final command = (req.params['command'] ?? '').toString();
          _pushNotification(
            title: 'Hermes needs approval',
            body: command.isEmpty
                ? 'A command is waiting for your decision.'
                : command,
            tag: 'approval-${req.requestId}',
            sessionId: _activeStoredSessionId,
          );
          _notify();
          return;
        }
      case 'sudo':
      case 'secret':
      case 'vault.unlock_prompt':
      case 'vault.save_login':
      case 'vault.code':
        _pendingValueRequests.add(req);
        // A password prompt the user never sees would hang the turn silently,
        // so it always raises a notification as well as the in-composer card.
        _pushNotification(
          title: req.method == 'sudo'
              ? 'Sudo password needed'
              : 'A value is needed',
          body:
              (req.params['prompt'] ?? req.params['command'] ?? '').toString(),
          tag: 'value-${req.id}',
          sessionId: req.sessionId == null || req.sessionId == _activeSessionId
              ? _activeStoredSessionId
              : '',
        );
        _notify();
        return;
      case 'clarify':
        // The clarify UI already exists and answers through the
        // `clarify.respond` RPC, which resolves the same queue entry; that
        // resolution withdraws this request. Re-shape it into the event the
        // existing UI consumes so a live clarify now shows up too.
        if (req.sessionId == null || req.sessionId == _activeSessionId) {
          _pendingCardRequestId = req.id.toString();
          _onEvent(GatewayEvent(
            type: 'clarify.request',
            sessionId: req.sessionId,
            payload: req.params,
          ));
        }
        return;
      default:
        // A prompt this client cannot serve. Two different honest answers, and
        // the difference matters:
        //
        //  * Window-owned verbs (`tui_gateway/server_requests.py`: the preview,
        //    the in-app terminal, the native window, the tour, the theme cards,
        //    the setup beat) belong to the RENDERER that shows the chat. A phone
        //    has none of those surfaces. Answering one with an empty value is a
        //    FABRICATED success - the agent reads `{'value': ''}` as "the
        //    preview buffer really is empty" or "`preview.act` clicked
        //    something", and then reasons or acts on a thing that never
        //    happened. Decline with NOT_SHOWN_CODE instead: the gateway keeps
        //    the request open for a Desktop window that does show the chat, and
        //    when every attached answering client has declined it resolves
        //    immediately with its own honest refusal (#119333).
        //  * Anything else (a verb newer than this build): answer at once with
        //    the gateway's own "renderer skipped" shape so the agent is never
        //    parked until the timeout.
        if (_windowOwnedVerbs.contains(req.method)) {
          _client.respondErrorToServerRequest(
              req.id,
              GatewayClient.notShownCode,
              'This client has no preview, terminal, window or theme surface.');
          return;
        }
        _client.respondToServerRequest(
            req.id, req.wantsValue ? {'value': ''} : {'answer': ''});
        return;
    }
  }

  /// Server->client requests this app can never serve, taken from the gateway's
  /// own registry (`tui_gateway/contracts/server_requests.py`): every entry the
  /// phone has no UI for. Deliberately NOT here: approval, clarify, sudo, secret
  /// and the three vault prompts, which this app answers.
  static const Set<String> _windowOwnedVerbs = {
    'setup_beat',
    'terminal.read',
    'preview.read',
    'preview.act',
    'window.read',
    'tour',
    'theme.apply',
    'theme.pick',
  };

  /// Answer a sudo or secret prompt. The value goes straight back to the
  /// gateway's waiting callback and is never stored or shown again. Queued:
  /// answering the head surfaces the next prompt in arrival order.
  ///
  /// [requestId] is the id the CARD was built for. A card's callback can be
  /// invoked after its queue entry was withdrawn (cancel lands between the
  /// user pressing Send and the widget rebuilding), and blindly dequeuing the
  /// head would then send this card's secret to the NEXT request (round-56
  /// review finding 2). A submission naming a request the store no longer
  /// holds is stale and is dropped.
  void respondValue(String value, {required String requestId}) {
    final idx =
        _pendingValueRequests.indexWhere((r) => r.id.toString() == requestId);
    if (idx < 0) return; // Stale card (cancelled/expired/answered elsewhere).
    final req = _pendingValueRequests.removeAt(idx);
    _client.respondToServerRequest(req.id, {'value': value});
    _notify();
  }

  /// Withdraw the card the gateway named. `request.cancel` is the gateway's
  /// ONLY withdrawal event for server requests: a deadline, an interrupt, or
  /// a resolution from another surface (desktop, /approve on Telegram) fires
  /// `_emit_cancel` (tui_gateway/server_requests.py) with the request's id.
  /// (Verified: `approval.respond`/`clarify.respond` are RPCs the CLIENT sends,
  /// never events the gateway emits - the old event branches here were dead
  /// code, and ignoring the real event left cards on screen after their agent
  /// had already moved on, or parked forever on a request that no longer
  /// exists.)
  void _onRequestCancel(String canceledId) {
    if (canceledId.isEmpty) return;
    var changed = false;
    for (var i = 0; i < _pendingValueRequests.length; i++) {
      if (_pendingValueRequests[i].id.toString() == canceledId) {
        _pendingValueRequests.removeAt(i);
        changed = true;
        break;
      }
    }
    if (_pendingRequest != null &&
        _pendingCardRequestId != null &&
        _pendingCardRequestId == canceledId) {
      _pendingRequest = null;
      _pendingCardRequestId = null;
      _clarifyAnswers.clear();
      changed = true;
    }
    if (changed && !_disposed) notifyListeners();
  }

  void _onEvent(GatewayEvent ev) {
    // Only events for the active session drive the transcript; session
    // roster events are global.
    final sid = ev.sessionId;
    final isActive = !_loadingSession && sid != null && sid == _activeSessionId;

    switch (ev.type) {
      case 'message.start':
        if (isActive) {
          // A segment opening on a conversation that was not streaming is a
          // new turn: roll the live-reasoning counters so the diagnostics
          // describe the turn the user is watching. A send of our own set
          // `_streaming` optimistically at submit, so the pending marker is
          // what lets a fresh turn roll at its real boundary — rolling at
          // submit time instead zeroes a RUNNING turn's numbers every time the
          // user queues a mid-turn message.
          if (_reasoningTurnRollPending || !_streaming) {
            _beginReasoningTurnCounters();
            _reasoningTurnRollPending = false;
          }
          _ensureAssistantTail();
          _streaming = true;
          // A background watcher announces nothing when it begins, so a live
          // turn is worth a slow re-ask even before any process row exists.
          _syncProcessPolling();
          // Same discovery rule for the child roster, with one extra condition:
          // if this conversation's opening read never landed, there is nothing
          // on screen AND nothing scheduled to find the children (the poll is
          // cancelled when no row is running and no answer was ever had). One
          // re-ask per turn boundary, coalesced by the read itself.
          if (_subagentHostTotal == null &&
              _subagents.isEmpty &&
              !_subagentListUnsupported) {
            unawaited(refreshSessionSubagents());
          }
        }
        break;
      case 'message.delta':
        if (isActive) {
          _ensureAssistantTail().appendText(ev.text);
        }
        break;
      case 'message.interim':
        if (isActive) {
          final m = _ensureAssistantTail();
          final authoritative = ev.text;
          // The interim event carries the authoritative text for the sealed
          // segment. already_streamed=true means the deltas already painted it,
          // so this is a REPLACE of that segment: `setText` targets the last
          // TEXT part even when a `tool.start` for the action it introduced
          // landed in between (appending there printed the sentence twice, once
          // on each side of the tool block). already_streamed=false means the
          // segment was never streamed, so it has to be added. Either way the
          // thinking → tool → text ORDER in m.parts is preserved, so a sealed
          // "thought / action / commentary" round renders in the order it
          // actually happened (round 14 ordering fix).
          // The gateway TELLS the client whether this segment was already
          // streamed (`already_streamed`, required on `message.interim`), so
          // trust the flag rather than a text heuristic. The old `endsWith`
          // guess was wrong in both directions: a repeat of a sentence that
          // lives in an EARLIER part of the same row appended it a second time,
          // and a legitimately unstreamed segment whose tail happened to match
          // was skipped. Only a gateway that omits the flag falls back to the
          // heuristic, and it keeps the 2026-09-16 fix (never print the same
          // sentence on both sides of a tool block).
          final flag = ev.payload.containsKey('already_streamed')
              ? ev.payload['already_streamed']
              : null;
          if (authoritative.isNotEmpty) {
            if (flag == true) {
              m.setText(authoritative);
            } else if (flag == false) {
              if (!m.text.contains(authoritative)) m.appendText(authoritative);
            } else if (!m.text.endsWith(authoritative)) {
              m.appendText(authoritative);
            }
          }
          m.pending = false;
        }
        break;
      case 'message.complete':
        if (isActive) {
          // The turn payload carries the authoritative usage, including the
          // current context occupancy when the engine reports one.
          final nextContext = _usageFrom(ev.payload);
          if (nextContext != _context) {
            _context = nextContext;
          }
          final m = _messages.isEmpty ? null : _messages.last;
          if (m != null && m.role == 'assistant') {
            if (ev.text.isNotEmpty) m.setText(ev.text);
            m.pending = false;
          }
          _finishTurn();
        }
        break;
      case 'thinking.delta':
        // A LEGACY sidecar's thinking channel carried the model's reasoning.
        // On a canonical gateway it is the classic CLI's spinner line
        // (`thinking_callback`: "<kaomoji> pondering..." , and "" to clear),
        // so appending it would litter the trace with status words; the real
        // stream arrives as `reasoning.delta`.
        if (isActive && !_canonical) {
          final m = _ensureAssistantTail();
          m.appendReasoning(ev.text);
          m.effectiveReasoning = _showReasoning ? m.reasoning : '';
        }
        break;
      case 'reasoning.delta':
      case 'reasoning.available':
        // `reasoning.available` is the whole block for providers that do not
        // stream thinking (`tool_progress._progress_reasoning`): without it
        // their reasoning is invisible even though the display toggle is on.
        // It is also what a NON-streaming turn leaves behind, so the two are
        // counted separately: deltas arriving live is the healthy case, and
        // only an `available` block arriving at the end is the symptom.
        if (isActive) {
          if (ev.type == 'reasoning.delta') _noteReasoningDelta(ev);
          final m = _ensureAssistantTail();
          m.appendReasoning(ev.text);
          m.effectiveReasoning = _showReasoning ? m.reasoning : '';
        }
        break;
      case 'status.update':
        if (isActive) {
          final kind = (ev.payload['kind'] ?? '').toString();
          // Context compaction rewrites this session's history, so a
          // `session.history` read taken while it runs can come back short or
          // empty. Track it and defer transcript pulls until it reports done.
          if (kind == 'compacting' || kind == 'compressing') {
            _compacting = true;
            _sessRefreshPending = true;
            if (kind == 'compressing') {
              // The gateway streams this only when 4+ messages are being
              // rewritten. If the user's request already announced the start,
              // the flag makes this a no-op instead of a second toast.
              _announceCompressionStart(detail: ev.text);
            }
          } else if (kind == 'compacted' || kind == 'compressed') {
            _compacting = false;
            _compressing = false;
            _sessRefreshPending = true;
            _scheduleSessionRefresh();
          }
          // Only MEANINGFUL kinds keep a status line: the agent also relays
          // internal narration ("Session is free; loading the latest
          // transcript…") that the desktop never surfaces.
          if (_meaningfulStatusKinds.contains(kind)) {
            _statusLine = ev.text.isNotEmpty ? ev.text : ev.name;
          }
          // A process completion/kill push is a hint that the host's registry
          // changed. Re-read the authoritative process.list so removal-on-omit
          // drops a row the host no longer lists; the push alone only paints a
          // status line and would leave a phantom row standing.
          if (kind == 'process') {
            unawaited(refreshSessionProcesses());
          }
        }
        break;
      case 'session.control.update':
        // The gateway publishes EVERY goal mutation here and serializes a
        // cleared goal as goal:null. A goal clear writes state_meta, not the
        // sessions table, so sessions.changed never fires for it: this event
        // is the only signal an idle conversation's goal bar gets.
        if (isActive) {
          final control = ev.payload['control'];
          if (control is Map) _applyControlGoal(control);
        }
        break;
      case 'tool.start':
      case 'tool.generating':
        if (isActive) {
          final m = _ensureAssistantTail();
          final t = ToolActivity.fromEvent(ev.payload);
          if (ev.type == 'tool.generating') t.state = ToolState.generated;
          // Deduplicate by tool_id GLOBALLY across the transcript, not just
          // the current message: a re-emitted event (reconnect replay) or a
          // late `tool.generating` for an EARLIER segment's tool must not
          // mint a duplicate chip in the newest segment. If the tool already
          // exists anywhere, drop the re-emit.
          final tid = t.toolId;
          if (tid != null && tid.isNotEmpty && _findToolGlobal(tid) != null) {
            break;
          }
          m.addTool(t);
        }
        break;
      case 'tool.progress':
        if (isActive) {
          final p = ev.text;
          if (p.isNotEmpty) {
            // Locate the tool GLOBALLY by tool_id (not just in the newest
            // message): a progress line can arrive after a `message.interim`
            // has sealed the segment the tool belongs to, so the owner may be
            // an earlier assistant message. A no-id progress falls back to the
            // newest message's last tool.
            final tid = ev.payload['tool_id'] as String?;
            ToolActivity? t;
            if (tid != null && tid.isNotEmpty) {
              t = _findToolGlobal(tid);
            } else {
              final m = _messages.isEmpty ? null : _messages.last;
              t = (m != null && m.tools.isNotEmpty) ? m.tools.last : null;
            }
            if (t != null) t.preview = p;
          }
        }
        break;
      case 'tool.complete':
        if (isActive) {
          // Locate the tool GLOBALLY by tool_id. This is the root cause of the
          // "stuck gray box": a `tool.complete` arriving after a later segment
          // was appended used to search only `_messages.last`, miss the
          // tool, and leave that chip in `running` forever. Searching the whole
          // transcript guarantees the owning (possibly sealed) segment's chip
          // is flipped to done/error.
          final tid = ev.payload['tool_id'] as String?;
          ToolActivity? t;
          if (tid != null && tid.isNotEmpty) {
            t = _findToolGlobal(tid);
          } else {
            final m = _messages.isEmpty ? null : _messages.last;
            t = (m != null && m.tools.isNotEmpty) ? m.tools.last : null;
          }
          if (t != null) {
            // Backend sends error as a string message, not boolean.
            t.state = (ev.payload['error'] != null)
                ? ToolState.error
                : ToolState.done;
            final summary = ev.payload['summary'] as String?;
            if (summary != null) t.summary = summary;
            // A tool that produced or downloaded a picture names it in the
            // result, and the result is what the gateway sends a client. Only
            // fetchable sources are kept, so the row never promises an image
            // this device cannot load.
            final resultImages = fetchableImageSources(ev.payload['result']);
            if (resultImages.isNotEmpty) t.images = resultImages;
            // A tool that produced or downloaded a picture names it in the
            // result, and the result is what the gateway sends a client. Only
            // fetchable sources are kept, so the row never promises an image
            // this device cannot load.
          }
        }
        break;
      case 'todo.updated':
        // The gateway's whole task-list snapshot. It is NOT part of the
        // transcript, so the conversation window is the only honest home.
        if (isActive) _applyTodoSnapshot(ev.payload);
        break;
      case 'subagent.spawn_requested':
      case 'subagent.start':
      case 'subagent.tool':
      case 'subagent.thinking':
      case 'subagent.complete':
        // A delegated child's lifecycle, relayed onto THIS session's sid.
        if (isActive) _applySubagentEvent(ev);
        break;
      case 'agent.terminal.output':
      case 'terminal.close':
        // An agent-owned background process spoke / closed.
        if (isActive) _applyBackgroundEvent(ev);
        break;
      case 'clarify.request':
      case 'approval.request':
        if (sid == null || sid == _activeSessionId) {
          _pendingRequest = ev;
          _statusLine = 'Waiting for your input…';
          _pushNotification(
            title: 'Hermes needs input',
            body: _requestSummary(ev),
            tag: 'req-${ev.seq ?? _activeSessionId}',
          );
        }
        break;
      case 'clarify.expire':
      case 'approval.expire':
      case 'clarify.settled':
      case 'approval.settled':
        // The gateway retired the request: its deadline passed, another
        // client answered it, or the turn settled past it. A canonical gateway
        // publishes `*.settled` (`gateway/session_pending_controls.py`); the
        // legacy expire events remain for a sidecar. Without both, a card
        // answered elsewhere stays on screen and its reply is refused as
        // stale_generation.
        {
          // `prompt_id` on a canonical gateway, `request_id` on a sidecar: read
          // whichever the prompt was published with, or the retirement never
          // matches and the card is unanswerable AND unclosable.
          final expiring = ev.promptId;
          final current = _pendingRequest?.promptId ?? '';
          final sameSid = sid == null || sid == _activeSessionId;
          if (expiring.isNotEmpty && current.isNotEmpty) {
            if (expiring == current) {
              _pendingRequest = null;
              _pendingCardRequestId = null;
              _clarifyAnswers.clear();
            }
          } else if (sameSid) {
            _pendingRequest = null;
            _pendingCardRequestId = null;
            _clarifyAnswers.clear();
          }
        }
        break;
      case 'approval.cancelled':
        // A canonical gateway withdraws a parked prompt this way
        // (`tui_gateway/session_lifecycle.py` broadcasts
        // `{request_ids, cancelled_count, reason}` — the ids ARE the prompts'
        // `prompt_id`s). A cancel naming a different prompt must leave this
        // card alone; one naming no prompt at all means this session's went.
        {
          final raw = ev.payload['request_ids'];
          final ids = raw is List
              ? raw.map((e) => e.toString()).toSet()
              : const <String>{};
          final current = _pendingRequest?.promptId ?? '';
          final sameSid = sid == null || sid == _activeSessionId;
          final matches = ids.isEmpty
              ? sameSid
              : (current.isNotEmpty && ids.contains(current));
          if (matches && _pendingRequest != null) {
            _pendingRequest = null;
            _pendingCardRequestId = null;
            _clarifyAnswers.clear();
            if (_statusLine == 'Waiting for your input…') _statusLine = '';
          }
        }
        break;
      case 'request.cancel':
        // The gateway's ONLY withdrawal event for a server request (verified
        // in tui_gateway/server_requests.py `_emit_cancel`: a timeout, an
        // interrupt, or a resolution from another surface). Matched by the
        // server-request id, never blindly: a cancel naming another request
        // must leave this card alone.
        _onRequestCancel((ev.payload['id'] ?? '').toString());
        break;
      case 'session.info':
      case 'session.usage':
        // The authority republishes the admission list on every admit, cancel
        // and resolve, so this is how a discard made on Desktop (or by another
        // phone) un-blocks the card here without a reload. A frame with no
        // `pending` key (a model pick, a policy refresh) says nothing about it.
        if (sid == _activeSessionId) _notePending(ev.payload);
        if (sid == _activeSessionId) {
          final nextContext = _usageFrom(ev.payload);
          if (nextContext != _context) {
            _context = nextContext;
          }
          final model = ev.payload['model'] as String?;
          if (model != null && model.isNotEmpty) {
            setLiveModel(model,
                provider: ev.payload['provider'] is String
                    ? ev.payload['provider'] as String
                    : null);
          }
          // The session's effective reasoning effort echoes back on every
          // session.info (and after any config.set reasoning): keep the
          // header menu's Thinking state live.
          final effort = ev.payload['reasoning_effort'];
          if (effort is String) {
            if (effort != _reasoningEffort) {
              _reasoningEffort = effort;
              _notify();
            }
          }
          // Whether approvals are actually being skipped for this session. The
          // gateway computes it from all three sources, so /yolo typing success
          // is not the same question as /yolo being in effect.
          final yolo = ev.payload['yolo'];
          if (yolo is bool && yolo != _yoloActive) {
            _yoloActive = yolo;
            _notify();
          }
        }
        break;
      case 'sessions.changed':
        // Global broadcast: the gateway fires this for EVERY connected
        // client whenever the session DB moves — including turns driven by
        // other clients (desktop, dashboard, CLI), which never push their
        // message.delta events to this socket. This is the only signal the
        // app gets that another client touched a conversation, so debounce
        // and re-pull the active transcript. Our own streaming turn is
        // skipped: its deltas already arrive live, and a mid-stream
        // re-hydrate would clobber the optimistic bubble.
        _onSessionsChanged();
        break;
      case 'notification.show':
        // Global (no session id): host-level facts the transcript never
        // carries. `gateway/plugin_messages.py` re-publishes the same key on an
        // edit, so this must REPLACE by key rather than stack.
        {
          final text = (ev.payload['text'] ?? ev.text).toString().trim();
          if (text.isNotEmpty) {
            final ttl = ev.payload['ttl_ms'];
            _showNotice(GatewayNotice(
              key: (ev.payload['key'] ?? ev.payload['id'] ?? 'notice')
                  .toString(),
              text: text,
              level: (ev.payload['level'] ?? 'info').toString(),
              kind: (ev.payload['kind'] ?? 'sticky').toString(),
              ttlMs: ttl is num ? ttl.toInt() : null,
              detail: (ev.payload['detail'] ?? '').toString(),
            ));
          }
        }
        break;
      case 'notification.clear':
        _clearNotice((ev.payload['key'] ?? '').toString());
        break;
      case 'session.reclaimed':
        // `session_lifecycle._announce_session_reclaimed`: the backend dropped
        // the LIVE session out from under its clients (idle_timeout /
        // lru_evict / ws_orphan_reap). The stored conversation survives; the
        // runtime id does not. Same rule as a dropped socket: an id the gateway
        // has detached is no longer evidence of a live session, so the next
        // send must take the resume/re-create path instead of naming a corpse.
        {
          final reclaimed = (ev.payload['session_id'] ?? '').toString();
          final stored = (ev.payload['stored_session_id'] ?? '').toString();
          final reason = (ev.payload['reason'] ?? '').toString();
          final mine = (sid != null && sid == _activeSessionId) ||
              (reclaimed.isNotEmpty && reclaimed == _activeSessionId) ||
              (stored.isNotEmpty && stored == _activeStoredSessionId);
          if (mine) {
            _verifiedLiveSessionId = null;
            _noticeOnScreenKey = null;
            // `_fail` is the user-facing path (status state + a SnackBar): a
            // conversation that stops responding because the backend reclaimed
            // it must not look like the phone froze.
            _fail('The gateway released this session'
                '${reason.isEmpty ? '' : ' ($reason)'}; it resumes when you '
                'send again.');
            unawaited(loadSessions());
          }
        }
        break;
      case 'billing.step_up.verification':
        // A billing scope step-up parks until a human opens the device-flow
        // URL. The URL and code arrive ONLY here (the RPC's stdout is the TUI's
        // pipe), so ignoring this event means a silently stuck request.
        {
          final url = (ev.payload['verification_url'] ?? '').toString().trim();
          final code = (ev.payload['user_code'] ?? '').toString().trim();
          if (url.isNotEmpty || code.isNotEmpty) {
            _billingStepUp =
                BillingStepUp(userCode: code, verificationUrl: url);
            _showNotice(GatewayNotice(
              key: 'billing-step-up',
              text: 'Billing sign-in: enter $code at $url',
              level: 'warn',
              kind: 'sticky',
              detail: 'Open $url and enter code $code to continue.',
            ));
          }
        }
        break;
      case 'background.complete':
      case 'btw.complete':
        // `gateway/session_tui_side.py`: a /background or /btw side agent's
        // answer reaches clients ONLY as this event — it never becomes session
        // history. Faking a transcript row is worse than not doing it: the next
        // history pull would delete it and it would read as a phantom message
        // that came and went. The honest surface is a notice plus a push.
        {
          // The NOTICE is per-answer and belongs to whichever conversation
          // asked, so it is not gated. The PANEL row is, like every other
          // activity write: an ungated row lands in whatever conversation the
          // user happens to be looking at, and `_applyBackgroundEvent`
          // notifies on its own, bypassing the gate at the end of `_onEvent`.
          if (isActive) _applyBackgroundEvent(ev);
          final text = (ev.payload['text'] ?? ev.text).toString().trim();
          final task = (ev.payload['task_id'] ?? '').toString();
          if (text.isNotEmpty) {
            final question = (ev.payload['question'] ?? '').toString();
            _showNotice(GatewayNotice(
              key: 'side-${task.isEmpty ? ev.type : task}',
              text: text.split('\n').first,
              level: 'info',
              kind: 'sticky',
              detail: question.trim().isEmpty
                  ? text
                  : '? ${question.trim()}\n$text',
            ));
            _pushNotification(
              title: ev.type == 'btw.complete'
                  ? 'Side question answered'
                  : 'Background task finished',
              body: text,
              tag: 'side-${task.isEmpty ? ev.type : task}',
              sessionId: sid ?? _activeSessionId,
            );
          }
        }
        break;
      case 'error':
        if (isActive) {
          final m = _ensureAssistantTail();
          m.error = ev.text;
          _finishTurn();
        }
        break;
      case 'voice.transcript':
        // Gateway-side VAD push-to-talk finished a capture. Auto-send the
        // transcript into the active session (desktop voice parity). Stop
        // phrases and no-speech limits are control signals, not prompts.
        {
          final stop = ev.payload['stop_phrase'] == true;
          final noSpeech = ev.payload['no_speech_limit'] == true;
          final text = ev.text;
          if (!stop &&
              !noSpeech &&
              text.trim().isNotEmpty &&
              _client.state == GwConnectionState.open) {
            _voiceOn = false;
            unawaited(send(text));
          }
        }
        break;
      default:
        break;
    }
    // Deferred only for the per-character content kinds while the reader is away
    // from the newest end (see _deferContentUpdate). The model is already
    // updated; setReaderAway(false) paints it when they come back.
    if (isActive && !_deferContentUpdate(ev)) notifyListeners();
  }

  /// True while the transcript is scrolled AWAY from the newest end. Owned by
  /// the view (the follow latch's owner), read here to decide whether a
  /// per-character content delta needs to reach the UI at all.
  ///
  /// Why defer: re-laying out the transcript for every streamed character is
  /// what drags the content under a reader's eyes. Each delta grows the newest
  /// end, the layout shifts, and the read-hold's post-layout compensation then
  /// moves it back - two phases per character, which reads as an up/down jitter
  /// on top of the drift. A reader who is away from the newest end does not need
  /// those characters painted anyway: they are off the bottom of the viewport.
  /// Clearing the flag notifies ONCE, rendering everything that accumulated.
  bool _readerAway = false;
  bool get readerAway => _readerAway;

  void setReaderAway(bool away) {
    if (away == _readerAway) return;
    _readerAway = away;
    // Coming back: paint the backlog this deferral accumulated.
    if (!away && !_disposed) notifyListeners();
  }

  /// Kinds that arrive once PER CHARACTER (or per progress tick) while a turn
  /// streams. Only these are deferred; everything structural - a new message, a
  /// tool starting, a plan update, the turn ending - still repaints immediately,
  /// so a reader is never left staring at a frozen transcript.
  static const Set<String> _perCharacterKinds = {
    'message.delta',
    'thinking.delta',
    'reasoning.delta',
    'tool.progress',
  };

  bool _deferContentUpdate(GatewayEvent ev) =>
      _readerAway && _streaming && _perCharacterKinds.contains(ev.type);

  GatewayEvent? _pendingRequest;
  GatewayEvent? get pendingRequest => _pendingRequest;
  @visibleForTesting
  set pendingRequest(GatewayEvent? value) {
    _pendingRequest = value;
    if (!_disposed) notifyListeners();
  }

  // ── Cross-client sync (sessions.changed) ──────────────────────────

  /// Debounce timer for `sessions.changed` refreshes. The gateway broadcasts
  /// this event to every connected client whenever the session DB moves —
  /// including turns driven by other clients (desktop, CLI, dashboard).
  Timer? _sessRefreshTimer;
  bool _sessRefreshPending = false;
  bool _sessRefreshInFlight = false;

  void _onSessionsChanged() {
    // Always refresh the roster so new titles/activity show up in the
    // Sessions sheet — that's cheap and unconditional.
    unawaited(loadSessions());

    // Also refresh the authoritative live statuses: the gateway fired this
    // because a session moved (a turn started/finished, possibly on ANOTHER
    // client). The reconcile refreshes the per-session dots and, if a turn is
    // in flight, arms the watchdog. The 1.5s throttle inside the reconcile
    // keeps this cheap even during a burst of DB writes.
    unawaited(reconcileActiveTurnStatus());

    // A turn may have ended (possibly on ANOTHER client): re-read the active
    // session's goal so the persistent bar tracks set/park/pause/done/clear.
    unawaited(refreshGoal());
    // Only worth a process poll if this conversation has process rows to keep
    // current; `sessions.changed` fires on every session write in the host.
    if (_background.values.any((e) => e.kind == 'process')) {
      unawaited(refreshSessionProcesses());
    }
    // Children are the other per-conversation state a broadcast can change: a
    // delegated branch can finish on another client, and its terminal frame went
    // to that client's transport. Asked independently of the process rows, which
    // have nothing to do with the roster.
    if (_subagents.isNotEmpty) unawaited(refreshSessionSubagents());

    // Never discard a signal merely because this client is temporarily busy.
    // _finishTurn() and resumeSession's finally block retry the pending pull.
    _sessRefreshPending = true;
    _scheduleSessionRefresh();
  }

  void _scheduleSessionRefresh() {
    if (!_sessRefreshPending || _sessRefreshInFlight) return;
    if (_activeSessionId == null || _streaming || _loadingSession) return;
    if (_client.state != GwConnectionState.open) return;

    _sessRefreshTimer?.cancel();
    _sessRefreshTimer = Timer(const Duration(milliseconds: 750), () {
      unawaited(_refreshActiveFromHistory());
    });
  }

  /// Pull the latest transcript for the active session via the read-only
  /// `session.history` RPC. Pulls are serialized so an older response can
  /// never land after a newer one and roll the transcript backward.
  Future<void> _refreshActiveFromHistory() async {
    final sid = _activeSessionId;
    if (sid == null || _streaming || _loadingSession) return;
    if (_client.state != GwConnectionState.open || _sessRefreshInFlight) return;
    if (_compacting) {
      // The durable transcript is mid-rewrite; a read now can observe a
      // half-applied state and blank the view. Wait for `compacted`, which
      // arms the pending pull again.
      _sessRefreshPending = true;
      return;
    }

    _sessRefreshPending = false;
    _sessRefreshInFlight = true;
    final gen = _selection; // guard against a mid-flight session switch
    try {
      final res = await _client.request('session.history', {'session_id': sid});
      if (_disposed || gen != _selection || _activeSessionId != sid) return;
      if (_streaming || _loadingSession) {
        _sessRefreshPending = true;
        return;
      }

      final msgs = res['messages'];
      if (msgs is! List) return;

      final fresh = <ChatMessage>[];
      for (final m in msgs) {
        if (m is! Map) continue;
        final role = (m['role'] ?? '') as String;
        if (role != 'user' && role != 'assistant') continue;
        var content = ChatStore._rowText(m);
        // A reasoning-only assistant row (kept by the gateway so "Thinking…"
        // survives a reload) has no text but must not be dropped.
        final reasoning = role == 'assistant'
            ? (m['reasoning'] ?? m['reasoning_content'])?.toString() ?? ''
            : '';
        // User rows carry their attachments as `@image:`/`@file:` tokens in
        // the persisted text (#33): carry them onto the message as data and
        // keep the tokens out of the display text.
        var refs = const <String>[];
        if (role == 'user') {
          final extracted = ChatMessage.extractAttachmentRefs(content);
          content = extracted.text;
          refs = extracted.refs;
        }
        // Authoring time (Unix seconds) — drives the transcript's time-category
        // section breaks. Accept the gateway's `timestamp` or a `ts` alias.
        final tsRaw = m['timestamp'] ?? m['ts'];
        final time = tsRaw is num && tsRaw > 0
            ? DateTime.fromMillisecondsSinceEpoch((tsRaw * 1000).round())
            : null;
        // A caption-less image row persists as ONLY ref lines; it would look
        // empty after extraction but dropping it would erase the attachment.
        if (content.isEmpty && reasoning.isEmpty && refs.isEmpty) continue;
        final msg = ChatMessage(
            role: role,
            text: content,
            reasoning: reasoning,
            time: time,
            attachments: refs);
        // Respect the trace VISIBILITY gate on rehydrate: the raw trace
        // stays in reasoning (re-show restores it), but a hydrated row must
        // not resurrect a hidden trace (effectiveReasoning defaults to the
        // raw text from the constructor).
        msg.effectiveReasoning = _showReasoning ? reasoning : '';
        fresh.add(msg);
      }

      if (_sameTranscript(fresh, _messages)) return;
      _mergeTextTranscript(fresh);
      notifyListeners();
      // Rows this pull added may name photos the picker never handed this
      // process. Same hydration as the resume path.
      unawaited(refreshTranscriptImages());
    } catch (_) {
      // Best-effort. A later sessions.changed signal retries; do not create a
      // self-sustaining polling loop after one failed read.
    } finally {
      _sessRefreshInFlight = false;
      _scheduleSessionRefresh();
    }
  }

  /// The body text of one `session.history` / `session.resume` row.
  ///
  /// The same transcript travels in two wire shapes. `session.history` is the
  /// display projection (`tui_gateway/session_history.py::_history_to_messages`)
  /// and names the body `text`. The canonical `session.resume`
  /// (`gateway/session_controls.py::resume` → `local_history` →
  /// `ConversationMessage.as_openai_message`) names it `content`, like an OpenAI
  /// message, and carries NO `text` key at all (measured on the live gateway
  /// 2026-12-01: 60/60 rows `content`, 0/60 `text`).
  ///
  /// Reading one key only hydrated every resume row empty. An assistant row
  /// without reasoning was dropped outright, so a conversation opened without
  /// its questions and showed only the thinking traces. Accept either key, and
  /// the structured-parts form a native-vision row uses.
  static String _rowText(Map m) {
    final text = m['text'];
    if (text is String && text.trim().isNotEmpty) return text;
    final content = m['content'];
    if (content is String && content.isNotEmpty) return content;
    if (content is List) {
      final parts = <String>[];
      for (final part in content) {
        if (part is String) {
          parts.add(part);
        } else if (part is Map) {
          final piece = part['text'] ?? part['content'];
          if (piece is String && piece.isNotEmpty) parts.add(piece);
        }
      }
      if (parts.isNotEmpty) return parts.join('\n');
    }
    return text is String ? text : '';
  }

  /// Preserve existing message objects (tool chips, reasoning, pending/error
  /// UI state) whenever the durable history only updates text or appends rows.
  /// Replace only the suffix whose role sequence genuinely diverged.
  ///
  /// An EMPTY [fresh] list when a transcript is already on screen is never a
  /// real "the conversation is now empty" — `session.history` reports no rows
  /// while a live record's display history is still hydrating, and a session
  /// row may not exist yet for a fresh draft. Merging that empty read used to
  /// `removeRange(0, length)` the whole transcript and leave the view BLANK.
  /// Treat it as a transient read and keep what the reader is looking at.
  void _mergeTextTranscript(List<ChatMessage> fresh) {
    if (fresh.isEmpty && _messages.isNotEmpty) return;
    if (fresh.length == _messages.length) {
      var sameRoles = true;
      for (var i = 0; i < fresh.length; i++) {
        if (fresh[i].role != _messages[i].role) {
          sameRoles = false;
          break;
        }
      }
      if (sameRoles) {
        for (var i = 0; i < fresh.length; i++) {
          final incoming = fresh[i].text;
          // A durable read that carries NO text for a position is not evidence
          // that the reply disappeared. The gateway splits one turn into one row
          // PER SEGMENT and every segment that ended in a tool call persists with
          // an empty text and its reasoning only (`finish_reason='tool_calls'`,
          // verified in the gateway's own rows: `content` is '' there), so an
          // empty fresh text routinely lines up with a live row that legitimately
          // holds prose. Erasing on position alone is how a conversation ends up
          // showing only thinking traces: the answer is overwritten by the
          // segment row that sits above it. Keep the prose the reader can see and
          // let a genuine divergence (different length or roles) take the
          // replacement path below, which is the authoritative rewrite.
          if (!(incoming.isEmpty && _messages[i].text.isNotEmpty)) {
            _messages[i].setTextParts([incoming]);
          }
          // The durable read is the authority on attachments: a retained row
          // whose refs changed (an image ref the hydrator newly extracted, or
          // one history dropped) must carry the fresh refs, or the bubble
          // keeps rendering a stale/no-attachment row (#33, review finding 1).
          _messages[i].setAttachments(fresh[i].attachments);
        }
        return;
      }
    }

    var prefix = 0;
    while (prefix < fresh.length &&
        prefix < _messages.length &&
        fresh[prefix].role == _messages[prefix].role &&
        (fresh[prefix].text == _messages[prefix].text ||
            // The same position, and the durable row simply has no prose for
            // it: keep the row the reader is looking at instead of replacing it
            // with a thinking-only segment. A persisted row never goes from
            // text to no-text — hiding drops the row, a withheld prompt carries
            // marker text — so an empty durable text is a LAG, not a withdrawal.
            // While a turn is live the stream is ahead of the durable rows by one
            // segment, and replacing here is what leaves a busy conversation
            // showing only thinking traces.
            (fresh[prefix].text.isEmpty &&
                _messages[prefix].text.isNotEmpty)) &&
        _sameRefs(fresh[prefix].attachments, _messages[prefix].attachments)) {
      if (fresh[prefix].text.isEmpty && _messages[prefix].text.isNotEmpty) {
        // Still take the durable read's authority on attachment refs (#33) while
        // keeping the prose.
        _messages[prefix].setAttachments(fresh[prefix].attachments);
      }
      prefix++;
    }
    final appendedOnly = prefix >= _messages.length;
    _messages.removeRange(prefix, _messages.length);
    _messages.addAll(fresh.skip(prefix));
    if (appendedOnly) {
      // A PURE APPEND preserves every existing row's identity: the new rows are
      // all below the newest end, so the reader's rows are untouched and the
      // view's anchor still names the same message. It is growth, not a
      // replacement, so the epoch must NOT move: bumping it made the view
      // treat the append as a replaced transcript and drop the measurement
      // that keeps the reader's place.
      return;
    }
    // The list under the reader has changed shape, so any pixel measurement the
    // view holds for a row past the preserved prefix no longer describes this
    // transcript.
    _transcriptEpoch++;
  }

  static bool _sameTranscript(List<ChatMessage> a, List<ChatMessage> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].role != b[i].role ||
          a[i].text != b[i].text ||
          !_sameRefs(a[i].attachments, b[i].attachments)) {
        return false;
      }
    }
    return true;
  }

  static bool _sameRefs(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _finishTurn() {
    if (_streaming) {
      _streaming = false;
      _statusLine = '';
      _compacting = false;
      // A process row's only liveness source is `agent.terminal.output`, which
      // arrives while a turn runs. The registry publishes no exit event, so
      // between turns the app has no evidence the process is alive; leaving it
      // spinning would be motion driven by a stale intent marker.
      for (final entry in _background.values) {
        if (entry.kind == 'process' && entry.running) {
          entry.running = false;
          if (entry.note.isEmpty) entry.note = 'idle since the last turn';
        }
      }
      // Then let the host correct that fallback with its own answer: it knows
      // whether the process is still running and, if it ended, why. A host that
      // does not answer `process.list` leaves the settle above standing.
      unawaited(refreshSessionProcesses());
      // A turn ending also ends the reason to keep asking for discovery.
      _syncProcessPolling();
      // A delegated child that finished during the turn is authoritative from the
      // host's roster, not from the frame that went to whoever was attached.
      unawaited(refreshSessionSubagents());
      // The turn is over — refresh the authoritative dot state so the
      // sidebar shows idle (best-effort; sessions.changed covers it too).
      unawaited(reconcileActiveTurnStatus());
      // Keep the keep-alive foreground service running: the socket must stay
      // connected in the background so background task execution / late events
      // are not missed. The service is dropped only on an explicit close
      // (see _onState), not when a turn completes. Refresh the notification
      // back to the idle "connected" state now that the turn is done.
      unawaited(_fg.start(
          title: 'Hermes connected',
          text: 'Keeping your connection to the gateway alive.'));
      final last = _messages.isEmpty ? null : _messages.last;
      if (last != null && last.role == 'assistant' && last.text.isNotEmpty) {
        _pushNotification(
          title: 'Hermes replied',
          body: last.text.length > 120
              ? '${last.text.substring(0, 120)}…'
              : last.text,
          tag: 'done-${_activeSessionId}',
        );
      }
      // A turn just ended: re-read the goal, since the agent may have set,
      // parked, paused, or achieved it (or the user just ran `/goal …`).
      unawaited(refreshGoal());
    }
    // The turn is over: the steers it accepted are no longer pending, and
    // anything the user queued for "after this one" runs now. Deliberately
    // not gated on `_streaming`: a lost terminal event may already have been
    // repaired by the idle reconcile (or a reconnect), and the replayed
    // `message.complete` that lands after that repair must still clear the
    // strip and drain the queue. The post-turn history refresh replays the
    // accepted steers as transcript rows, so a strip left standing would
    // double-show what history already carries. One drain attempt per turn
    // end: a failure leaves the message queued and visible rather than
    // losing it, and the drain's in-flight guard keeps a second call from
    // double-sending.
    _clearActivePendingSteers();
    unawaited(_drainQueuedPrompts());
    _scheduleSessionRefresh();
  }

  void _pushNotification(
      {required String title,
      required String body,
      String? tag,
      String? sessionId}) {
    // Fire and forget; notifier handles init state. Carry the STORED session
    // id as the tap payload — main._routeNotification resumes it. Without a
    // payload the whole tap-to-open path was dead (id always null). A fresh
    // draft has no stored id yet and simply does not route.
    // [sessionId] overrides the active conversation's stored id, so a request
    // that arrived for a DIFFERENT conversation routes to that one on tap
    // rather than to whatever happens to be on screen.
    unawaited(_notifier.push(
        title: title,
        body: body,
        tag: tag,
        sessionId: sessionId ?? _activeStoredSessionId));
  }

  // ── Transcript helpers ─────────────────────────────────────────────

  ChatMessage _ensureAssistantTail() {
    if (_messages.isEmpty ||
        _messages.last.role != 'assistant' ||
        !_messages.last.pending) {
      _messages.add(
          ChatMessage(role: 'assistant', pending: true, time: DateTime.now()));
    }
    return _messages.last;
  }

  /// Find a [ToolActivity] by [toolId] ANYWHERE in the transcript.
  ///
  /// Tool events (`tool.progress`/`tool.complete`) are matched by tool_id. A
  /// `message.interim` seals the current segment (sets `pending=false`) and the
  /// next event may append a FRESH assistant segment, so a late event for an
  /// earlier tool no longer belongs in `_messages.last`. Searching the whole
  /// transcript returns the tool's true owner (which may be a sealed, earlier
  /// message) — this is what stops tool chips from getting stuck in
  /// `running`. Returns null when the id is unknown.
  ToolActivity? _findToolGlobal(String toolId) {
    for (final m in _messages) {
      for (final t in m.tools) {
        if (t.toolId == toolId) return t;
      }
    }
    return null;
  }

  Future<void> _newSessionDraft() async {
    ++_attachGen;
    ++_selection;
    await _detachPending(
      sessionId: _activeSessionId,
      timeout: const Duration(seconds: 20),
    );
    _activeSessionId = null;
    _verifiedLiveSessionId = null;
    _activeStoredSessionId = null;
    _attachedStoredId = null;
    _subscriptionId = null;
    _messages.clear();
    _transcriptEpoch++;
    _streaming = false;
    _statusLine = '';
    _resetTrackedStatus();
    _activeGoal = null;
    notifyListeners();
  }

  // ── Session ops ────────────────────────────────────────────────────

  /// How many stored conversations to pull for the roster. The gateway cannot
  /// filter its list by source (session.list takes only title, limit and
  /// include_hidden), so a small page lets non-human sessions crowd human ones
  /// out of the reply entirely. On a gateway in real use they outnumber human
  /// conversations several times over, so this is deliberately generous.
  static const int rosterFetchLimit = 600;

  /// True when the last roster pull came back full, meaning older
  /// conversations exist beyond what was fetched. The only signal available:
  /// the reply carries no total.
  bool _rosterTruncated = false;
  bool get rosterTruncated => _rosterTruncated;

  /// null until the first WS roster attempt; true once a canonical
  /// `scope: stored` listing answered, false when the gateway only speaks the
  /// legacy shape. A canonical gateway refuses `limit` above 200 as
  /// invalid_params, so the old 600-row request returned nothing at all.
  bool? _rosterCanonical;

  /// Settle which session protocol this gateway serves, once per connection.
  ///
  /// The canonical marker used to be learned only from a resume snapshot. A
  /// cold start that never opened a conversation (the roster comes from REST,
  /// and the startup create used to skip [ChatStore._noteSnapshot]) stayed on
  /// the legacy verbs, so deleting or renaming from the list called
  /// `session.delete`/`session.title` and got `unknown_method` from a gateway
  /// that does serve the authority. One one-row stored-scope list answers it.
  Future<void> _learnGatewayProtocol() async {
    if (_protocolProbed) return;
    _protocolProbed = true;
    try {
      final res = await _client
          .request('session.list', {'scope': 'stored', 'limit': 1});
      final canonical = res['scope'] == 'stored';
      _canonical = canonical;
      _rosterCanonical = canonical;
    } on GatewayError catch (e) {
      final reason = _refusalReason(e);
      if (reason == 'invalid_params' || reason == 'unknown_method') {
        _canonical = false;
        if (reason == 'invalid_params') _rosterCanonical = false;
      } else {
        _protocolProbed = false; // transient: ask again on the next pull
      }
    } catch (_) {
      _protocolProbed = false;
    }
  }

  /// The WS roster, canonical shape first.
  ///
  /// `session.list` defaults to scope `live`; a stored roster needs
  /// `scope: 'stored'`, at most 200 rows per page, and `next_cursor` paging.
  /// The legacy shape (`{limit}` only) remains for a sidecar gateway.
  Future<List<SessionRow>> _wsRoster() async {
    if (_rosterCanonical != false) {
      try {
        final rows = <SessionRow>[];
        String? cursor;
        var sawStoredScope = false;
        // Three pages preserve the old 600-row intent within the 200 cap.
        for (var page = 0; page < 3; page++) {
          final res = await _client.request('session.list', {
            'scope': 'stored',
            'limit': 200,
            'picker': true,
            if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
          });
          final list = res['sessions'];
          rows.addAll((list is List ? list : const <Map<String, dynamic>>[])
              .whereType<Map<String, dynamic>>()
              .map((row) => SessionRow.fromJson(row, dashboard: false)));
          if (res['scope'] == 'stored') sawStoredScope = true;
          cursor = res['next_cursor'] is String
              ? res['next_cursor'] as String
              : null;
          if (cursor == null || cursor.isEmpty) break;
        }
        if (sawStoredScope) {
          // Only the authority echoes the scope it served; a legacy handler
          // that silently ignores unknown keys answers with rows alone, and
          // guessing canonical from that would switch every verb under it.
          _canonical = true;
          _rosterCanonical = true;
        } else {
          _rosterCanonical ??= false;
        }
        _rosterTruncated = cursor != null && cursor.isNotEmpty;
        return rows;
      } on GatewayError catch (e) {
        if (_refusalReason(e) != 'invalid_params') rethrow;
        _rosterCanonical = false;
      }
    }
    final res =
        await _client.request('session.list', {'limit': rosterFetchLimit});
    final list = res['sessions'];
    final rows = (list is List ? list : const <Map<String, dynamic>>[])
        .whereType<Map<String, dynamic>>()
        .map((row) => SessionRow.fromJson(row, dashboard: false))
        .toList();
    _rosterTruncated = rows.length >= rosterFetchLimit;
    return rows;
  }

  /// Monotonic pull token for [loadSessions]. A fetch that STARTED first can
  /// finish last: REST paging takes seconds while `sessions.changed` fires
  /// an unawaited pull on every broadcast (>=2s, trailing-edge re-fire), so
  /// a stale answer applying last would roll the roster back to the
  /// pre-reply order until a restart. Each pull stamps itself with the
  /// token it started under and discards its answer when a newer pull has
  /// begun; a discarded answer always has a newer pull in existence or
  /// coming, because every `sessions.changed` pulls unconditionally. Never
  /// reset this token at connect, reconnect or dispose boundaries: zeroing
  /// a read-ordering token while reads are in flight lets a pre-boundary
  /// answer apply last and silence every later read.
  int _rosterFetchSeq = 0;

  Future<void> _refreshRosterStatus() async {
    await Future.wait<void>([
      _readRosterTurns(_activeSessionId).then<void>((_) {}),
      _readRosterBackground(),
    ]);
  }

  // The selected transcript can use the same active-list reply for its
  // existing repair logic. Only the roster projection uses these tokens.
  Future<List<dynamic>?> _readRosterTurns(String? current) async {
    final seq = ++_turnRosterSeq;
    try {
      final res = await _client.request(
          'session.active_list',
          {
            if (current != null && current.isNotEmpty)
              'current_session_id': current,
          },
          5000);
      final list = res['sessions'];
      if (list is! List) return null;
      if (!_disposed && seq == _turnRosterSeq) _applyRosterTurns(list);
      return list;
    } catch (_) {
      return null;
    }
  }

  void _applyRosterTurns(List<dynamic> list) {
    final next = <String, String>{};
    // Keep a known runtime alias for a displayed row after its foreground
    // turn leaves the live list: its background work can still be running.
    final aliases = {
      for (final row in _sessions)
        if (_rosterRuntimeByStored[row.id] case final runtime?) row.id: runtime,
    };
    const rank = {'idle': 0, 'working': 1, 'needs-input': 2};
    for (final row in list) {
      if (row is! Map) return;
      final id = row['session_id'] ?? row['id'];
      final dot = switch (row['status']) {
        'waiting' => 'needs-input',
        'working' => 'working',
        'starting' || 'idle' => 'idle',
        _ => null,
      };
      if (id is! String || id.isEmpty || dot == null) return;
      final stored = row['session_key'];
      if (stored is String && stored.isNotEmpty && stored != id) {
        aliases[stored] = id;
        if (rank[dot]! > (rank[next[stored]] ?? -1)) next[stored] = dot;
      }
      if (rank[dot]! > (rank[next[id]] ?? -1)) next[id] = dot;
    }
    if (mapEquals(next, _sessionDotStates) &&
        mapEquals(aliases, _rosterRuntimeByStored)) {
      return;
    }
    _rosterRuntimeByStored = aliases;
    _sessionDotStates
      ..clear()
      ..addAll(next);
    _notify();
  }

  Future<void> _readRosterBackground() async {
    final seq = ++_backgroundRosterSeq;
    try {
      final res = await _client.request('subagent.roster', const {}, 5000);
      if (_disposed || seq != _backgroundRosterSeq) return;
      final list = res['sessions'];
      if (list is! List) return;
      final next = <String>{};
      for (final row in list) {
        if (row is! Map) return;
        final id = row['session_id'];
        final children = row['subagents'];
        final processes = row['background'];
        if (id is! String ||
            id.isEmpty ||
            children is! int ||
            children < 0 ||
            processes is! int ||
            processes < 0) {
          return;
        }
        if (children > 0 || processes > 0) next.add(id);
      }
      if (setEquals(next, _rosterBackground)) return;
      _rosterBackground = next;
      _notify();
    } catch (_) {
      // Legacy gateways may not serve this feed.
    }
  }

  Future<void> loadSessions() async {
    if (_disposed || _client.state != GwConnectionState.open) return;
    final seq = ++_rosterFetchSeq;
    final statuses = _refreshRosterStatus();
    try {
      // REST first: /api/sessions?order=recent carries `last_active`, the
      // per-session activity stamp Hermes Desktop's sidebar sorts on. The
      // WS `session.list` row drops that field, which is why Talaria's
      // roster bucketed by CREATION date and an old conversation with a
      // fresh reply sank to "Older". On any REST miss (unsupported auth
      // mode, gateway predating the endpoint, transport error) fall back
      // to the WS roster: same rows minus the stamp, which degrades
      // exactly to the pre-1.4.6 behavior.
      final rest = await _http.roster(limit: rosterFetchLimit);
      List<SessionRow> rows;
      if (rest != null) {
        rows = rest.map(SessionRow.fromJson).toList();
        _rosterTruncated = rows.length >= rosterFetchLimit;
        // REST carries the activity stamp but says nothing about the session
        // protocol; settle that before the roster offers rename/delete.
        await _learnGatewayProtocol();
      } else {
        rows = await _wsRoster();
      }
      // A newer pull began while this one was in flight, so this answer is
      // stale by construction: drop it instead of overwriting a fresher
      // roster. The newer pull (or the next `sessions.changed`) applies the
      // current truth.
      if (_disposed || seq != _rosterFetchSeq) return;
      if (rest != null || _rosterCanonical == true) {
        _serverPins |= rows.any((row) => row.pinned != null);
      }
      if (_serverPins) {
        // Picker pages can omit revisions. Preserve a known exact fence, but
        // let any explicit pin flag in a fresh snapshot replace the receipt.
        final previous = {for (final row in _sessions) row.id: row};
        rows = [
          for (final row in rows)
            row.copyWithSidebar(
              pinned: row.pinned ?? previous[row.id]?.pinned,
              revision:
                  row.runtimeRevision ?? previous[row.id]?.runtimeRevision,
            ),
        ];
      }
      // sessions.changed can fire without a changed roster. Do not rebuild
      // the transcript just because a read returned the same rows.
      final changed = !_rosterEqual(_sessions, rows);
      if (changed) {
        _sessions
          ..clear()
          ..addAll(rows);
      }
      if (_serverPins) _syncServerPins();
      if (changed) notifyListeners();
      await _refreshPinMode();
    } catch (_) {
      // Roster load is best-effort.
    } finally {
      await statuses;
    }
  }

  /// Same rows in the same order: id + title + preview + timestamps.
  static bool _rosterEqual(List<SessionRow> a, List<SessionRow> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.title != y.title ||
          x.preview != y.preview ||
          x.startedAt != y.startedAt ||
          x.lastActiveAt != y.lastActiveAt ||
          x.messageCount != y.messageCount ||
          x.pinned != y.pinned ||
          x.runtimeRevision != y.runtimeRevision ||
          x.unread != y.unread ||
          x.resolvedId != y.resolvedId) {
        return false;
      }
    }
    return true;
  }

  /// Test seam: install roster rows directly (same mapping as [loadSessions])
  /// without a gateway round-trip. Used by the segmentation/widget tests.
  @visibleForTesting
  void seedSessionsForTest(List<Map<String, dynamic>> rows) {
    _sessions
      ..clear()
      ..addAll(rows.map(SessionRow.fromJson));
    if (!_disposed) notifyListeners();
  }

  /// Returns true when a LIVE session was established (the gateway handed back
  /// a runtime id). Callers that MUST have a switchable target treat false as
  /// "this conversation cannot be targeted yet" rather than sending a request
  /// that the gateway answers with a success envelope while applying nothing.
  Future<bool> resumeSession(String id, {bool silent = false}) async {
    if (_client.state != GwConnectionState.open) return false;
    final generation = ++_selection;
    ++_attachGen;
    // Whether this resume returns to the conversation this socket is already
    // attached to. Judged against the ATTACHED identity, not the one named
    // early for the loading card, so a retry after an aborted switch still
    // detaches the old conversation's images.
    final resumingSame = id == _attachedStoredId;
    // Switching to a DIFFERENT conversation: drop the transcript on screen NOW
    // so the loading state is actually visible. Leaving the previous
    // conversation's messages in place meant the switch showed nothing
    // happening until the new history arrived, which read as "no loading
    // screen" and made switching feel slow. Resuming the SAME conversation (a
    // stale-runtime recovery, for instance) keeps its messages.
    if (shouldClearTranscriptOnSwitch(_activeStoredSessionId, id)) {
      _messages.clear();
      _transcriptEpoch++;
      // The goal bar belongs to the conversation being LEFT. A /goal persists
      // across many turns, so leaving it up while a DIFFERENT conversation loads
      // showed the previous conversation's goal over the new one. The new
      // conversation's own goal is read when its transcript lands.
      _activeGoal = null;
      // The panel belongs to the conversation being left, exactly like its goal
      // bar and its transcript. Until the resume reply arrives, the loading card
      // names the NEW conversation while `_background` still holds the OLD one's
      // rows: another conversation's command and output line under a title they
      // do not belong to. Clearing here also cancels that poll, so nothing keeps
      // asking about a conversation the user just left - which matters twice on a
      // failed resume, where `_activeSessionId` never moves but the screen names
      // the conversation that could not be opened.
      _clearActivityState();
      // And its admissions. A lost turn belongs to the conversation that had
      // it: carrying it onto another conversation would offer a Discard button
      // for a queue the user is not looking at. Deliberately NOT cleared by
      // `_resetTrackedStatus()` or a failed re-resume of the SAME conversation,
      // where keeping the last answer is what keeps the escape control on
      // screen while the network is bad.
      _serverPending = null;
      // Name the conversation being opened NOW, not the one being left. The
      // loading card resolves its title from the stored id, which was only
      // assigned after the resume reply arrived, so it announced the PREVIOUS
      // conversation for the whole load. An id the roster does not know yet
      // simply falls back to the card's own placeholder, which is correct.
      _activeStoredSessionId = id;
    }
    _loadingSession = true;
    // A card belonging to ANOTHER conversation survives a switch: the card is
    // deliberately never suppressed, and wiping it leaves that request
    // unanswered until it is withdrawn. The incoming conversation's own card is
    // re-armed from the resume reply.
    _statusLine = '';
    var established = false;
    if (!silent) notifyListeners();
    try {
      // Detach the outgoing session's gateway images BEFORE switching.
      // On success the local refs are removed; on failure they are
      // PRESERVED (with a visible error) so a still-queued image is
      // never silently lost. A resume of the SAME conversation (a reconnect
      // re-attach, a stale-runtime recovery) keeps its composer attachments:
      // a dropped socket must not discard a photo the user staged.
      var detachResult = true;
      if (!resumingSame) {
        detachResult = await _detachPending(
          sessionId: _activeSessionId,
          timeout: const Duration(seconds: 20),
        );
      }
      if (_disposed || generation != _selection) return false;
      if (!detachResult && _pendingAttachments.isNotEmpty) {
        _fail('Could not clear previous attachments: detach failed');
        return false;
      }
      final res = await _client.request('session.resume', {'session_id': id});
      if (_disposed || generation != _selection) return false;
      final sid = res['session_id'];
      if (sid is! String || sid.isEmpty)
        throw GatewayError('Resume returned no live session ID');
      _noteExecutionGeneration(res);
      _activeSessionId = sid;
      _verifiedLiveSessionId = sid;
      _activeStoredSessionId = (res['resumed'] ??
              res['session_key'] ??
              res['stored_session_id'] ??
              id)
          .toString();
      _attachedStoredId = _activeStoredSessionId;
      _messages.clear();
      _transcriptEpoch++;
      _resetTrackedStatus();
      // A fresh attach starts with an unknown /busy mode until the read in the
      // finally lands; a silent re-resume (stale-runtime recovery) keeps the
      // mode already learned for this same conversation.
      if (!silent) _busyInputMode = null;
      // A request card belonging to the OUTGOING session is stale the moment
      // the conversation switches — answering it from the new session would
      // send the reply to the wrong session_id.
      _pendingRequest = null;
      _pendingCardRequestId = null;
      _hydrateFromResume(res);
      // The gateway replays requests still open on THIS session
      // (`open_requests`, server.py `_resume_response` +
      // `session.events.since`): the agent is parked until each is answered,
      // and a client that detached when the frame was written would otherwise
      // never see it again. Re-arm them here so they are answerable.
      final openReqs = res['open_requests'];
      if (openReqs is List) {
        for (final entry in openReqs) {
          if (entry is! Map) continue;
          final req = ServerRequest(
            id: entry['id'] ?? '',
            method: (entry['method'] ?? '').toString(),
            params: entry['params'] is Map<String, dynamic>
                ? Map<String, dynamic>.from(entry['params'] as Map)
                : const {},
            sessionId: (entry['params'] is Map &&
                    (entry['params'] as Map)['session_id'] is String)
                ? (entry['params'] as Map)['session_id'] as String
                : _activeSessionId,
          );
          if (req.method.isEmpty) continue;
          _onServerRequest(req);
        }
      }
      // Reconcile, not just append (round-56 review finding 5): a locally
      // displayed prompt that ANOTHER surface answered during a disconnect
      // is gone from the gateway's authoritative snapshot - and the gateway
      // does NOT emit request.cancel for a successful value answer
      // (server_requests.resolve_response settles silently). Any local entry
      // for THIS session whose transport id is missing from the fresh
      // snapshot is therefore retired here. Legacy event-only cards (never
      // carried a transport id) are left alone: their retirement channel is
      // the legacy expire event.
      // Attaching is the point where the session's live-reasoning flag must
      // match this app's toggle: the gateway streams `reasoning.delta` only
      // for a session that has it on.
      final liveSid = _activeSessionId;
      if (liveSid != null && liveSid.isNotEmpty) {
        await _applySessionReasoningFlag(liveSid);
      }
      established = true;
      {
        final freshIds = <String>{
          for (final entry in (openReqs is List ? openReqs : const <Object>[]))
            if (entry is Map) entry['id'].toString(),
          // A canonical gateway parks prompts in `prompts`, not in
          // `open_requests`; a card keyed only by that second list would be
          // retired here and the agent would sit unanswered until timeout.
          for (final prompt in canonicalSnapshotPrompts(res))
            prompt['prompt_id']?.toString() ?? '',
        };
        _pendingValueRequests.removeWhere((r) =>
            (r.sessionId == null || r.sessionId == _activeSessionId) &&
            !freshIds.contains(r.id.toString()));
        if (_pendingCardRequestId != null &&
            (_pendingRequest?.sessionId == null ||
                _pendingRequest?.sessionId == _activeSessionId) &&
            !freshIds.contains(_pendingCardRequestId!)) {
          _pendingRequest = null;
          _pendingCardRequestId = null;
          _clarifyAnswers.clear();
        }
      }
    } catch (e) {
      if (_disposed || generation != _selection) return false;
      // A failed resume must not discard the pending attachments —
      // their refs are still queued in the gateway and the user is
      // still on (or returned to) the old session.
      _fail('Could not resume: ${_shortError(e)}');
    } finally {
      if (!_disposed && generation == _selection) {
        _loadingSession = false;
        // A (re)open is a deliberate "take me to the newest message" event.
        // Arm the sticky jump flag; the view consumes it once the transcript
        // has scrollable content (hydration lands in this same batch). A
        // SILENT resume is plumbing (stale-runtime recovery), not a
        // navigation — it must not yank a reader's scroll position.
        _pendingJumpToBottom = !silent;
        _scheduleSessionRefresh();
        // Goal bar is per-session: drop the outgoing one and re-read the new
        // session's (it may carry its own active goal).
        clearGoal();
        unawaited(refreshGoal());
        // Deliberately no process read here. A successful resume already asked
        // inside `_hydrateFromResume`; a FAILED one would ask about the
        // conversation the user is not looking at, because `_activeSessionId`
        // moves only when the resume succeeds. It also removed the second read
        // every switch was paying for.
        unawaited(_refreshContextUsage());
        // The /busy mode is per-session and applied client-side on a canonical
        // gateway; re-read it so a mid-turn send routes by the live mode.
        unawaited(refreshBusyInputMode());
        // A queue PAIRED to this conversation may have been waiting while it
        // was off screen. If the conversation is idle now, run it; if a turn
        // is running the drain defers to that turn's end as usual.
        unawaited(_drainQueuedPrompts());
        notifyListeners();
      }
    }
    return established;
  }

  /// Prompts a canonical snapshot replays as parked on the user
  /// (`CanonicalSnapshot.prompts`: `{kind, prompt_id, execution_generation,
  /// choices, command | question, ...}`). Empty on a sidecar gateway, which
  /// sends `pending_clarify` / `pending_approval` instead.
  static List<Map<String, dynamic>> canonicalSnapshotPrompts(
      Map<String, dynamic> res) {
    final raw = res['prompts'];
    if (raw is! List) return const [];
    return [
      for (final p in raw)
        if (p is Map && p['prompt_id'] is String) Map<String, dynamic>.from(p),
    ];
  }

  void _hydrateFromResume(Map<String, dynamic> res) {
    _noteSnapshot(res);
    // The admissions the host still holds. A turn that its owner died holding
    // comes back `unknown`, and the gateway refuses to run ANYTHING behind it
    // until a human discards it; a viewer that never reads this key shows a
    // working conversation that can never reply, and no way out.
    _notePending(res);
    // A snapshot reporting the turn idle means any steer this client still
    // shows as pending belongs to a turn that is over: drop it (the history
    // rows above already carry it). A running snapshot keeps the strip, so
    // switching back to a still-running conversation shows it again.
    if (res['running'] != true) _clearActivePendingSteers();
    // The snapshot is also the only carrier of this conversation's task list.
    _hydrateActivityFromSnapshot(res);
    // Background processes are the other thing a snapshot does NOT carry: the
    // live frames that announced them went to whichever client was attached at
    // the time (`write_json` routes a session-scoped event to one transport),
    // and they are not replayed. Asking the host is the only way a process that
    // started while this app was away shows up.
    unawaited(refreshSessionProcesses());
    // The same gap applies to delegated children: the resume snapshot carries
    // the task list (`_attach_todo_state`) and no child roster, and the frames
    // that announced them went to one transport. So switching BACK to a
    // conversation asks the host for its children rather than showing none.
    unawaited(refreshSessionSubagents());
    final messages = res['messages'];
    final hydratedRows = messages is List ? messages.length : 0;
    if (messages is List && messages.isNotEmpty) {
      for (final m in messages) {
        if (m is! Map) continue;
        final role = (m['role'] ?? '') as String;
        if (role != 'user' && role != 'assistant') continue;
        var content = _rowText(m);
        final reasoning = role == 'assistant'
            ? (m['reasoning'] ?? m['reasoning_content'])?.toString() ?? ''
            : '';
        // User rows carry their attachments as `@image:`/`@file:` tokens in
        // the persisted text (#33): take them onto the message as data so the
        // bubble can render a thumbnail/chip, and keep the tokens out of the
        // display text.
        var refs = const <String>[];
        if (role == 'user') {
          final extracted = ChatMessage.extractAttachmentRefs(content);
          content = extracted.text;
          refs = extracted.refs;
        }
        final tsRaw = m['timestamp'] ?? m['ts'];
        final time = tsRaw is num && tsRaw > 0
            ? DateTime.fromMillisecondsSinceEpoch((tsRaw * 1000).round())
            : null;
        // An image with no caption persists as ONLY ref lines - once the refs
        // are extracted the row would look empty, but dropping it would erase
        // the attachment from the transcript entirely.
        if (content.isEmpty && reasoning.isEmpty && refs.isEmpty) continue;
        final msg = ChatMessage(
            role: role,
            text: content,
            reasoning: reasoning,
            time: time,
            attachments: refs);
        // Same trace-visibility gate as the history hydrator.
        msg.effectiveReasoning = _showReasoning ? reasoning : '';
        _messages.add(msg);
      }
    }
    // The rows came back; their photos did not. Ask the host for the ones the
    // loaded rows name, so a re-opened conversation shows its pictures again
    // instead of "Image unavailable" text.
    unawaited(refreshTranscriptImages());
    final info = res['info'];
    if (info is Map && info['model'] is String) {
      setLiveModel(info['model'] as String,
          provider:
              info['provider'] is String ? info['provider'] as String : null);
    }
    // The resume snapshot already carries the current usage measurement
    // (`snapshot_info` → `info.usage`). Applying it here is what makes the
    // context meter appear as soon as a conversation opens; waiting for the
    // separate read (a method the canonical owner no longer serves under the
    // old name) left it blank until the next turn.
    if (info is Map && info['usage'] is Map) {
      _context = _usageFrom(Map<String, dynamic>.from(info));
    }
    // YOLO is per conversation. The resume's session info carries the
    // gateway's computed flag; without reading it here, the YoloBanner kept
    // the PREVIOUS conversation's state until an unrelated session.info
    // arrived (Angela's "/yolo is inconsistent" report). Always assign: a
    // missing field means off, never "keep whatever the last conversation
    // showed".
    if (info is Map) {
      final yolo = info['yolo'];
      final on = yolo is bool && yolo;
      if (on != _yoloActive) {
        _yoloActive = on;
      }
    } else {
      _yoloActive = false;
    }
    // The resumed session's effective reasoning effort (session.info carries
    // it; a per-session override made elsewhere must show in the header menu).
    if (info is Map && info['reasoning_effort'] is String) {
      _reasoningEffort = info['reasoning_effort'] as String;
      _modelConfigLoaded = true;
    }
    // A resume that landed with NO rows must not leave the view blank with no
    // retry path: a live record whose display history is still hydrating (or a
    // stored id whose rows have not been read back yet) answers with an empty
    // `messages` list plus a truthful `message_count`/`hydrating`. Arm the
    // read-only history pull so the transcript fills in instead of staying
    // empty until some unrelated `sessions.changed` happens to arrive.
    final reportedCount = res['message_count'];
    final expectedRows = reportedCount is num ? reportedCount.toInt() : 0;
    if (hydratedRows == 0 &&
        (expectedRows > 0 ||
            res['hydrating'] == true ||
            res['messages_omitted'] == true)) {
      _sessRefreshPending = true;
    }
    // A resume may land on a turn that is STILL running (started on another
    // client, or this one's own turn whose events replay). Reflect it so the
    // spinner, Stop, and mid-turn Send are all live — the replayed stream
    // owns the text from here.
    if (res['running'] == true) {
      _streaming = true;
      _statusLine = 'Working…';
      _syncProcessPolling();
    } else {
      _streaming = false;
      _statusLine = '';
    }
    // A snapshot that reports no running turn but DOES hold a turn lost across
    // an owner restart is not "idle with a queue": it is paused, and the queue
    // will not move. Nothing here may paint a working indicator over that.
    if (pausedOnLostTurn && !_pendingShowsLiveTurn && res['running'] != true) {
      _streaming = false;
      _statusLine = '';
      _sealPendingTranscript();
    }
    // The gateway replays unresolved input requests on resume
    // (pending_clarify / pending_approval) — a session parked on a clarify
    // or approval would otherwise look idle here while its agent waits until
    // timeout, and there would be no card to answer it from.
    final pendingClarify = res['pending_clarify'];
    final pendingApproval = res['pending_approval'];
    final sid = _activeSessionId ?? '';
    // A canonical gateway replays the same thing differently: the parked prompt
    // is in `prompts` (`CanonicalSnapshot.prompts` — {kind, prompt_id,
    // execution_generation, choices, command | question, ...}), not in the
    // sidecar's `pending_clarify` / `pending_approval` keys. Arm the card from
    // whichever the gateway actually sent.
    final canonicalPrompts = canonicalSnapshotPrompts(res);
    if (canonicalPrompts.isNotEmpty) {
      final prompt = canonicalPrompts.first;
      _pendingRequest = GatewayEvent(
        type: prompt['kind'] == 'clarify'
            ? 'clarify.request'
            : 'approval.request',
        sessionId: sid,
        payload: prompt,
      );
      // A canonical prompt is retired by its `prompt_id` through
      // `approval.cancelled`, never by a server-request transport id.
      _pendingCardRequestId = null;
      _clarifyAnswers.clear();
      _statusLine = 'Waiting for your input…';
      _pushNotification(
        title: 'Hermes needs input',
        body: _requestSummary(_pendingRequest!),
        tag: 'req-resume-canonical-${prompt['prompt_id'] ?? sid}',
      );
    } else if (pendingClarify is Map<String, dynamic>) {
      _pendingRequest = GatewayEvent(
          type: 'clarify.request', sessionId: sid, payload: pendingClarify);
      // A batch clarify replays the answers already locked, so a reconnecting
      // client restores its tick state instead of re-asking everything.
      _clarifyAnswers.clear();
      final locked = pendingClarify['answers'];
      if (locked is Map) {
        locked.forEach((k, v) => _clarifyAnswers[k.toString()] = v.toString());
      }
      _statusLine = 'Waiting for your input…';
      _pushNotification(
        title: 'Hermes needs input',
        body: pendingClarify['question']?.toString() ?? 'Answer the question',
        tag: 'req-resume-clarify',
      );
    } else if (pendingApproval is Map<String, dynamic>) {
      _pendingRequest = GatewayEvent(
          type: 'approval.request', sessionId: sid, payload: pendingApproval);
      _statusLine = 'Waiting for your input…';
      _pushNotification(
        title: 'Hermes needs input',
        body: pendingApproval['command']?.toString() ?? 'Approve this action',
        tag: 'req-resume-approval',
      );
    }
  }

  Future<void> createSession() async {
    if (_client.state != GwConnectionState.open || _creatingSession) return;
    _creatingSession = true;
    if (!_disposed) notifyListeners();
    final generation = ++_selection;
    ++_attachGen;
    try {
      // Same closed-set rule as connect(): `close_on_disconnect` is legal only
      // on the older sidecar contract, while a canonical gateway refuses an
      // unknown key with 4001 before the handler runs. Sending it is what killed
      // "New conversation" for every phone user when the gateway moved to the
      // canonical dispatcher in Nov 2026.
      final res = await _client.request('session.create', {'hidden': false});
      // A late/late-cancelled create must not clobber a newer user
      // selection (e.g. a resume that started while this create was
      // in flight).
      if (_disposed || generation != _selection) return;
      _noteExecutionGeneration(res);
      final sid = res['session_id'] as String?;
      if (sid == null || sid.isEmpty) {
        throw GatewayError('session.create returned no session ID');
      }
      // A decision belonging to the outgoing conversation must not survive
      // into the new one: answering it later would pair its request id with the
      // new session id. Cleared here for the same reason resumeSession clears.
      // (A queued value prompt for the outgoing conversation is NOT lost: its
      // request is still open on the gateway and re-arms from `open_requests`
      // when that conversation is opened again.)
      _pendingRequest = null;
      _pendingCardRequestId = null;
      _clarifyAnswers.clear();
      _pendingValueRequests.clear();
      // Detach the outgoing session's gateway images BEFORE switching.
      // On success the refs are removed; on failure they are preserved
      // (with a visible error) so no queued image is silently lost.
      final oldSid = _activeSessionId;
      final detachResult = await _detachPending(
        sessionId: oldSid,
        timeout: const Duration(seconds: 20),
      );
      if (_disposed || generation != _selection) return;
      if (!detachResult && _pendingAttachments.isNotEmpty) {
        _fail('Could not start new session: detach failed');
        notifyListeners();
        return;
      }
      _activeSessionId = sid;
      _verifiedLiveSessionId = sid;
      // A newly created conversation has no resumed/persisted session key yet.
      // Keeping the previous key here made title/roster UI claim the new chat
      // was still the old stored conversation.
      _activeStoredSessionId = null;
      _messages.clear();
      _transcriptEpoch++;
      _streaming = false;
      _resetTrackedStatus();
      // A conversation started here is not a TUI/Desktop launch, so the
      // gateway's launch default for live reasoning is OFF, and this is a NEW
      // runtime whose flag was never written. Mirror the app's toggle onto it
      // the way `connect()` and `resumeSession()` do (`show_reasoning_config`
      // in gateway/session_busy_controls.py is session-RUNTIME state); without
      // it the turn installs no reasoning sink and the trace only appears when
      // the durable rows arrive.
      await _applySessionReasoningFlag(sid);
      // Ask this runtime what it owns. A brand-new conversation normally has
      // nothing, and getting that answer is the point: it is the evidence that
      // the host tracks processes here, which is what lets a silent watcher
      // started during the FIRST turn be found before that turn ends.
      unawaited(refreshSessionProcesses());
      // A conversation created here has no children yet, and that answer is the
      // baseline the later reads are compared against.
      unawaited(refreshSessionSubagents());
      // Fresh transcript — nothing to scroll to yet; consume any pending jump
      // so a later first-message doesn't retrigger an open-jump.
      _pendingJumpToBottom = false;
      await loadSessions();
      if (!_disposed) notifyListeners();
    } catch (e) {
      if (_disposed || generation != _selection) return;
      _fail('Could not create session: ${_shortError(e)}');
      if (!_disposed) notifyListeners();
    } finally {
      _creatingSession = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Read the fences a canonical delete or compress must carry.
  ///
  /// `persistence/sqlite/authority/_mutation.py` refuses a `delete` or
  /// `compress` with no `expected_generation` as invalid_params, and both
  /// counters move with every turn. The only read that reports them for a row
  /// this app has not opened is a resume, which also names the physical target
  /// the counters belong to. The attach is dropped immediately: this is a
  /// fence read, not a switch.
  Future<({String id, int generation, int revision})?> _readFences(
      String storedId) async {
    try {
      final snap =
          await _client.request('session.resume', {'session_id': storedId});
      final id = (snap['session_id'] ?? storedId).toString();
      final gen = (snap['execution_generation'] as num?)?.toInt();
      final rev = (snap['revision'] as num?)?.toInt();
      final sub = snap['subscription_id']?.toString();
      if (sub != null && sub.isNotEmpty) {
        try {
          await _client.request('session.detach', {
            'session_id': id,
            'subscription_id': sub,
            'end_reason': 'fence_read',
          });
        } catch (_) {}
      }
      if (gen == null) return null;
      if (rev != null) _revisions[id] = rev;
      return (id: id, generation: gen, revision: rev ?? 0);
    } catch (_) {
      return null;
    }
  }

  /// Delete a stored session. [id] is the STORED session key (the roster
  /// row's id). The write names the physical target a fresh resume resolves,
  /// because the revision and generation fences live on that row.
  ///
  /// A canonical delete is a `session.mutate` and REQUIRES
  /// `expected_generation`: without it the authority answers invalid_params
  /// before it looks at anything else (measured against the live gateway on
  /// 2026-12-01). So the fences are read with a resume first, the viewer is
  /// detached (a live session is not deletable), and only then is the delete
  /// committed. Every failure surfaces through the status line and the
  /// returned flag.
  Future<bool> deleteSession(String id) async {
    if (_client.state != GwConnectionState.open) {
      _fail('Not connected');
      if (!_disposed) notifyListeners();
      return false;
    }
    final isViewing = id == _activeStoredSessionId || id == _activeSessionId;
    var target = isViewing ? (_activeSessionId ?? id) : id;
    int? generation;
    if (isViewing) {
      final runtime = _activeSessionId;
      if (_canonical) {
        // Refresh the revision and generation fences right before the write.
        // Admissions bump both counters on every turn, so a delete after a
        // turn would otherwise be refused as revision_conflict or
        // stale_generation and the row would survive.
        final stored = _activeStoredSessionId;
        if (stored != null && stored.isNotEmpty) {
          try {
            await resumeSession(stored, silent: true);
          } catch (_) {}
        }
        target = _activeSessionId ?? target;
        generation = _execGen;
        // The authority's viewer close is `session.detach`, and it needs the
        // subscription this socket holds. A detached session is idle, which is
        // what makes the delete admissible.
        final sub = _subscriptionId;
        if (runtime != null &&
            runtime.isNotEmpty &&
            sub != null &&
            sub.isNotEmpty) {
          try {
            await _client.request('session.detach', {
              'session_id': runtime,
              'subscription_id': sub,
              'end_reason': 'session_delete',
            });
          } catch (_) {}
          _subscriptionId = null;
        }
      } else if (runtime != null && runtime.isNotEmpty) {
        // Sidecar: finalize the runtime first; best-effort (a not-found close
        // is fine; the delete RPC will say if the session is still live).
        try {
          await _client.request('session.close', {'session_id': runtime});
        } catch (_) {}
      }
    } else if (_canonical) {
      // Not open here: read the row's fences (and its physical target id) with
      // a resume that is detached immediately.
      final fences = await _readFences(id);
      if (fences == null) {
        _fail('Could not delete: could not read that conversation');
        if (!_disposed) notifyListeners();
        return false;
      }
      target = fences.id;
      generation = fences.generation;
    }
    try {
      if (_canonical) {
        await _mutate('delete', const {},
            sessionId: target,
            expectedGeneration: generation,
            retryStale: false);
      } else {
        try {
          await _client.request('session.delete', {'session_id': id});
        } on GatewayError catch (e) {
          if (!_isUnknownMethod(e)) rethrow;
          // The backend does not serve `session.delete`, so it owns the
          // authority and our protocol flag was stale (cold start, connection
          // swapped). Retry through the canonical mutation instead of showing
          // the raw method-not-found.
          _canonical = true;
          final fences = await _readFences(id);
          if (fences == null) rethrow;
          await _mutate('delete', const {},
              sessionId: fences.id,
              expectedGeneration: fences.generation,
              retryStale: false);
        }
      }
      // Only a committed delete clears the screen. Resetting before the write
      // left an empty view over a conversation that still existed when the
      // delete was refused.
      if (isViewing) {
        _activeSessionId = null;
        _activeStoredSessionId = null;
        _verifiedLiveSessionId = null;
        _subscriptionId = null;
        _attachedStoredId = null;
        _messages.clear();
        _transcriptEpoch++;
        _streaming = false;
        _statusLine = '';
        _activeGoal = null;
        _resetTrackedStatus();
      }
      _sessions.removeWhere((s) => s.id == id);
      _discardDeletedPin(id);
      if (!_disposed) notifyListeners();
      await loadSessions();
      return true;
    } catch (e) {
      _fail('Could not delete: ${_shortError(e)}');
      if (!_disposed) notifyListeners();
      return false;
    }
  }

  /// Rename a session. [id] is the stored session key. A titleless rename
  /// (empty [title]) is a no-op on the client side.
  Future<void> setTitle(String id, String title) async {
    final t = title.trim();
    if (t.isEmpty) return;
    try {
      final res = _canonical
          ? await _mutate('rename', {'title': t}, sessionId: id)
          : await _client
              .request('session.title', {'session_id': id, 'title': t});
      final returned = res['title']?.toString() ?? t;
      final idx = _sessions.indexWhere((s) => s.id == id);
      if (idx != -1) {
        _sessions[idx] = _sessions[idx].copyWithTitle(returned);
      }
    } catch (e) {
      _fail(_shortError(e));
    }
    if (!_disposed) notifyListeners();
  }

  /// Hide/unhide a session from the default roster (stays resumable by id).
  Future<void> setHidden(String id, bool hidden) async {
    try {
      if (_canonical) {
        // The authority calls this `archive`; `set_hidden` is a retired verb.
        await _mutate('archive', {'archived': hidden}, sessionId: id);
      } else {
        await _client.request(
            'session.set_hidden', {'session_id': id, 'hidden': hidden});
      }
      if (hidden) _sessions.removeWhere((s) => s.id == id);
      await loadSessions();
    } catch (e) {
      _fail(_shortError(e));
    }
    if (!_disposed) notifyListeners();
  }

  /// Compress the active session's context. Busy sessions refuse (4009); a
  /// held compression lock returns a soft result. Resolves the outcome string
  /// for UI surfacing, or null when no active session.
  Future<String?> compressSession({String? storedId}) async {
    // Default target: the ACTIVE conversation. A roster row passes its stored
    // id — the old call-site dropped it, so "Compress context" on a row
    // compressed whatever was on screen, not the row clicked.
    var sid = _activeSessionId;
    if (storedId != null &&
        storedId.isNotEmpty &&
        storedId != _activeStoredSessionId) {
      // The live roster may be cold (it is normally loaded by Settings):
      // refresh it once so the stored-key → runtime-sid lookup can resolve.
      if (_activeList.isEmpty) await loadActiveList();
      final row = _activeList.firstWhere(
          (a) => a.id == storedId || a.sessionKey == storedId,
          orElse: () => const ActiveRow(id: ''));
      if (row.id.isEmpty) {
        return 'Not a live conversation — open it first to compress it';
      }
      sid = row.id;
    }
    if (sid == null || sid.isEmpty) return null;
    try {
      // A canonical compress is revision AND generation fenced: the authority
      // refuses it without `expected_generation` (invalid_params), and a row
      // this app has not opened has no known generation. Read the fences from
      // a resume that is detached immediately.
      int? generation;
      if (_canonical) {
        if (sid == _activeSessionId) {
          generation = _execGen;
        } else {
          final fences = await _readFences(storedId ?? sid);
          if (fences == null) {
            _compressing = false;
            return 'Could not read that conversation';
          }
          sid = fences.id;
          generation = fences.generation;
        }
      }
      // Acknowledge BEFORE the request: session.compress blocks until the
      // rewrite is done, so a notice fired afterwards would look like a
      // second completion toast. The gateway's own `compressing` status
      // (4+ messages) can no longer double-announce: _compressing is now set.
      _announceCompressionStart();
      final res = _canonical
          ? await _mutate('compress', const {},
              sessionId: sid,
              generation: sid == _activeSessionId,
              expectedGeneration: generation)
          : await _client.request('session.compress', {'session_id': sid});
      final status = res['status']?.toString() ?? '';
      final locked =
          res['lock_held'] == true || status == 'lock_held' || status == 'busy';
      _compressing = false;
      _statusLine = locked
          ? (res['message']?.toString() ?? 'Compression lock held')
          : 'Compressed';
      if (!_disposed) notifyListeners();
      return locked
          ? (res['message']?.toString() ?? 'Compression lock held')
          : 'Compressed';
    } catch (e) {
      final msg = _shortError(e);
      _compressing = false;
      _statusLine = msg;
      if (!_disposed) notifyListeners();
      return msg;
    }
  }

  /// Move a stored session's working directory. [id] is the stored
  /// `session_key`; [cwd] the target directory.
  Future<String?> moveWorkspace(String id, String cwd) async {
    try {
      if (_canonical &&
          id != _activeStoredSessionId &&
          id != _activeSessionId) {
        // A workspace rewrite is fenced on the session's execution generation,
        // which this app only holds for the conversation it has open.
        _statusLine = 'Not a live conversation — open it first to move it';
        return _statusLine;
      }
      final res = _canonical
          ? await _mutate('workspace', {'cwd': cwd}, generation: true)
          : await _client.request(
              'session.workspace.move', {'session_key': id, 'cwd': cwd});
      final moved = res['cwd']?.toString() ?? cwd;
      _statusLine = 'Workspace → $moved';
      return moved;
    } catch (e) {
      final msg = _shortError(e);
      _statusLine = msg;
      return msg;
    }
  }

  /// Live TUI sessions in this process (distinct from the DB-backed [sessions]
  /// roster). Used by the desktop's multi-session footer; populates [activeList].
  Future<void> loadActiveList() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('session.active_list',
          {'current_session_id': _activeSessionId ?? ''});
      final list = res['sessions'];
      _activeList
        ..clear()
        ..addAll((list is List ? list : const <Map<String, dynamic>>[])
            .whereType<Map<String, dynamic>>()
            .map(ActiveRow.fromJson));
      if (!_disposed) notifyListeners();
    } catch (_) {
      // Best-effort; the roster is the primary surface.
    }
  }

  // ── Prompting ──────────────────────────────────────────────────────

  /// Throttle for [reconcileActiveTurnStatus] (gateway polls are cheap, but
  /// several event paths can trigger it in quick succession).
  bool _activeSessionSeenLive = false;

  /// Test seam: clear the reconcile throttle so a deliberate reconcile is not
  /// swallowed by the connect-time one (mirrors what interrupt() does inline).
  @visibleForTesting
  void resetStatusPollThrottleForTest() => _lastStatusPollAt = 0;

  /// Reconcile the optimistic [streaming] flag against the gateway's
  /// authoritative `session.active_list` status, and refresh the per-session
  /// dot states. The local flag goes true on send and clears on
  /// message.complete — if a terminal event is ever lost (socket blip,
  /// gateway restart, another client's /interrupt), it stays true forever,
  /// which is the "says working but isn't, Stop does nothing" state. When
  /// the gateway reports the active session idle (or no longer live), the
  /// stale local flag is dropped. A session the gateway reports working
  /// without a local turn (started on another client) is marked working so
  /// the UI is honest.
  /// Close out transcript rows that a lost terminal event left open.
  ///
  /// `message.complete` is what marks an assistant row finished, and an
  /// interrupted turn does not always deliver one. The row then keeps its
  /// "Hermes is working…" indicator, and its reasoning trace keeps a live
  /// spinner, because both are gated on that one flag. Called when the turn is
  /// authoritatively over, or the moment the user stops it, so nothing spins
  /// behind a turn that has ended.
  void _sealPendingTranscript() {
    var changed = false;
    for (final m in _messages) {
      if (!m.pending) continue;
      m.pending = false;
      changed = true;
    }
    if (!changed) return;
    _notify();
  }

  Future<void> reconcileActiveTurnStatus() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastStatusPollAt < 1500) return;
    _lastStatusPollAt = now;
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return;
    if (_client.state != GwConnectionState.open) return;
    try {
      final list = await _readRosterTurns(sid);
      if (_disposed || _activeSessionId != sid || list == null) return;
      String? activeStatus;
      for (final row in list) {
        if (row is! Map) continue;
        final id = (row['session_id'] ?? row['id'] ?? '').toString();
        final status = (row['status'] ?? '').toString();
        final stored = (row['session_key'] ?? '').toString();
        // Adopt the stored key for the conversation that is actually live on
        // this client. A conversation CREATED here otherwise never has one,
        // which silently disabled 4001 recovery and left every notification
        // with no navigation payload: the agent's reply then fails with
        // "session not found" although the transcript is on screen.
        if (stored.isNotEmpty &&
            _activeStoredSessionId == null &&
            (row['id'] ?? '').toString() == _activeSessionId) {
          _activeStoredSessionId = stored;
        }
        if (id == sid) activeStatus = status;
      }
      // `session_active_list.py::_status` has no word for a paused FIFO: a turn
      // lost across an owner restart with anything queued behind it reports
      // `starting`, simply because a queued row exists. Projecting that onto a
      // working pill is the lie this round exists to remove — the host's own
      // admission list outranks the projection.
      final pausedHere = pausedOnLostTurn && !_pendingShowsLiveTurn;
      if (activeStatus != null) {
        _activeSessionSeenLive = true;
        _lastGatewayStatus = activeStatus;
        if (!_streaming &&
            (activeStatus == 'working' ||
                (activeStatus == 'starting' && !pausedHere))) {
          // A turn started elsewhere (another client, a queued-prompt drain,
          // cron): reflect it — its events will keep the flag alive.
          _streaming = true;
          _statusLine = activeStatus == 'starting' ? 'Starting…' : 'Working…';
          _syncProcessPolling();
        } else if (_streaming &&
            (activeStatus == 'idle' ||
                (activeStatus == 'starting' && pausedHere))) {
          // Authoritative source says the turn is over. A lost terminal
          // event is repaired here; a queued follow-up turn re-marks
          // working on the next poll when the drain starts.
          _streaming = false;
          _statusLine = '';
        }
        if (activeStatus == 'idle' ||
            (activeStatus == 'starting' && pausedHere)) {
          // A turn that was STOPPED, here or on another client, may never
          // deliver its terminal event. Seal whatever it left open, so a row
          // that was interrupted keeps neither the working indicator nor a
          // spinning trace. Deliberately not gated on `_streaming`: repeated
          // interrupts are exactly how a row from an earlier turn stays stuck.
          _sealPendingTranscript();
          // The same idle verdict retires the pending-steer strip and drains
          // the client queue: the turn they waited on is over even though
          // this client never saw its terminal event. The post-turn history
          // refresh replays the accepted steers as rows, so a strip left
          // standing would double-show them.
          _clearActivePendingSteers();
          unawaited(_drainQueuedPrompts());
          // The flag repair also unblocks the history pull that
          // sessions.changed armed while this client still looked busy:
          // retry it now so the accepted steer row lands in the transcript
          // instead of waiting for the next broadcast.
          _scheduleSessionRefresh();
        }
      } else if (_streaming && _activeSessionSeenLive) {
        // The session is no longer a live gateway session at all (finalized,
        // or the gateway process restarted): the local flag is stale.
        _streaming = false;
        _statusLine = '';
        // A session that is gone ends its turn just as surely as an idle
        // verdict: retire the strip and drain the queue here too, or both
        // strand on a terminal event that can never arrive.
        _clearActivePendingSteers();
        unawaited(_drainQueuedPrompts());
        // Same retry as the idle verdict: the pending history pull was
        // armed while the stale flag still blocked it.
        _scheduleSessionRefresh();
      }
      if (activeStatus == null &&
          !_streaming &&
          !_loadingSession &&
          _messages.isNotEmpty &&
          _activeStoredSessionId != null &&
          _activeStoredSessionId!.isNotEmpty &&
          _staleRecoveryDue()) {
        // The conversation on screen is NOT in the gateway's live session
        // table: its runtime was reaped (WS detach / TTL / LRU) or the
        // gateway process restarted. The transcript still shows it, but
        // every runtime-scoped RPC would 4001. Re-attach via the stored id —
        // the gateway's documented recovery — so the next send, the Stop
        // button, and the status dot all work again. Silent: no spinner, no
        // scroll jump, no banner. Throttled so a stored session the gateway
        // can no longer resume cannot spin RPCs on every reconcile.
        unawaited(_recoverStaleActiveSession(_activeStoredSessionId!));
      }
      if (!_disposed) notifyListeners();
    } catch (_) {
      // Best-effort; the next poll retries.
    }
    // Event-driven reconciliation: a turn that just ended on ANY client
    // wrote the session DB, so the reconcile sees it on this broadcast.
  }

  /// Reset the tracked-status state when the active session identity changes.
  void _resetTrackedStatus() {
    _activeSessionSeenLive = false;
    _lastGatewayStatus = '';
    _compacting = false;
    // Context occupancy is per conversation.
    _context = ContextUsage.unknown;
    // A parked clarify/approval belongs to the OUTGOING session.
    _clarifyAnswers.clear();
    // Reasoning/fast are SESSION-scoped: a different conversation may have a
    // different override, so force a re-read of the new session's values.
    _modelConfigLoaded = false;
    _reasoningEffort = '';
    _fastMode = '';
    _reasoningTurnRollPending = false;
    // The live-reasoning flag is runtime state of the OUTGOING session's
    // runtime. Until the new one confirms it, the next send re-writes it.
    _invalidateReasoningFlag();
    // Task lists, delegations and side work belong to the conversation that
    // was just left, not the one being opened.
    _clearActivityState();
    // Whether the host serves `process.list` is re-probed per conversation
    // rather than carried over: a gateway can be replaced between attachments,
    // and one conversation's answer says nothing about another's.
    _processListUnsupported = false;
    _processListFailures = 0;
    _processHostTotal = null;
    _processHostRunning = null;
    _processOverflow = 0;
    _processTrailingRead = false;
    _processPollCount = 0;
    // Same re-probe for the child roster: one runtime's `-32601` must not
    // silence the read forever, and one conversation's answer says nothing about
    // the next one's.
    _subagentListUnsupported = false;
    _subagentListFailures = 0;
    // Deliberately NOT reset. `_subagentReadSeq`/`_subagentAppliedSeq` are
    // ordering tokens, not tallies: a read issued before this boundary can
    // still be in flight and keeps its token, so zeroing the pair lets that
    // stale answer apply last and raise the applied watermark above every
    // genuine read that follows. The roster then silently stops updating for
    // the rest of the conversation while diagnostics keep counting reads. Same
    // reason the process panel never resets its own pair.
  }

  /// Submit a message. Returns true when it reached the gateway (including
  /// the busy-queued / steered / redirected mid-turn statuses) and false when
  /// it did not — in which case the optimistic transcript entry is removed
  /// (no ghost message) and the status line carries the failure.
  ///
  /// A 4001 ("session not found") on the first attempt is not a user-facing
  /// error: it means the runtime id went stale (the gateway reaped it after a
  /// WS detach, an idle TTL, or LRU eviction) and the documented recovery is
  /// `session.resume` on the STORED id (server.py `_sess_nowait`). We re-attach
  /// silently and retry ONCE so a send after a background disconnect lands
  /// instead of failing. A second failure is surfaced.
  /// Send [text] to the active session. When [asQueue] is set, the
  /// `queued: true` flag is passed so the gateway admits it to the FIFO as a
  /// "run after" message (`/queue`) that must never become a live correction of
  /// a running turn. A plain mid-turn send (no flag) is routed by the session's
  /// /busy mode: on a canonical gateway the mode is applied CLIENT-side (round
  /// 73) via session.steer / session.redirect, because prompt.submit always
  /// admits mid-turn text to the FIFO with status queued regardless of the
  /// mode; a legacy sidecar applies the mode server-side on the bare submit.
  Future<bool> send(String text, {bool asQueue = false}) async {
    // A send made while a queued message is loaded for editing UPDATES that
    // entry instead of starting a turn. This is what "change it before it
    // commits" means in practice: the message was never sent, so there is
    // nothing to retract. Clearing the box drops the entry.
    final editingQueued = _editingQueuedId;
    if (editingQueued != null) {
      _editingQueuedId = null;
      final edited = text.trim();
      if (edited.isEmpty) {
        removeQueuedPrompt(editingQueued);
      } else {
        updateQueuedPrompt(editingQueued, edited);
      }
      return true;
    }
    if (_sending) return false;
    _sending = true;
    _notify();
    try {
      return await _sendWithAttachments(text, asQueue: asQueue);
    } catch (e) {
      _fail(_shortError(e));
      return false;
    } finally {
      _sending = false;
      _notify();
    }
  }

  Future<bool> _sendWithAttachments(String text,
      {required bool asQueue}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty && pendingAttachments.isEmpty) return false;
    if (_client.state != GwConnectionState.open) {
      _connectError = 'Not connected';
      notifyListeners();
      return false;
    }
    // Ensure a session exists (draft -> real on first prompt).
    final sid = await _ensureSession();
    if (sid == null || sid.isEmpty || _disposed) return false;
    final generation = _attachGen;
    for (final image in List<PendingAttachment>.of(_queuedImages.values)) {
      final ref =
          await attachImageBytes(image.bytes!, filename: image.filename);
      if (_disposed || generation != _attachGen || sid != _activeSessionId) {
        return false;
      }
      if (!_pendingAttachments.contains(ref)) return false;
      _queuedImages.remove(image.ref);
    }
    // Prepend file refs so the agent can resolve staged workspace files.
    final fileRefs =
        _pendingAttachments.where((r) => r.startsWith('@file:')).join(' ');
    final fullText = fileRefs.isEmpty ? trimmed : '$fileRefs $trimmed'.trim();
    // Round 73: on a canonical gateway the /busy mode is applied CLIENT-side.
    // prompt.submit always admits mid-turn text to the FIFO with status queued
    // regardless of the mode, so steer/interrupt must instead go through the
    // session.steer / session.redirect correction verbs, fenced by the running
    // execution generation. A legacy sidecar applies the mode server-side and
    // keeps the bare submit below. Controls are text-only: any attachment
    // mid-turn is admitted as a queued prompt instead.
    final turnWasRunning = _streaming;
    // One identity per logical send, reused if a safe control refusal re-admits
    // the same text via prompt.submit (never a second id, never a drop).
    final submissionId =
        's${DateTime.now().microsecondsSinceEpoch}-${++_submitSeq}';
    if (_canonical &&
        turnWasRunning &&
        !asQueue &&
        _busyInputMode != null &&
        _busyInputMode != 'queue' &&
        _pendingAttachments.isEmpty) {
      final routed = await _sendBusyControl(fullText, submissionId);
      if (routed != null) return routed;
      // routed == null: the gateway safely refused delivery (rejected +
      // delivered:false at this generation). Fall through and re-admit the SAME
      // text via prompt.submit with the SAME submission_id.
    }
    // Track the optimistic row by IDENTITY: the stale-runtime recovery below
    // rehydrates the transcript (dropping it), and the failure path must be
    // able to remove exactly this row — never a look-alike.
    // The row carries its attachment refs as DATA (issue #33): the gateway
    // still receives the full text with `@file:` refs, but the transcript
    // renders the refs as a thumbnail/chip instead of raw tokens, and an
    // image - which never appears in the text at all - gets a visible trace.
    final extracted = ChatMessage.extractAttachmentRefs(fullText);
    final optimistic = ChatMessage(
        role: 'user',
        text: extracted.text,
        time: DateTime.now(),
        attachments: [
          ...extracted.refs,
          // Image refs are not part of the text; they live in the pending
          // attachment set until the gateway stages them.
          for (final ref in _pendingAttachments)
            if (!ref.startsWith('@file:') && !extracted.refs.contains(ref))
              '@image:$ref',
        ]);
    _messages.add(optimistic);
    _streaming = true;
    _statusLine = 'Thinking…';
    _syncProcessPolling();
    notifyListeners();
    // Snapshot the attachment refs being submitted so we remove ONLY these
    // after success — not refs added by a concurrent attach while in flight.
    final snapshot = List<String>.from(_pendingAttachments);
    Object? failure;

    // Pin the conversation THIS send belongs to. Recovery must never re-read
    // the active session after an await: if the user switches conversations
    // while the submit is in flight, recovering against the new one would
    // execute this text in a conversation it was not written for.
    // The send's TARGET, not a generation counter: the stale-runtime recovery
    // is itself a selection transition (it re-attaches this conversation), so a
    // generation comparison would mistake the store's own recovery for the user
    // switching away and discard a send that actually succeeded.
    final sendStored = _activeStoredSessionId;
    final sendSid = _activeSessionId;
    // A canonical admission REQUIRES an identity: `prompt.submit` refuses a
    // payload with neither `submission_id` nor `input_id` as invalid_params
    // before the turn is admitted (`gateway/session_controls.py::submission`).
    // submissionId was minted above (one per logical send) and is reused by the
    // stale-runtime retry and by a safe control-refusal re-admit, so a retry
    // replays the admission instead of running the same text twice.
    final imageAttachments = <Map<String, dynamic>>[
      for (final ref in snapshot)
        if (!ref.startsWith('@file:') &&
            (_attachmentDetails[ref]?.mime ?? '').isNotEmpty)
          {'path': ref, 'mime': _attachmentDetails[ref]!.mime!},
    ];
    // The reasoning sink is wired PER TURN from the live session object, and
    // the runtime this app attached to can go stale between turns (idle reap +
    // the silent re-resume below hands back a different sid). Re-assert the
    // session flag whenever the last write is not confirmed, or the turn runs
    // with no sink and the trace only shows up when the durable rows land.
    //
    // The guard is SYNCHRONOUS on purpose. An unconditional `await` here puts a
    // microtask between the caller and `prompt.submit`, and a `/queue` sent
    // while idle reaches its admission in the same turn of the event loop; the
    // hop is invisible to a user and invisible to a test that asserts the
    // admission landed. When the flag is already confirmed, send() must not
    // become any more asynchronous than it was.
    if (!reasoningFlagConfirmed) {
      await _ensureSessionReasoningFlagBeforeTurn();
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final res = await _client.request('prompt.submit', {
          'session_id': _activeSessionId,
          'text': fullText,
          if (_canonical) 'submission_id': submissionId,
          if (asQueue) 'queued': true,
          if (_canonical && imageAttachments.isNotEmpty)
            'attachments': imageAttachments,
        });
        // Remove only the snapshotted refs; refs added during submit survive.
        for (final ref in snapshot) {
          _removeAttachment(ref);
        }
        // Keep the process alive while the turn streams in the background and
        // refresh the keep-alive notification so the user sees work in
        // progress.
        unawaited(_fg.start(
            title: 'Hermes is working',
            text: 'A turn is running on your gateway.'));
        // A send made while a turn is already running does NOT error: it is
        // admitted to the FIFO. A canonical prompt.submit always answers
        // "queued" (the client routes steer/interrupt via the correction verbs
        // instead, round 73); a legacy sidecar applies the busy mode server-side
        // and may answer "queued", "steered", or "redirected". Reflect which
        // happened so the user knows the mid-turn send took effect.
        // (Re-assert `_streaming`: the stale-runtime recovery above runs a
        // session.resume, and a resume resets the turn flags — without this
        // a recovered send would land with no working indicator and no Stop
        // button.)
        // The turn belongs to the conversation that sent it. Do not paint a
        // working indicator (or a status line) onto a conversation the user
        // switched to while this request was in flight.
        if (!_isSameSendTarget(sendStored, sendSid)) return true;
        final queuedStatus = (res['status'] ?? '').toString();
        if (queuedStatus == 'queued' && pausedOnLostTurn) {
          // The gateway ADMITTED this message and will not run it: the drain
          // refuses the whole FIFO while a lost turn sits at its head
          // (`session_authority.py`). Promising that it "will run when the
          // current turn finishes" is false, and painting a working indicator
          // over a conversation that cannot run is the exact state this round
          // exists to fix.
          _streaming = false;
          _statusLine = 'Queued behind a lost turn — discard it to continue';
          // The keep-alive notification said "a turn is running" on the way out.
          // Once the host's own answer says nothing can run, put the true state
          // on it rather than leaving a working claim on the notification bar.
          unawaited(_fg.start(
              title: 'Hermes is paused',
              text: 'A turn was lost when the gateway restarted. Discard it to '
                  'continue.'));
          if (!_disposed) notifyListeners();
          return true;
        }
        _streaming = true;
        final status = queuedStatus;
        if (status == 'steered') {
          _statusLine = 'Steer queued — arrives after the next tool call';
          // Sidecar parity: the legacy host applied the steer server-side and
          // answered steered. Same ACK-driven strip as the canonical path.
          _notePendingSteer(fullText, sendStored ?? '', _execGen ?? 0);
        } else if (status == 'redirected') {
          _statusLine = 'Turn redirected';
        } else if (status == 'queued') {
          _statusLine = 'Queued — will run when the current turn finishes';
          // The keep-alive notification was written on the way out and claimed
          // "a turn is running on your gateway". This send was admitted BEHIND
          // the turn that is actually running, and if the user is looking at
          // their phone's notification shade that is the sentence they read
          // most, so it has to describe what this message is doing.
          unawaited(_fg.start(
              title: 'Message queued',
              text: 'Hermes is finishing the current turn first.'));
        } else {
          // "streaming" (fresh turn) — keep the thinking indicator, and mark
          // the turn boundary so the reasoning counters roll at this turn's
          // first `message.start` rather than at submit time.
          _statusLine = 'Thinking…';
          _reasoningTurnRollPending = true;
        }
        if (!_disposed) notifyListeners();
        return true;
      } catch (e) {
        failure = e;
        // A reply that arrives after the user moved to a DIFFERENT conversation
        // belongs to the earlier one: surface the failure rather than executing
        // this text somewhere it was not written for.
        if (!_isSameSendTarget(sendStored, sendSid)) rethrow;
        final stored = sendStored;
        // 4001 carries two opposite meanings and only one is worth a recovery.
        // The sidecar answers 4001 "session not found" for a reaped runtime: the
        // fix is to re-resume on the STORED id and submit again. The canonical
        // dispatcher answers 4001 invalid_params when our own payload fails its
        // closed contract — re-resuming fixes nothing and resending a refused
        // prompt risks running a turn twice.
        final staleRuntime = e is GatewayError &&
            e.code == 4001 &&
            !e.isParamRefusal &&
            attempt == 0 &&
            stored != null &&
            stored.isNotEmpty;
        if (staleRuntime) {
          await _recoverStaleActiveSession(stored);
          if (!_disposed &&
              _client.state == GwConnectionState.open &&
              _activeSessionId != null &&
              _activeSessionId!.isNotEmpty) {
            // The recovery rehydrated the transcript from the gateway, which
            // does not contain this prompt (the submit was rejected, never
            // stored) — put the optimistic row back for the retry so the
            // user's message stays on screen.
            if (!_messages.contains(optimistic)) _messages.add(optimistic);
            continue; // retry once with the fresh runtime id
          }
        }
        break;
      }
    }

    // A failed submit must NOT leave the optimistic user message in the
    // transcript (a ghost the gateway never saw). The composer text is
    // already cleared, so the view learns of the failure through this return
    // value and restores the draft.
    _messages.remove(optimistic);
    _streaming = false;
    _fail(_shortError(failure ?? 'Send failed'));
    if (!_disposed) notifyListeners();
    return false;
  }

  /// Request a hard stop of the active turn (`session.interrupt`).
  ///
  /// Returns true when the gateway accepted the request. The gateway clears
  /// the turn's `running` flag on interrupt, so a follow-up authoritative
  /// status poll confirms the UI returns to idle — this is what makes the
  /// Stop button *do something* instead of being a dead no-op.
  Future<bool> interrupt() async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return false;
    if (_client.state != GwConnectionState.open) return false;
    _interrupting = true;
    _notify();
    var ok = false;
    // The authority fences a Stop by execution generation:
    // `session_authority.py::interrupt` raises `stale_generation` unless the
    // param matches the live handle exactly, so a bare `{session_id}` interrupt
    // is refused outright. Send the generation the last snapshot reported; if
    // the gateway calls that value stale, the ONE honest repair is to re-read a
    // snapshot and retry with what it says now — never retry blindly.
    Future<void> attempt(int? generation) =>
        _client.request('session.interrupt', {
          'session_id': _activeSessionId ?? sid,
          if (generation != null) 'execution_generation': generation,
        });
    try {
      await attempt(_execGen);
      ok = true;
    } catch (e) {
      final data = e is GatewayError ? e.data : null;
      final stale = e is GatewayError &&
          (e.message == 'stale_generation' ||
              (data is Map && data['reason'] == 'stale_generation'));
      if (!stale || _disposed) {
        ok = false;
      } else {
        try {
          // Silent: this is plumbing to recover a fenced verb, not a user
          // navigation, and it must not yank the reader's scroll position.
          await resumeSession(_activeStoredSessionId ?? sid, silent: true);
          await attempt(_execGen);
          ok = true;
        } catch (_) {
          ok = false;
        }
      }
    }
    _interrupting = false;
    _notify();
    if (ok) {
      // Settle the transcript immediately: the user just stopped the turn, so
      // the row it aborted must not keep saying "Hermes is working…" (nor keep
      // its reasoning trace spinning) until a poll happens to land. The poll
      // below then confirms against the authoritative status, and re-marks the
      // session working if the interrupt did not actually take.
      _sealPendingTranscript();
      _streaming = false;
      _statusLine = '';
      _lastStatusPollAt = 0;
      unawaited(reconcileActiveTurnStatus());
    }
    return ok;
  }

  // ── Retiring an admission the host is stuck on ──────────────────────
  //
  /// Discard the turn the gateway lost across an owner restart, so the queue
  /// behind it can run again (`prompt.resolve_unknown`).
  ///
  /// This is the phone's equivalent of Hermes Desktop's Discard
  /// (`ui-tui/src/hooks/useQueue.ts::cancelServerRow`). It is never automatic:
  /// the gateway makes acknowledging a lost turn an operator decision (its own
  /// docstring: "Never requeues the lost input"), and the ACP adapter posts a
  /// notice telling the human to `/discard` instead of resolving it
  /// (`tests/acp_adapter/test_acp_reattach_unknown_notice.py`). An app that
  /// "helpfully" resolved it would quietly delete a turn the user may well want
  /// to send again, which is exactly the input the gateway is asking for.
  Future<bool> discardLostAdmission({String? admissionId}) =>
      _retireAdmission(admissionId: admissionId, resolveUnknown: true);

  /// Withdraw one of the user's own queued rows (`prompt.cancel`, i.e.
  /// `PromptCancelParams`). Only a `queued` row is cancellable:
  /// `_admission_store.py::cancel_session_input` refuses an `unknown` row with
  /// `unknown_execution`, so a row that went lost between the read and the tap
  /// is re-triaged to the resolve verb rather than reporting the gateway's word.
  Future<bool> cancelServerAdmission(String admissionId) =>
      _retireAdmission(admissionId: admissionId, resolveUnknown: false);

  ServerPendingAdmission? _pendingRow(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final row in _serverPending ?? const <ServerPendingAdmission>[]) {
      if (row.admissionId == id) return row;
    }
    return null;
  }

  void _dropPendingRow(String id) {
    final list = _serverPending;
    if (list == null) return;
    _serverPending = list.where((r) => r.admissionId != id).toList();
    _notify();
  }

  /// The pause is over when the host says it is: either this reply, or the next
  /// `session.info`/resume whose `pending` no longer lists the row.
  void _afterRetiredAdmission(String id) {
    _dropPendingRow(id);
    for (final key in _gatewayNotices.keys.toList()) {
      if (key.startsWith('lost-') && key.endsWith(id)) {
        _gatewayNotices.remove(key);
        _noticeTimers.remove(key)?.cancel();
      }
    }
    // Resolving a lost turn writes an assistant boundary row into the durable
    // transcript saying the turn was lost and can be sent again
    // (`_admission_owner.py`), and bumps the revision. Pull it, so the user can
    // see what the discard actually did rather than watching a row vanish.
    // Arm the pending signal FIRST: this pull clears it when it runs, and if it
    // bails (a load in flight, a turn that just started) the flag is what keeps
    // the signal alive for `_finishTurn`/resume to retry.
    _sessRefreshPending = true;
    unawaited(_refreshActiveFromHistory());
    _lastStatusPollAt = 0;
    unawaited(reconcileActiveTurnStatus());
  }

  Future<bool> _retireAdmission({
    required String? admissionId,
    required bool resolveUnknown,
  }) async {
    var sid = _activeSessionId;
    if (sid == null || sid.isEmpty) return false;
    if (_client.state != GwConnectionState.open) {
      _fail('Not connected, so that turn could not be discarded.');
      return false;
    }
    if (_retiringAdmission) return false;
    // Resolve the row at TAP TIME from this store's own answer, never from a
    // copy the widget captured: rows settle and move, and a stale copy would
    // present a stale fence.
    var row = resolveUnknown
        ? (admissionId == null ? lostAdmission : _pendingRow(admissionId))
        : _pendingRow(admissionId);
    if (row == null && resolveUnknown && _serverPending != null) {
      // The card on screen may predate a discard made on another client. One
      // silent re-read decides that; a card for a row the host no longer holds
      // is itself a lie and goes away.
      await resumeSession(_activeStoredSessionId ?? sid, silent: true);
      sid = _activeSessionId ?? sid;
      row = admissionId == null ? lostAdmission : _pendingRow(admissionId);
      if (row == null) return false;
    }
    if (row == null) return false;
    if (!resolveUnknown && !row.queued && !row.lost) {
      // A `started` row is a live turn: interrupting it is what Stop is for.
      _fail('That turn is running. Use Stop to interrupt it.');
      return false;
    }
    _retiringAdmission = true;
    _notify();
    var ok = false;
    try {
      ok = row.lost
          ? await _resolveUnknownRow(sid, row)
          : await _cancelQueuedRow(sid, row);
    } finally {
      if (!_disposed) {
        _retiringAdmission = false;
        _notify();
      }
    }
    return ok;
  }

  Future<bool> _resolveUnknownRow(String sid, ServerPendingAdmission row,
      {bool retried = false}) async {
    final fence = row.executionGeneration;
    if (fence == null) {
      // The handler fences on an int (`session_controls.py::resolve_unknown`).
      // Sending a guess buys a refusal and tells the user nothing.
      _showNotice(GatewayNotice(
        key: 'lost-fence-${row.admissionId}',
        text: 'This app has not been told which turn was lost, so it cannot '
            'discard it.',
        detail: 'Reopen the conversation, or discard it in Hermes Desktop.',
        level: 'warn',
      ));
      _notify();
      return false;
    }
    try {
      await _client.request('prompt.resolve_unknown', {
        'session_id': sid,
        'admission_id': row.admissionId,
        'execution_generation': fence,
      });
      _afterRetiredAdmission(row.admissionId);
      return true;
    } catch (e) {
      return await _retireRefusal(e, sid, row,
          retried: retried, asResolve: true);
    }
  }

  Future<bool> _cancelQueuedRow(String sid, ServerPendingAdmission row,
      {bool retried = false}) async {
    try {
      await _client.request('prompt.cancel',
          {'session_id': sid, 'admission_id': row.admissionId});
      _afterRetiredAdmission(row.admissionId);
      return true;
    } catch (e) {
      // The row went lost between the read and the tap. The answer the user
      // needs is the resolve verb, not the gateway's internal reason word.
      if (e is GatewayError && e.refusalReason == 'unknown_execution') {
        await resumeSession(_activeStoredSessionId ?? sid, silent: true);
        final fresh = _pendingRow(row.admissionId);
        if (fresh == null) {
          _dropPendingRow(row.admissionId);
          return false;
        }
        if (fresh.lost) {
          return _resolveUnknownRow(_activeSessionId ?? sid, fresh,
              retried: retried);
        }
      }
      return await _retireRefusal(e, sid, row,
          retried: retried, asResolve: false);
    }
  }

  Future<bool> _retireRefusal(Object e, String sid, ServerPendingAdmission row,
      {required bool retried, required bool asResolve}) async {
    final code = e is GatewayError ? e.code : null;
    final reason = e is GatewayError ? e.refusalReason : '';
    final word = e is GatewayError ? e.message : '';
    if (code == -32601 || word.contains('unknown method')) {
      // An owner that predates the verb (or the legacy sidecar half). The
      // control stays up: the user still has to be told where the escape is.
      _showNotice(GatewayNotice(
        key: 'lost-noverb-${row.admissionId}',
        text: 'This gateway will not let the phone discard that turn.',
        detail: 'Discard it in Hermes Desktop, or run '
            '`hermes sessions discard` on the gateway machine.',
        level: 'warn',
      ));
      _notify();
      return false;
    }
    if (reason == 'stale_generation') {
      if (retried) {
        _fail('That turn changed while this app was discarding it. '
            'Try again in a moment.');
        return false;
      }
      // Mirror interrupt(): the one honest repair for a refused fence is to
      // re-read a snapshot and retry with what it says NOW, never to retry the
      // same value.
      await resumeSession(_activeStoredSessionId ?? sid, silent: true);
      final fresh = _pendingRow(row.admissionId);
      if (fresh == null) {
        _dropPendingRow(row.admissionId);
        return false;
      }
      if (fresh.started) {
        _fail('That turn is running now.');
        return false;
      }
      return fresh.lost
          ? await _resolveUnknownRow(_activeSessionId ?? sid, fresh,
              retried: true)
          : await _cancelQueuedRow(_activeSessionId ?? sid, fresh,
              retried: true);
    }
    if (reason == 'not_found') {
      _dropPendingRow(row.admissionId);
      _showNotice(GatewayNotice(
        key: 'lost-gone-${row.admissionId}',
        text: 'That turn has already finished or gone away.',
        level: 'info',
      ));
      _notify();
      return false;
    }
    // permission_denied, invalid_params, or a transport failure: keep the card
    // (the user still needs the control) and say why in the gateway's words.
    _fail(asResolve
        ? 'Could not discard the lost turn${reason.isEmpty ? '' : ': $reason'}'
        : 'Could not cancel that message${reason.isEmpty ? '' : ': $reason'}');
    return false;
  }

  // ── Slash commands ─────────────────────────────────────────────────

  /// Complete a `/…` token. [text] is the raw composer text under the cursor.
  /// Resolves the item list (`{text, display, meta, kind}`) and the `replace_from`
  /// offset so the UI can swap just the token.
  Future<Map<String, dynamic>> completeSlash(String text) async {
    try {
      return await _client.request('complete.slash', {'text': text});
    } catch (_) {
      return {'items': const <Map<String, dynamic>>[]};
    }
  }

  /// Execute a slash command in the active session (e.g. `/compress`, `/model`)
  /// and resolve the human output text (or an error message). Kept as a thin
  /// string API on top of [execSlashDispatch] for callers that don't care
  /// about the structured directive.
  Future<String> execSlash(String command) async {
    final d = await execSlashDispatch(command);
    return d.display;
  }

  /// Composer prefill staged by a `prefill` dispatch (e.g. `/undo` hands the
  /// backed-up message back for editing instead of resubmitting it).
  String? _composerPrefill;

  /// Take and clear the staged composer prefill, if any.
  String? takeComposerPrefill() {
    final p = _composerPrefill;
    _composerPrefill = null;
    return p;
  }

  /// Alias-expansion depth guard (a misconfigured alias loop must not spin).
  int _aliasDepth = 0;

  /// Inject [text] into the RUNNING turn through a busy correction verb.
  ///
  /// [verb] is `session.steer` (steer mode) or `session.redirect` (interrupt
  /// mode). Both are fenced by the execution generation of the live claim; a
  /// missing or stale generation is refused before anything is delivered, and a
  /// `stale_generation` refusal triggers ONE silent re-resume then a retry at
  /// the generation actually running.
  ///
  /// This is the CLIENT-side application of the /busy mode (round 73): a
  /// canonical `prompt.submit` always admits mid-turn text to the FIFO with
  /// status `queued` regardless of the mode, so steer/interrupt must go through
  /// these correction verbs instead. A legacy sidecar applies the mode
  /// server-side and never reaches this path. Never throws.
  Future<_BusyControlResult> _steerRunning(String text,
      {String verb = 'session.steer'}) async {
    if (!_canonical) {
      return const _BusyControlResult(_BusyControlKind.unsupported);
    }
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) {
      return const _BusyControlResult(_BusyControlKind.unsupported);
    }
    final stored = _activeStoredSessionId ?? sid;
    if (_execGen == null) await resumeSession(stored, silent: true);

    // Both verbs are written as literal call sites with literal param maps so
    // the static contract guard (test/contract_parity_test.dart) can vet each
    // against the gateway's declared key set. Controls are text-only: exactly
    // session_id, text, execution_generation.
    Future<Map<String, dynamic>> attempt(int generation) {
      if (verb == 'session.redirect') {
        return _client.request('session.redirect', {
          'session_id': sid,
          'text': text,
          'execution_generation': generation,
        });
      }
      return _client.request('session.steer', {
        'session_id': sid,
        'text': text,
        'execution_generation': generation,
      });
    }

    _BusyControlResult outcome(Map<String, dynamic> res, int generation) {
      final status = (res['status'] ?? '').toString();
      if (status == 'queued' || status == 'redirected') {
        // Acceptance evidence: the turn took the correction. It creates no
        // admission row and no push event, so the strip is its only mid-turn
        // trace until the post-turn history refresh replays it.
        _notePendingSteer(text, stored, generation);
        return const _BusyControlResult(_BusyControlKind.accepted);
      }
      // A rejection carrying delivered:false AT THIS generation is the safe
      // receipt: nothing was followed, so the caller may re-admit the text.
      if (status == 'rejected' &&
          res['delivered'] == false &&
          res['execution_generation'] == generation) {
        return const _BusyControlResult(_BusyControlKind.rejectedUndelivered);
      }
      return const _BusyControlResult(_BusyControlKind.refused);
    }

    _BusyControlResult refused(GatewayError e) {
      final reason = _refusalReason(e);
      if (reason == 'unknown_method' || reason == 'unsupported_control') {
        return const _BusyControlResult(_BusyControlKind.unsupported);
      }
      return const _BusyControlResult(_BusyControlKind.refused);
    }

    try {
      final generation = _execGen;
      if (generation == null) {
        return const _BusyControlResult(_BusyControlKind.refused);
      }
      return outcome(await attempt(generation), generation);
    } on GatewayError catch (e) {
      if (_refusalReason(e) != 'stale_generation') return refused(e);
      // The claim advanced since the last snapshot. Re-read it ONCE, then send
      // the correction against the generation that is actually running.
      await resumeSession(stored, silent: true);
      final generation = _execGen;
      if (generation == null) {
        return const _BusyControlResult(_BusyControlKind.refused);
      }
      try {
        return outcome(await attempt(generation), generation);
      } on GatewayError catch (e2) {
        return refused(e2);
      }
    } catch (_) {
      return const _BusyControlResult(_BusyControlKind.ambiguous);
    }
  }

  /// Route a plain mid-turn send through the /busy correction verb (round 73).
  ///
  /// Returns true when the text was accepted into the running turn (the
  /// pending-steer strip shows it) or safely held in the editable queue; false
  /// when the reply was ambiguous (the caller restores the draft; a control is
  /// never replayed after an ambiguous reply); and null when the gateway safely
  /// refused delivery (`rejected` + `delivered:false`): the caller re-admits the
  /// SAME text via `prompt.submit` with the SAME [submissionId], never dropping
  /// it. Mirrors the desktop's `submissionCore` control settlement.
  Future<bool?> _sendBusyControl(String text, String submissionId) async {
    final verb =
        _busyInputMode == 'steer' ? 'session.steer' : 'session.redirect';
    final result = await _steerRunning(text, verb: verb);
    switch (result.kind) {
      case _BusyControlKind.accepted:
        if (verb == 'session.redirect') _statusLine = 'Turn redirected';
        if (!_disposed) notifyListeners();
        return true;
      case _BusyControlKind.rejectedUndelivered:
        // Safe receipt: re-admit via prompt.submit with the same submission_id.
        return null;
      case _BusyControlKind.unsupported:
      case _BusyControlKind.refused:
        // Nothing live could take it (or the host has no verb): hold it in the
        // editable queue for after this turn, never as a second live control.
        enqueuePrompt(text);
        return true;
      case _BusyControlKind.ambiguous:
        _statusLine = 'Could not send that message';
        if (!_disposed) notifyListeners();
        return false;
    }
  }

  /// Handle the client-side slash commands locally.
  ///
  /// The gateway refuses these for a shared session on purpose
  /// (`unsupported_command`): `/new`, `/reset`, `/stop`, `/compact`, `/model`,
  /// `/queue`, `/clear` and `/exit` act on the viewer, not on the session's
  /// agent. Returns null for a command the gateway should run.
  Future<SlashDispatch?> _localSlash(String cmd) async {
    final trimmed = cmd.trim();
    final head = trimmed.split(RegExp(r'\s+')).first.toLowerCase();
    final arg = trimmed.length > head.length
        ? trimmed.substring(head.length).trim()
        : '';
    switch (head) {
      case '/new':
      case '/reset':
        await createSession();
        return const SlashDispatch(type: 'exec', output: '');
      case '/stop':
        final stopped = await interrupt();
        return SlashDispatch(
            type: 'exec', output: stopped ? 'Stopped.' : 'Nothing is running.');
      case '/compact':
      case '/compress':
        final msg = await compressSession();
        return SlashDispatch(type: 'exec', output: msg ?? 'Compressed.');
      case '/steer':
        if (arg.isEmpty) {
          return const SlashDispatch(
              type: 'exec', output: 'Usage: /steer <message>');
        }
        if (!_streaming) {
          final ok = await send(arg);
          return SlashDispatch(
              type: 'exec',
              output: ok
                  ? 'No turn was running; sent as the next turn.'
                  : (statusLine.isEmpty
                      ? 'Could not send that message'
                      : statusLine));
        }
        // A running turn takes a correction through the client-side busy verb
        // (round 73): a canonical prompt.submit always admits mid-turn text to
        // the FIFO, so /steer must go through session.steer to reach the turn.
        final outcome = await _steerRunning(arg);
        if (outcome.accepted) {
          return const SlashDispatch(
              type: 'exec', output: 'Steered into the running turn.');
        }
        // Nothing live could take it: hold it for after this turn, never as a
        // second live correction.
        enqueuePrompt(arg);
        return SlashDispatch(
            type: 'exec',
            output: outcome.kind == _BusyControlKind.unsupported
                ? 'This gateway cannot steer a running turn; queued for after it.'
                : 'The running turn could not take a steer; queued for after it.');
      case '/queue':
      case '/q':
        if (arg.isEmpty) {
          return const SlashDispatch(
              type: 'exec', output: 'Usage: /queue <message>');
        }
        // Held in the app's editable queue (round 41): it runs after the
        // current turn with `queued: true`, never as a live correction.
        enqueuePrompt(arg);
        return const SlashDispatch(type: 'exec', output: 'Queued.');
      case '/model':
        if (arg.isEmpty) {
          return const SlashDispatch(
              type: 'exec',
              output: 'Open Settings to pick a model for this conversation.');
        }
        final r = await setModel(arg);
        return SlashDispatch(type: 'exec', output: r.message);
      case '/clear':
        return const SlashDispatch(
            type: 'exec', output: 'Use /new to start a fresh conversation.');
      case '/exit':
      case '/quit':
        return const SlashDispatch(
            type: 'exec', output: 'Close the app to exit.');
      default:
        return null;
    }
  }

  /// A slash refusal in words a person can act on.
  ///
  /// `unsupported_command` means the command is terminal-only or client-local;
  /// the gateway may attach the exact replacement (`data.detail`). A bare
  /// "slash.exec: unsupported_command" told the user nothing.
  String _slashError(GatewayError e) {
    if (_refusalReason(e) == 'unsupported_command') {
      final d = e.data;
      final detail = d is Map ? (d['detail'] ?? '').toString() : '';
      if (detail.isNotEmpty) return detail;
      return 'That command runs in the Hermes terminal, not in this app.';
    }
    return _shortError(e);
  }

  /// Execute a slash command AND apply the directive it returns.
  ///
  /// `slash.exec` answers plain `{output: ...}` for worker-executed commands,
  /// but the pending-input built-ins (`/queue`, `/steer`, `/retry`, `/goal`,
  /// `/undo`, …) return a STRUCTURED directive the client must act on — this
  /// is what makes `/queue` and mid-turn commands actually work. Mirrors the
  /// desktop's `parseCommandDispatch` handling:
  ///   - `send`/`skill`: submit `message` as a prompt. Works mid-turn: the
  ///     gateway busy-queues it (`prompt.submit` → `{status: queued}`).
  ///   - `prefill`: stage `message` into the composer ([takeComposerPrefill]).
  ///   - `alias`: re-execute the target command.
  ///   - `exec`: display-only (returned for the snackbar).
  Future<SlashDispatch> execSlashDispatch(String command) async {
    final sid = _activeSessionId;
    final cmd = command.trim();
    if (sid == null || sid.isEmpty || cmd.isEmpty) {
      return SlashDispatch(
          type: 'exec', output: cmd.isEmpty ? '' : 'No active session');
    }
    // Commands that act on the CLIENT, not the session. A shared gateway
    // session refuses these by design (`unsupported_command`): opening a
    // conversation, stopping the local view, compressing this session or
    // picking its model are the app's job. Sending them through `slash.exec`
    // is what showed the bare unsupported-command error.
    final local = await _localSlash(cmd);
    if (local != null) return local;
    // /yolo never goes through the slash worker. The worker's toggle lives in
    // ITS process, and nothing verified the live session's flag afterwards —
    // the banner only moved if an unrelated session.info happened to arrive,
    // which is half of "/yolo is an inconsistent experience". Route it
    // through the gateway's verified path instead: `config.set {key:'yolo',
    // session_id}` (_set_yolo) toggles the SESSION flag, answers with the
    // computed '1'/'0', and emits the session.info echo. Exactly what the
    // desktop does when it maps /yolo to its status-bar control.
    final headTok = cmd.split(RegExp(r'\s+')).first.toLowerCase();
    if (headTok == '/yolo') {
      final arg = cmd.length > headTok.length
          ? cmd.substring(headTok.length).trim()
          : '';
      await _toggleSessionYolo(sid, arg);
      return const SlashDispatch(type: 'exec', output: '');
    }
    Map<String, dynamic> res;
    try {
      res = await _client
          .request('slash.exec', {'session_id': sid, 'command': cmd});
    } on GatewayError catch (e) {
      return SlashDispatch(type: 'exec', output: _slashError(e));
    } catch (e) {
      return SlashDispatch(type: 'exec', output: _shortError(e));
    }
    final d = _parseSlashDispatch(res);
    await _applySlashDispatch(d, originalCommand: cmd);
    // Goal commands (`/goal <text>`, `/goal pause|resume|status|clear`) mutate
    // the persistent goal; re-read the canonical state so the bar updates
    // immediately without waiting for the next turn to end.
    if (cmd.trimLeft().toLowerCase().startsWith('goal')) {
      unawaited(refreshGoal());
    }
    // /busy changes the client-side routing mode; re-read it so the next
    // mid-turn send routes by the new mode without waiting for a re-attach.
    if (headTok == '/busy') {
      unawaited(refreshBusyInputMode());
    }
    return d;
  }

  /// Parse a `slash.exec` result into a [SlashDispatch]. Plain
  /// `{output: ...}` (worker-executed commands) becomes a display-only `exec`.
  static SlashDispatch _parseSlashDispatch(Map<String, dynamic> res) {
    final type = (res['type'] ?? '').toString();
    switch (type) {
      case 'send':
      case 'prefill':
      case 'exec':
      case 'alias':
      case 'skill':
        return SlashDispatch(
          type: type,
          message: (res['message'] ?? '').toString(),
          notice: (res['notice'] ?? '').toString(),
          output: (res['output'] ?? '').toString(),
          target: (res['target'] ?? '').toString(),
        );
      default:
        return SlashDispatch(
            type: 'exec', output: (res['output'] ?? '').toString());
    }
  }

  Future<void> _applySlashDispatch(SlashDispatch d,
      {required String originalCommand}) async {
    switch (d.type) {
      case 'send':
      case 'skill':
        final msg = d.message.trim();
        if (msg.isEmpty) return;
        if (d.notice.trim().isNotEmpty) {
          // System line so the user sees what happened (e.g. "⊙ Goal set …").
          // Also on `notices`: the trailing status pill is gone (build 23),
          // so _statusLine alone renders nowhere. /steer on an idle session
          // answers with a notice-carrying send ("No agent running; sent as
          // next turn") — swallowing it is what made /steer feel random: the
          // SAME command acked visibly while running and silently while idle
          // (Angela's 1.4.0 report).
          _statusLine = d.notice.trim();
          if (!_notices.isClosed) _notices.add(d.notice.trim());
          _notify();
        }
        // Mid-turn is fine: a busy gateway busy-queues the prompt, and the
        // queued turn's events (message.start … message.complete) drive the
        // streaming UI exactly like a fresh send.
        //
        // /queue (and /q) are stricter than a plain mid-turn send: the
        // gateway's _cmd_queue returns the same `send` directive, but the
        // message must RUN AFTER the current turn. queued: true forces queue
        // mode, so display.busy_input_mode=interrupt/steer cannot redirect or
        // steer it (session_auto_continue: "a 'run after' message must NEVER
        // become a live correction"). Skill kickoffs follow the session's
        // busy mode like plain sends.
        final head = originalCommand
            .trimLeft()
            .split(RegExp(r'\s+'))
            .first
            .toLowerCase();
        final isQueueDirective =
            d.type == 'send' && (head == '/queue' || head == '/q');
        if (isQueueDirective) {
          // Held by the app, not the gateway: it is editable and droppable
          // until the running turn ends, which is what /queue is for.
          enqueuePrompt(msg);
          break;
        }
        await send(msg);
        break;
      case 'prefill':
        final msg = d.message.trim();
        if (msg.isNotEmpty) _composerPrefill = msg;
        _notify();
        break;
      case 'alias':
        final target = d.target.trim();
        if (target.isEmpty || _aliasDepth >= 4) return;
        // Re-run the alias target with the original argument, like the
        // desktop (`/alias-target <original-arg>`).
        final space = originalCommand.indexOf(' ');
        final arg =
            space >= 0 ? originalCommand.substring(space + 1).trim() : '';
        _aliasDepth++;
        try {
          await execSlashDispatch(
              '/${target.replaceAll(RegExp(r'^/'), '')}${arg.isNotEmpty ? ' $arg' : ''}');
        } finally {
          _aliasDepth--;
        }
      default:
        // exec / empty: display-only — nothing to apply.
        break;
    }
  }

  // ── Attachments ────────────────────────────────────────────────────

  final List<String> _pendingAttachments = [];
  final Map<String, PendingAttachment> _attachmentDetails = {};
  final Map<String, PendingAttachment> _queuedImages = {};

  /// Messages waiting to run after the current turn, oldest first.
  ///
  /// Entries live here even when their conversation is not on screen; the
  /// pairing is in `QueuedPrompt.sessionId` (the STORED key, not the runtime
  /// sid, which the gateway re-mints on every resume). Visibility and draining
  /// are both filtered by it: a queue made in one conversation must never
  /// display in, or drain into, another (Angela's 1.4.0 report).
  final List<QueuedPrompt> _queuedPrompts = [];

  /// True when [sessionId] (a STORED key) belongs to the conversation currently
  /// on screen. An entry with no owning conversation (a pre-pairing persisted
  /// entry) drains into whatever is active, matching the model's documented
  /// meaning of empty. Shared by the queue and the pending-steer strip so both
  /// hide on a session switch with exactly the same ownership rule.
  bool _ownedByActive(String sessionId) {
    if (sessionId.isEmpty) return true;
    final active = _activeStoredSessionId;
    return active != null && sessionId == active;
  }

  bool _queuedPromptOwnedByActive(QueuedPrompt q) =>
      _ownedByActive(q.sessionId);

  /// The queue as the UI shows it: the owning conversation's entries only.
  List<QueuedPrompt> get queuedPrompts =>
      List.unmodifiable(_queuedPrompts.where(_queuedPromptOwnedByActive));

  /// Steers the running turn has accepted but not yet replayed into history.
  /// ACK-driven and display-only (see [PendingSteer]); never persisted, never
  /// editable. Filtered by the same ownership rule as the queue, so a session
  /// switch hides them with no extra bookkeeping.
  final List<PendingSteer> _pendingSteers = [];

  /// The pending steers as the UI shows them: the owning conversation's only.
  List<PendingSteer> get pendingSteers => List.unmodifiable(
      _pendingSteers.where((s) => _ownedByActive(s.sessionId)));

  /// Record an ACCEPTED correction. Called only on acceptance evidence (a
  /// `queued`/`redirected` ACK, or a legacy sidecar's `steered` submit status),
  /// never on a refusal: those fall back to the editable queue instead.
  void _notePendingSteer(String text, String sessionId, int generation) {
    _pendingSteers.add(PendingSteer(
      id: 'ps${DateTime.now().microsecondsSinceEpoch}',
      text: text,
      sessionId: sessionId,
      generation: generation,
    ));
    _notify();
  }

  /// Drop the active conversation's pending steers: the turn they were steering
  /// is over, and the post-turn history refresh replays them as transcript rows.
  /// Called on the authoritative turn end (the idle reconcile as well as the
  /// terminal event), never keyed to the local streaming flag. Removes by the
  /// same ownership predicate the getter displays with, so legacy entries
  /// stored with the empty wildcard id retire too instead of showing forever.
  void _clearActivePendingSteers() {
    final before = _pendingSteers.length;
    _pendingSteers.removeWhere((s) => _ownedByActive(s.sessionId));
    if (_pendingSteers.length != before) _notify();
  }

  static const String _queuedPrefsKey = 'queued_prompts_v1';
  bool _drainingQueued = false;

  /// The queued message currently loaded into the composer for editing. Owned
  /// here rather than by the screen so EVERY send path honours it: a send made
  /// while this is set updates that entry instead of starting a turn.
  String? _editingQueuedId;
  String? get editingQueuedId => _editingQueuedId;

  void beginQueuedEdit(String id) {
    if (_editingQueuedId == id) return;
    _editingQueuedId = id;
    _notify();
  }

  void cancelQueuedEdit() {
    if (_editingQueuedId == null) return;
    _editingQueuedId = null;
    _notify();
  }

  /// Queue [text] to run after the current turn instead of submitting it now.
  ///
  /// The message is held here, not by the gateway, so it is editable and
  /// droppable until the running turn ends. A queue made while nothing is
  /// running drains immediately (see [_drainQueuedPrompts]).
  void enqueuePrompt(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _queuedPrompts.add(QueuedPrompt(
      id: 'q${DateTime.now().microsecondsSinceEpoch}',
      text: trimmed,
      // PAIR TO THE STORED KEY. The runtime sid is re-minted on every resume,
      // so pairing to it would orphan the queue the moment the conversation
      // was left and re-opened. The session may not exist yet at send time
      // (a send that first creates the draft); fall back to empty, which the
      // model defines as "belongs to whatever is active when it drains".
      sessionId: _activeStoredSessionId ?? '',
    ));
    _statusLine = 'Queued for the next turn';
    unawaited(_persistQueuedPrompts());
    _notify();
    unawaited(_drainQueuedPrompts());
  }

  /// Change a queued message before it runs.
  void updateQueuedPrompt(String id, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    for (final q in _queuedPrompts) {
      if (q.id != id) continue;
      if (q.text == trimmed) return;
      q.text = trimmed;
      _statusLine = 'Queued message updated';
      unawaited(_persistQueuedPrompts());
      _notify();
      return;
    }
  }

  /// Drop a queued message without sending it.
  void removeQueuedPrompt(String id) {
    final before = _queuedPrompts.length;
    _queuedPrompts.removeWhere((q) => q.id == id);
    if (_queuedPrompts.length == before) return;
    _statusLine = '';
    unawaited(_persistQueuedPrompts());
    _notify();
  }

  /// Send a queued message now rather than waiting for the turn to end.
  ///
  /// Put back at the head of the queue when the send fails, so nothing the user
  /// wrote is lost.
  Future<bool> sendQueuedPromptNow(String id) async {
    final i = _queuedPrompts.indexWhere((q) => q.id == id);
    if (i < 0) return false;
    final q = _queuedPrompts.removeAt(i);
    unawaited(_persistQueuedPrompts());
    _notify();
    final sent = await send(q.text);
    if (!sent) {
      _queuedPrompts.insert(0, q);
      unawaited(_persistQueuedPrompts());
      _notify();
    }
    return sent;
  }

  /// Send the oldest queued message of the CURRENT conversation once the turn
  /// that was running has ended.
  ///
  /// One attempt per turn end, which is what bounds the retries: a send that
  /// fails (offline, gateway gone, session not live) leaves the message queued
  /// and visible, and the next completed turn tries again.
  ///
  /// Entries paired to ANOTHER conversation are never drained here: firing
  /// them at whichever session happens to finish a turn is how a queue made in
  /// one conversation ran in another. They drain when their own conversation
  /// is on screen and idle (which a resume also attempts).
  Future<void> _drainQueuedPrompts() async {
    if (_drainingQueued) return;
    if (_streaming) return;
    if (pausedOnLostTurn) return;
    // Nothing the drain does can succeed while a lost turn sits at the head of
    // the host's FIFO: the gateway refuses the claim
    // (`session_authority.py::unknown_execution`). So the user's queued text
    // stays HERE, visible and editable, instead of being pushed into a queue
    // that cannot move and becoming invisible server-side rows.
    final i = _queuedPrompts.indexWhere(_queuedPromptOwnedByActive);
    if (i < 0) return;
    if (_client.state != GwConnectionState.open) return;
    _drainingQueued = true;
    try {
      final q = _queuedPrompts.removeAt(i);
      unawaited(_persistQueuedPrompts());
      _notify();
      // `asQueue: true` keeps the guarantee issue #2 was about: a message the
      // user queued for "after this turn" must never be applied as a live
      // correction of a turn that is somehow still running (another client, a
      // turn the app has not seen end). The flag is inert on an idle session.
      final sent = await send(q.text, asQueue: true);
      if (!sent) {
        _queuedPrompts.insert(i, q);
        unawaited(_persistQueuedPrompts());
        _notify();
      }
    } finally {
      _drainingQueued = false;
    }
  }

  Future<void> _persistQueuedPrompts() async {
    try {
      final prefs = await _prefs();
      await prefs.setString(_queuedPrefsKey,
          jsonEncode([for (final q in _queuedPrompts) q.toJson()]));
    } catch (_) {
      // Best effort: the in-memory queue is the source of truth.
    }
  }

  /// Restore the queue across app restarts, so a message queued before the app
  /// closed is not silently lost.
  Future<void> _loadQueuedPrompts() async {
    try {
      final prefs = await _prefs();
      final raw = prefs.getString(_queuedPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final restored = <QueuedPrompt>[];
      for (final item in decoded) {
        if (item is Map) {
          final q = QueuedPrompt.fromJson(item.cast<String, dynamic>());
          if (q != null) restored.add(q);
        }
      }
      if (restored.isEmpty) return;
      _queuedPrompts
        ..clear()
        ..addAll(restored);
      _notify();
    } catch (_) {
      // A corrupt entry must not stop startup.
    }
  }

  int _imageSequence = 0;
  bool _sending = false;
  bool get sendingAttachments => _sending;
  List<String> get pendingAttachments =>
      List.unmodifiable([..._pendingAttachments, ..._queuedImages.keys]);
  List<PendingAttachment> get attachmentDetails => List.unmodifiable([
        for (final ref in _pendingAttachments)
          if (_attachmentDetails[ref] != null) _attachmentDetails[ref]!,
        ..._queuedImages.values,
      ]);

  void queueImage(Uint8List bytes, {required String filename}) {
    ImageAttachmentService.validate(bytes);
    final ref = 'local-image:${++_imageSequence}';
    _queuedImages[ref] = PendingAttachment(
        ref: ref,
        filename: filename,
        sizeBytes: bytes.length,
        bytes: Uint8List.fromList(bytes));
    _notify();
  }

  void _removeAttachment(String ref) {
    _pendingAttachments.remove(ref);
    _attachmentDetails.remove(ref);
  }

  /// In-flight session creation future shared across concurrent callers.
  Future<String?>? _inFlightSessionCreation;

  /// Ensure a live session exists (draft -> real).  Returns the session id,
  /// or null when a lifecycle transition superseded the in-flight creation
  /// before it landed (so callers abort the attach instead of repointing).
  /// Concurrent callers share the same in-flight creation to avoid duplicates.
  Future<String?> _ensureSession() async {
    var sid = _activeSessionId;
    if (sid != null && sid.isNotEmpty) return sid;
    // Share in-flight creation: if another call is already creating a session,
    // await the same future instead of issuing a duplicate request.
    final existing = _inFlightSessionCreation;
    if (existing != null) return existing;
    final future = _createSession();
    _inFlightSessionCreation = future;
    try {
      return await future;
    } finally {
      _inFlightSessionCreation = null;
    }
  }

  Future<String?> _createSession() async {
    // Capture the selection AND disposed state at request time so a late
    // session.create cannot overwrite a newer user selection (resume/create)
    // or repoint the store after it has been disposed.
    final generation = _selection;
    // `hidden` only: a canonical gateway enforces a closed param set here and
    // answers an unknown key with 4001 invalid_params. See connect() for the
    // full note on the Nov 2026 breakage.
    final res = await _client.request('session.create', {'hidden': false});
    final sid = res['session_id'] as String? ?? '';
    if (_disposed) return sid;
    if (generation != _selection) {
      // A newer lifecycle transition superseded this create. Do NOT steal
      // the active session — the ref, if any, was attached to [sid] and is
      // now orphaned; callers treat a stale create as a failed attach.
      return null;
    }
    _noteExecutionGeneration(res);
    _activeSessionId = sid;
    _verifiedLiveSessionId = sid;
    // Same as the connect-time create: `stored_session_id` is the only spelling
    // `session.create` answers (`methods_session.py::_create_session` maps the
    // sidecar's internal `session_key` onto that key).
    final stored = (res['stored_session_id'] ?? '').toString();
    if (stored.isNotEmpty) {
      _activeStoredSessionId = stored;
      _attachedStoredId = stored;
    }
    _noteSnapshot(res);
    // Same reason as in createSession: this is the first turn of a conversation
    // started here, and without one answer behind it the discovery cadence has
    // nothing to stand on.
    unawaited(refreshSessionProcesses());
    // Same reason as in createSession: this is the first turn of a conversation
    // started here, and without one answer behind it the discovery cadence has
    // nothing to stand on.
    unawaited(refreshSessionSubagents());
    return sid;
  }

  /// Detach all gateway image refs for [sessionId] captured in [refs].
  ///
  /// File refs (`@file:...`) are local-only and never hit the gateway.  All
  /// image detaches run under one [timeout] cap so a dead transport that never
  /// answers cannot hang a lifecycle transition on the default 120s request
  /// timeout.  Returns true when every image ref was detached (or there were
  /// none); false when any image detach failed or the cap was hit — callers
  /// must PRESERVE the pending refs in the false case rather than clear them.
  Future<bool> _detachPending({
    required String? sessionId,
    required Duration timeout,
  }) async {
    final queuedRefs = _queuedImages.keys.toList();
    // Snapshot the refs to detach.  Any ref added while detach is in flight
    // (the "newly added during await" window) is intentionally NOT in this
    // list and survives — it belongs to whatever session is current then.
    final imageRefs = [
      for (final r in _pendingAttachments)
        if (!r.startsWith('@file:')) r
    ];
    if (sessionId == null || sessionId.isEmpty || imageRefs.isEmpty) {
      // Nothing to reach the gateway for; safe to drop the whole list.
      _pendingAttachments.clear();
      _attachmentDetails.clear();
      for (final ref in queuedRefs) {
        _queuedImages.remove(ref);
      }
      return true;
    }
    if (_canonical) {
      // A canonical gateway stages image bytes as a plain file: the prompt
      // carries them as `attachments`, and there is no per-session queue to
      // detach from (`image.detach` is a sidecar verb). Removing the reference
      // IS the detach; leaving the staged file behind costs nothing and must
      // never block a conversation switch.
      for (final ref in imageRefs) {
        _removeAttachment(ref);
      }
      for (final ref in queuedRefs) {
        _queuedImages.remove(ref);
      }
      return true;
    }
    var allOk = true;
    final deadline = DateTime.now().add(timeout);
    for (final ref in imageRefs) {
      if (_disposed) return false;
      try {
        final remaining = deadline.difference(DateTime.now());
        if (remaining.isNegative) {
          // Cleanup cap reached; treat the rest as undetached.
          allOk = false;
          break;
        }
        await _client
            .request('image.detach', {'session_id': sessionId, 'path': ref},
                remaining.inMilliseconds)
            .timeout(remaining);
      } catch (_) {
        allOk = false;
      }
    }
    if (allOk) {
      // Only the refs we confirmed detached are dropped; racing additions
      // added after the snapshot are left intact.
      for (final ref in imageRefs) {
        _removeAttachment(ref);
      }
      for (final ref in queuedRefs) {
        _queuedImages.remove(ref);
      }
      return true;
    }
    // Preserve the refs so the user (and the gateway's queue) stay in sync.
    return false;
  }

  /// Attach an image from local bytes (the remote path is not gateway-visible,
  /// so bytes ride base64 — the desktop's `image.attach_bytes` path).
  Future<String> attachImageBytes(
    List<int> bytes, {
    String filename = 'image.png',
    String ext = '',
  }) async {
    final attachGen = _attachGen;
    try {
      ImageAttachmentService.validate(bytes);
      final sid = await _ensureSession();
      if (sid == null || sid.isEmpty) {
        // A stale session.create (user switched while it was in flight)
        // returned no usable session — discard the in-flight attach.
        return '';
      }
      final result = await ImageAttachmentService(_client, sessionId: sid)
          .attach(bytes, filename: filename, ext: ext);
      // Guard: generation check catches the case where the user detached
      // the old image, switched session, then switched back to the same
      // stored session — a sid-only check would pass but the generation
      // (bumped by every lifecycle transition) correctly marks the result stale.
      if (attachGen != _attachGen || sid != _activeSessionId) {
        final path = result.path;
        if (path.isNotEmpty && !_canonical) {
          try {
            await _client
                .request('image.detach', {'session_id': sid, 'path': path});
          } catch (_) {}
        }
        return '';
      }
      final ref = result.path;
      if (ref.isNotEmpty) {
        _pendingAttachments.add(ref);
        final copy = Uint8List.fromList(bytes);
        _attachmentDetails[ref] = PendingAttachment(
            ref: ref,
            filename: filename,
            sizeBytes: bytes.length,
            bytes: copy,
            mime: result.metadata['mime']?.toString());
        // Retain the bytes under the staged path: that is how the stored
        // transcript will name this image, and a phone cannot fetch a gateway
        // path, so this copy is what lets the user's own photo appear in the
        // conversation instead of a placeholder.
        AttachmentCache.put(ref, copy);
      }
      _notify();
      return ref;
    } catch (e) {
      _notify();
      final error = _shortError(e);
      _fail(error);
      return error;
    }
  }

  /// Attach an arbitrary file (PDF, text, code) via base64 data URL.
  /// Stores the gateway's `ref_text` (`@file:...`) so [send] can prepend it.
  Future<String> attachFileBytes(List<int> bytes,
      {String name = 'file'}) async {
    var attachGen = _attachGen;
    _attachError = null;
    if (bytes.isEmpty) {
      _attachError = 'That file is empty, so there was nothing to attach.';
      _notify();
      return '';
    }
    if (bytes.length > maxAttachBytes) {
      _attachError =
          'That file is ${humanSize(bytes.length)}. The gateway takes '
          'attachments up to ${humanSize(maxAttachBytes)} in one frame; a larger '
          'one is rejected and the connection drops.';
      _notify();
      return '';
    }
    try {
      final res = await _sessionRequest(
        'file.attach',
        (sid) => {
          'session_id': sid,
          'data_url': 'data:;base64,${base64Encode(bytes)}',
          'name': name,
        },
        // Sending is proportional to size, so a fixed ceiling timed out on a
        // large file and then reported nothing useful about why.
        timeoutMs: _attachTimeoutMs(bytes.length),
        onRecover: () => attachGen = _attachGen,
      );
      // Guard: generation check catches sid reuse after a detach+re-resume of
      // the same stored session. The sid itself may legitimately have changed
      // here, because recovery from a 4001 re-resumes the session.
      if (attachGen != _attachGen) return '';
      // Prefer ref_text (@file:...) for prompt insertion; fall back to path.
      final ref =
          (res['ref_text'] ?? res['ref'] ?? res['path'] ?? res['name'] ?? '')
              .toString();
      if (ref.isEmpty) {
        _attachError =
            'The gateway accepted $name but returned no reference to attach.';
        _notify();
        return '';
      }
      if (!_pendingAttachments.contains(ref)) _pendingAttachments.add(ref);
      _attachmentDetails[ref] =
          PendingAttachment(ref: ref, filename: name, sizeBytes: bytes.length);
      _notify();
      return ref;
    } catch (e) {
      _attachError = _attachFailureMessage(e, name);
      _notify();
      return '';
    }
  }

  /// A failed attach has to say why. The old path returned a bare error string
  /// that the composer discarded, so a failed attach looked like nothing had
  /// happened and the SEND that followed carried the confusing error instead.
  static String _attachFailureMessage(Object e, String name) {
    if (e is GatewayError) {
      if (e.code == 4001) {
        return 'Attaching $name failed: the gateway no longer recognises this '
            'session. Open the conversation again and retry.';
      }
      if (e.code == 413 || e.code == 1009) {
        return 'Attaching $name failed: the gateway rejected the size.';
      }
      return 'Attaching $name failed: ${e.message}';
    }
    return 'Attaching $name failed: $e';
  }

  /// ~2s per MB on top of the normal ceiling, capped at ten minutes.
  static int _attachTimeoutMs(int bytes) {
    final mb = bytes ~/ (1024 * 1024);
    return (120000 + mb * 2000).clamp(120000, 600000);
  }

  /// Remove a pending attachment.  For image refs (non-`@file:`) this calls
  /// the gateway's `image.detach` to unqueue the image from the next turn.
  /// File refs (`@file:...`) are local-only since the staged file persists in
  /// the workspace.
  Future<void> detachAttachment(String ref) async {
    if (_sending) return;
    if (_queuedImages.remove(ref) != null) {
      _notify();
      return;
    }
    if (ref.startsWith('@file:')) {
      // File refs: local removal only; staged file persists in workspace.
      _removeAttachment(ref);
      _notify();
      return;
    }
    // Image ref: unqueue on the gateway.
    final sid = _activeSessionId;
    if (sid != null && sid.isNotEmpty) {
      try {
        await ImageAttachmentService(_client, sessionId: sid).detach(ref);
      } catch (_) {
        // Gateway failed — keep the chip so the user can retry.
        _fail('Could not detach image');
        _notify();
        return;
      }
    }
    _removeAttachment(ref);
    _notify();
  }

  // ── HUD / status ───────────────────────────────────────────────────

  Map<String, dynamic> _battery = const {};
  Map<String, dynamic> get battery => _battery;
  Map<String, dynamic> _verification = const {};
  Map<String, dynamic> get verification => _verification;
  Map<String, dynamic> _subscription = const {};
  Map<String, dynamic> get subscription => _subscription;

  bool _voiceOn = false;
  bool get voiceOn => _voiceOn;

  /// Recompute the per-message visible reasoning from the live show/hide flag.
  /// Hiding traces is display-only: the raw text stays in [ChatMessage.reasoning],
  /// so flipping the flag back re-reveals every trace. Cheap (O(messages));
  /// only runs when something changed.
  bool _showReasoningDirty = true;
  void _applyReasoningDisplay() {
    if (!_showReasoningDirty) return;
    _showReasoningDirty = false;
    for (final m in _messages) {
      m.effectiveReasoning = _showReasoning ? m.reasoning : '';
    }
  }

  void _setShowReasoning(bool v) {
    if (v == _showReasoning) return;
    _showReasoning = v;
    _showReasoningDirty = true;
    // The runtime no longer matches this app's choice until it is written and
    // confirmed again.
    _invalidateReasoningFlag();
    _applyReasoningDisplay();
  }

  void _notify() {
    _applyReasoningDisplay();
    if (!_disposed) notifyListeners();
  }

  /// Poll the gateway's host battery state (read-only, no side effects).
  Future<void> pollBattery() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('system.battery', const {});
      _battery = res;
      _notify();
    } catch (_) {}
  }

  /// Read-only verification evidence for the active session/cwd.
  Future<void> pollVerification() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request(
          'verification.status', {'session_id': _activeSessionId ?? ''});
      final v = res['verification'];
      if (v is Map<String, dynamic>) _verification = v;
      _notify();
    } catch (_) {}
  }

  /// Read-only subscription preview (usage/entitlements) for the profile.
  Future<void> pollSubscription() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('subscription.preview', const {});
      _subscription = res;
      _notify();
    } catch (_) {}
  }

  /// Toggle push-to-talk voice capture on the gateway (desktop voice parity).
  Future<bool> toggleVoice() async {
    if (_client.state != GwConnectionState.open) return _voiceOn;
    try {
      final res = await _client.request('voice.toggle', const {});
      _voiceOn = res['enabled'] == true || res['on'] == true;
      _notify();
    } catch (_) {}
    return _voiceOn;
  }

  /// Answers locked so far for a batch clarify: `question_id -> answer`.
  /// The gateway replays these on resume, and the card renders a tick per
  /// answered question so a multi-question prompt is not answered blind.
  final Map<String, String> _clarifyAnswers = {};
  Map<String, String> get clarifyAnswers => Map.unmodifiable(_clarifyAnswers);

  /// Answer the pending clarify / approval request.
  ///
  /// Gateway contract, which has TWO shapes depending on the backend:
  ///
  /// A canonical gateway (`gateway/session_controls.py`) compares
  /// `set(params)` EXACTLY:
  ///
  ///   * `approval.respond {session_id, execution_generation, prompt_id, choice}`
  ///   * `clarify.respond  {session_id, execution_generation, prompt_id, answer}`
  ///
  /// One extra key — including the legacy `request_id` — or a missing
  /// generation answers `4001 invalid_params` before the handler runs, and the
  /// answer is `PromptResponseResult {status, prompt_id}` (no `remaining`).
  ///
  /// An older sidecar gateway (`tui_gateway/methods_prompt.py`) resolves by
  /// `request_id` and supports the batch form:
  ///
  ///   * `clarify.respond {request_id, answer}`                single question
  ///   * `clarify.respond {request_id, question_id, answer}`    one batch question
  ///   * `clarify.respond {request_id}`                         cancel a batch
  ///   * `approval.respond {session_id, request_id, choice}`    once|session|always|deny
  ///
  /// The id is MANDATORY either way. The previous implementation sent only
  /// `session_id`, so every reply was rejected with 4009 "no pending clarify
  /// request", the card was re-armed by the catch, and the prompt sat on screen
  /// forever (and came back on every resume). It was visible as a card whose
  /// question text had fallen back to "Hermes needs your input" and whose only
  /// button was "No".
  Future<void> respondApproval({
    required bool approved,
    String? choice,
    String? questionId,
  }) async {
    final req = _pendingRequest;
    if (req == null) return; // No pending request to answer.
    final promptId = req.promptId;
    // Which vocabulary THIS prompt speaks: a canonical gateway names it
    // `prompt_id` and fences it with `execution_generation`; a sidecar names it
    // `request_id`. Guessing wrong is a refusal, not a warning.
    final canonical = req.isCanonicalPrompt;
    // Transport identity captured NOW: if the send fails and the card is
    // restored for retry, the restored card must keep the id `request.cancel`
    // names, or the gateway can no longer withdraw what the user is looking
    // at (round-56 review finding 3).
    final capturedCardId = _pendingCardRequestId;
    if (promptId.isEmpty) {
      // Without an id the request can never be answered; drop it rather than
      // trapping the user behind a card that cannot be dismissed.
      _pendingRequest = null;
      _pendingCardRequestId = null;
      _clarifyAnswers.clear();
      _fail(
          'That prompt could not be answered (no request id); it was cleared.');
      return;
    }
    final isBatchQuestion = questionId != null && questionId.isNotEmpty;
    final params = <String, dynamic>{
      // The REQUEST's session, not the on-screen one. The card is deliberately
      // never suppressed, so it can belong to a conversation the user is not
      // viewing; the gateway resolves an id only within that session's own
      // queue, so replying with the active session's id finds nothing and returns
      // a success with resolved: 0. The user believes they approved while the
      // agent stays parked until it times out and is withdrawn (#35's symptom).
      'session_id': (_pendingRequest?.payload['request_id'] == promptId
              ? _pendingRequest?.sessionId
              : null) ??
          _activeSessionId,
    };
    if (canonical) {
      params['prompt_id'] = promptId;
      final generation = req.executionGeneration ?? _execGen;
      if (generation != null) params['execution_generation'] = generation;
    } else {
      params['request_id'] = promptId;
    }
    Future<Map<String, dynamic>> Function() send;
    if (req.type == 'approval.request') {
      params['choice'] = choice ?? (approved ? 'once' : 'deny');
      send = () => _client.request('approval.respond', params);
    } else {
      // The batch form belongs to the sidecar; a canonical gateway declares
      // exactly one `answer` per prompt and refuses anything else.
      if (isBatchQuestion && !canonical) params['question_id'] = questionId;
      params['answer'] = choice ?? (approved ? 'yes' : 'no');
      send = () => _client.request('clarify.respond', params);
    }
    // Optimistically drop the card ONLY for a whole-request answer; a single
    // batch question leaves the prompt parked until every question is locked.
    final wasBatchQuestion = isBatchQuestion && !canonical;
    if (!wasBatchQuestion) {
      _pendingRequest = null;
      _pendingCardRequestId = null;
      _clarifyAnswers.clear();
      _statusLine = '';
      _notify();
    }
    try {
      final res = await send();
      if (wasBatchQuestion) {
        _clarifyAnswers[questionId] = params['answer'].toString();
        final remaining = res['remaining'];
        if (remaining is List && remaining.isNotEmpty) {
          // Other questions still open: keep the card and the ticks.
          _notify();
          return;
        }
        _pendingRequest = null;
        // Clear the transport id only if the card is STILL the one this
        // answer was for; a new request that arrived during the await owns
        // its own identity now.
        if (_pendingCardRequestId == capturedCardId) {
          _pendingCardRequestId = null;
        }
        _clarifyAnswers.clear();
        _statusLine = '';
      }
    } catch (e) {
      final gone = e is GatewayError && (e.code == 4009 || e.code == 4002);
      if (gone) {
        // The gateway no longer holds this request (answered elsewhere, or it
        // expired): clear it instead of re-arming a card that cannot be closed.
        _pendingRequest = null;
        if (_pendingCardRequestId == capturedCardId) {
          _pendingCardRequestId = null;
        }
        _clarifyAnswers.clear();
        _notify();
        return;
      }
      // A real transport failure keeps the card so the user can retry, and
      // says so: a silent swallow would make an approval look confirmed.
      // Restore event AND transport id together so a later `request.cancel`
      // can still name this exact card.
      if (_pendingRequest == null) {
        _pendingRequest = req;
        _pendingCardRequestId = capturedCardId;
      }
      _fail('Reply not sent: ${_shortError(e)}');
    }
    _notify();
  }

  /// Dismiss the pending request without answering it.
  ///
  /// A batch clarify is cancelled by replying with no `question_id`; an
  /// approval is denied. Best-effort: the card is cleared either way, so a
  /// stale prompt can always be closed from the phone.
  Future<void> dismissPendingRequest() async {
    final req = _pendingRequest;
    if (req == null) return;
    final promptId = req.promptId;
    final canonical = req.isCanonicalPrompt;
    _pendingRequest = null;
    _pendingCardRequestId = null;
    _clarifyAnswers.clear();
    _statusLine = '';
    _notify();
    if (promptId.isEmpty) return;
    final params = <String, dynamic>{
      'session_id': _activeSessionId,
      if (canonical) ...{
        'prompt_id': promptId,
        if (req.executionGeneration != null || _execGen != null)
          'execution_generation': req.executionGeneration ?? _execGen,
      } else
        'request_id': promptId,
    };
    try {
      if (req.type == 'approval.request') {
        params['choice'] = 'deny';
        await _client.request('approval.respond', params);
      } else {
        // No question_id = cancel-all for a batch; an empty answer for single.
        params['answer'] = '';
        await _client.request('clarify.respond', params);
      }
    } catch (_) {
      // Dismissal is best-effort: the card is already gone locally.
    }
  }

  // ── Settings data ──────────────────────────────────────────────────

  Future<void> loadModels() async {
    if (_client.state != GwConnectionState.open) return;
    // The options endpoint is SESSION-scoped: without `session_id` it answers
    // the profile default, and painting that as the conversation's model made
    // a pinned session read as switched the moment Settings opened
    // (`gateway/session_config.py::model_options`).
    final sid = _activeSessionId;
    Map<String, dynamic> res = const {};
    String rawCurrent = '';
    try {
      res = await _client.request('model.options',
          {if (sid != null && sid.isNotEmpty) 'session_id': sid});
      final providers = res['providers'];
      // The gateway returns the actual current model at the top level,
      // e.g. {model: "openai/gpt-4o", provider: "openai", providers: [...]}.
      // Use this to mark only the matching model as current, not every model
      // in the current provider.
      rawCurrent = (res['model'] ?? '').toString();
      _models.clear();
      if (providers is List) {
        for (final p in providers) {
          if (p is! Map) continue;
          final providerSlug = (p['slug'] ?? '') as String;
          final providerIsCurrent = p['is_current'] == true;
          final models = p['models'];
          if (models is List) {
            for (final m in models) {
              final ms = m is String
                  ? m
                  : (m is Map ? (m['slug'] ?? m['id'])?.toString() : null);
              if (ms == null || ms.isEmpty) continue;
              // Match against the top-level current model string.
              // Exact full-slug comparison (provider/model) is the primary
              // match.  A bare-model match (rawCurrent == ms) is only
              // accepted when this provider row is marked is_current,
              // preventing same-named models in *other* providers from
              // being flagged current.
              final fullSlug =
                  providerSlug.isNotEmpty ? '$providerSlug/$ms' : ms;
              final isCurrent = rawCurrent.isNotEmpty &&
                  (rawCurrent == fullSlug ||
                      (providerIsCurrent && rawCurrent == ms));
              _models.add(ModelOption(
                slug: ms,
                provider: providerSlug,
                providerName: p['name'] as String?,
                isCurrent: isCurrent,
                authenticated: p['authenticated'] != false,
                bare: ms.startsWith('$providerSlug/')
                    ? ms.substring(ms.indexOf('/') + 1)
                    : ms,
              ));
            }
          }
        }
      }
    } catch (_) {}
    // Seed the live current-model identity from the gateway's authoritative
    // payload so the picker's checkmark is correct on first paint AND keeps
    // moving after in-app switches (the load-time isCurrent flags are stale
    // after that).
    if (rawCurrent.isNotEmpty) {
      // A response for a conversation the user already left must not repaint
      // the header of the one they are looking at.
      if (sid == null || _activeSessionId == sid) {
        setLiveModel(rawCurrent, provider: res['provider'] as String?);
      }
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> loadProfiles() async {
    if (_client.state != GwConnectionState.open) return;
    try {
      final res = await _client.request('profiles.list', const {});
      final list = res['profiles'] ?? res;
      _profiles.clear();
      if (list is List) {
        for (final p in list) {
          if (p is Map) {
            _profiles.add(ProfileInfo(
              name: (p['name'] ?? p['id'] ?? '') as String,
              isDefault: p['is_default'] == true || p['name'] == 'default',
              description: (p['description'] ?? '') as String,
            ));
          } else if (p is String && p.isNotEmpty) {
            _profiles.add(ProfileInfo(name: p, isDefault: p == 'default'));
          }
        }
      }
    } catch (_) {}
    if (!_disposed) notifyListeners();
  }

  // ── Settings (config.get / config.set) ─────────────────────────────

  /// Allowed values for toggle-style config keys (drives the settings UI).
  /// Values must match what the gateway's `config.set` handler accepts and
  /// what `config.get` returns, so the current selection can be highlighted.
  static const configToggles = <String, List<String>>{
    'fast': ['fast', 'normal', 'auto', 'cold'],
    'reasoning': ['show', 'hide', 'full', 'clamp'],
    'approval_mode': ['manual', 'smart', 'off'],
    'details_mode': ['hidden', 'collapsed', 'expanded'],
    'thinking_mode': ['collapsed', 'truncated', 'full'],
    'theme': ['auto', 'light', 'dark'],
  };

  /// Read the current value of a config [key] (e.g. `fast`, `theme`).
  /// Resolves the raw value string, or null if unknown/offline.
  Future<String?> configGet(String key) async {
    if (_client.state != GwConnectionState.open) return null;
    try {
      // Include session_id so session-scoped keys (fast, reasoning) resolve
      // the session-local value rather than the global default.
      final res = await _client.request('config.get', {
        'key': key,
        'session_id': _activeSessionId ?? '',
      });
      // Getters return either {value: ...}, {value: ..., display: ...},
      // or a bare scalar.  The `display` field (used by the reasoning
      // getter) carries the toggle word the UI needs.
      final v = res['display'] ?? res['value'] ?? res[key] ?? res;
      return v?.toString();
    } catch (_) {
      return null;
    }
  }

  /// Set a config [key] to [value]. Resolves a human result string:
  /// the new value on success, or the confirm/error message. The `model`
  /// key drives the live/deferred model switch (see [setModel]).
  Future<String> configSet(String key, String value) async {
    if (_client.state != GwConnectionState.open) return 'Not connected';
    try {
      final res = await _client.request('config.set', {
        'key': key,
        'value': value,
        'session_id': _activeSessionId ?? '',
      });
      if (res['confirm_required'] == true) {
        return 'Confirm required: ${res['confirm_message'] ?? 'expensive model'}';
      }
      final applied = (res['value'] ?? value).toString();
      _statusLine = '$key = $applied';
      // The `reasoning` key carries TWO fields — effort (value) and
      // show/hide display — and either surface (the header quick-config for
      // effort, the Settings toggle for display) writes it. After a successful
      // set, re-read authoritatively so BOTH local mirrors stay correct; an
      // effort change must not clobber the visibility flag or vice-versa.
      if (key == 'reasoning') {
        await _resyncReasoning();
      }
      _notify();
      return applied;
    } catch (e) {
      final msg = _shortError(e);
      _statusLine = msg;
      _notify();
      return msg;
    }
  }

  /// Make sure a model switch's `session_id` names a LIVE gateway session.
  ///
  /// `config.set model` is applied to the live record named by `session_id`.
  /// When that lookup misses, the gateway still answers with a SUCCESS
  /// envelope while validating the pick against a throwaway record — so a
  /// draft (no session yet) or a stale runtime id (reaped after a WS detach)
  /// leaves the conversation on its old model while the header shows the new
  /// one. Create the draft's session / re-attach the reaped runtime first.
  Future<bool> _ensureModelSwitchTarget() async {
    if (_client.state != GwConnectionState.open) return false;

    // A load or re-attach that is already in flight owns the runtime id, and
    // during one the id is either missing (about to be assigned) or the one
    // being replaced. Wait for it to settle BEFORE choosing a branch: picking a
    // model immediately after opening a conversation is exactly this case, and
    // branching early would either pin the outgoing id or create a throwaway
    // draft session for a conversation that is already loading.
    await _awaitSessionSettled();

    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty) {
      // A genuine draft (nothing loading, no session yet): the switch needs a
      // session to pin to, so create one.
      await _ensureSession();
      final created = _activeSessionId;
      return created != null && created.isNotEmpty;
    }

    final liveness = await _targetIsLive(sid);
    if (liveness != false) return true; // live, or unknowable: do not block

    // Known stale (a reaped runtime id): re-attach the STORED conversation. A
    // successful resume hands back a FRESH runtime id, and that id is itself
    // proof the session is live — do not require the live list to already
    // mention it, because the list can lag a resume.
    final stored = _activeStoredSessionId;
    if (stored != null && stored.isNotEmpty) {
      // A successful re-attach IS the proof of liveness: the gateway handed back
      // a runtime id for it. Do not require the live list to already mention
      // that id (the list can lag) nor that the id differ from the stale one.
      final reattached = await _recoverStaleActiveSession(stored);
      await _awaitSessionSettled();
      // A failed re-attach is evidence, not something to paper over: refuse
      // rather than pinning a model to an id the gateway no longer resolves.
      if (!reattached) return false;
      final fresh = _activeSessionId;
      if (fresh == null || fresh.isEmpty) return false;
      return true;
    }

    // No stored key to re-attach (a draft this app created). An id the gateway
    // handed us, with no drop having invalidated it, is live enough to pin to:
    // a brand-new session can be missing from the live list for a moment.
    return sid == _verifiedLiveSessionId;
  }

  /// Live / not-live / unknown for [sid], from the gateway's live session list.
  /// `null` means the list could not be read at all, which must NOT block a
  /// switch: the probe is a guard against a known-bad target, not a gate.
  Future<bool?> _targetIsLive(String sid) async {
    try {
      final res = await _client
          .request('session.active_list', {'current_session_id': sid});
      if (_disposed) return null;
      final list = res['sessions'];
      if (list is! List) return null;
      return list.any((row) =>
          row is Map &&
          ((row['session_id'] ?? row['id'] ?? '').toString() == sid));
    } catch (_) {
      return null;
    }
  }

  /// Wait, bounded, for an in-flight conversation load or stale-session
  /// re-attach to finish. [_recoverStaleActiveSession] refuses to run while
  /// either flag is set, so without this a switch issued during a load would
  /// probe the outgoing id and pin nothing on the gateway.
  Future<void> _awaitSessionSettled({int maxWaitMs = 8000}) async {
    if (!_loadingSession && !_recoveringStale) return;
    _settleWaitCount++;
    final deadline = DateTime.now().add(Duration(milliseconds: maxWaitMs));
    while (!_disposed &&
        (_loadingSession || _recoveringStale) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  int _settleWaitCount = 0;

  /// Test seam: how many times a probe had to wait for an in-flight load or
  /// re-attach to settle before it could name a live session.
  int get settleWaitCountForTest => _settleWaitCount;
  void resetSettleWaitCountForTest() => _settleWaitCount = 0;

  /// The canonical model pick: `session.mutate operation=model`.
  ///
  /// `config.set key=model` is refused outright on the authority
  /// (`gateway/session_busy_controls.py::busy_config` answers
  /// `use_session_mutation_model`): the pick is a revision-fenced,
  /// retry-idempotent mutation, and an expensive-model confirmation is a TOKEN
  /// the gateway issues and only accepts back verbatim, never a boolean.
  String? _modelConfirmToken;
  String? _modelConfirmValue;

  Future<Map<String, dynamic>> _setModelCanonical(String value,
      {required bool confirmExpensive}) async {
    final parts = value.split(' --provider ');
    final model = parts.first.trim();
    final provider = parts.length > 1 ? parts.last.trim() : '';
    final payload = <String, dynamic>{
      'model': model,
      if (provider.isNotEmpty) 'provider': provider,
      if (confirmExpensive &&
          _modelConfirmToken != null &&
          _modelConfirmValue == value)
        'confirm': _modelConfirmToken,
    };
    final res = await _mutate('model', payload, generation: true);
    if (res['confirm_required'] == true) {
      _modelConfirmToken = res['confirm']?.toString();
      _modelConfirmValue = value;
      return {
        'confirm_required': true,
        'confirm_message': res['confirm_message'] ?? 'confirm to continue',
        'value': res['target_model'] ?? value,
      };
    }
    _modelConfirmToken = null;
    _modelConfirmValue = null;
    final appliedModel = res['model']?.toString() ?? model;
    final appliedProvider = res['provider']?.toString() ?? provider;
    return {
      'value': appliedProvider.isEmpty
          ? appliedModel
          : '$appliedModel --provider $appliedProvider',
      'warning': res['warning'] ?? '',
      'deferred': res['status']?.toString() == 'deferred',
      'note': res['note'] ?? '',
    };
  }

  /// Switch the model for the active session.
  ///
  /// [value] may carry provider flags (e.g. `openai/gpt-5 --provider openai`).
  /// When the gateway flags the model as expensive it returns a
  /// `confirm_required` result; pass [confirmExpensive] to approve.
  Future<SetModelResult> setModel(String value,
      {bool confirmExpensive = false, bool retryOnStale = true}) async {
    if (_client.state != GwConnectionState.open) {
      return const SetModelResult(status: SetModelStatus.disconnected);
    }
    // The switch must land on THIS conversation's live record, or the pick
    // pins nowhere (see _ensureModelSwitchTarget). When the target cannot be
    // made live, do NOT send the switch: the gateway answers a success
    // envelope for an unresolvable session while applying nothing, which shows
    // the new model in the header and keeps running the old one.
    final targeted = await _ensureModelSwitchTarget();
    if (_disposed) {
      return const SetModelResult(status: SetModelStatus.disconnected);
    }
    if (!targeted) {
      final msg =
          'The model was not changed: this conversation is not live on the gateway yet. '
          'Try again once it has finished loading.';
      _fail(msg);
      return SetModelResult(status: SetModelStatus.error, error: msg);
    }
    try {
      final res = _canonical
          ? await _setModelCanonical(value, confirmExpensive: confirmExpensive)
          : await _client.request('config.set', {
              'key': 'model',
              'value': value,
              'session_id': _activeSessionId ?? '',
              'confirm_expensive_model': confirmExpensive,
            });
      if (res['confirm_required'] == true) {
        _statusLine =
            'Expensive model: ${res['confirm_message'] ?? 'confirm to continue'}';
        _notify();
        return SetModelResult(
          status: SetModelStatus.confirmRequired,
          value: (res['value'] ?? value).toString(),
          confirmMessage: (res['confirm_message'] ?? '').toString(),
        );
      }
      final applied = (res['value'] ?? value).toString();
      // The gateway always reports a `warning` field and uses it to say the
      // pick could NOT be applied (it runs its selection guards, and on a
      // warning applies nothing while still answering success). Reporting that
      // as applied is how the header ends up disagreeing with the model that
      // actually runs.
      final warning = (res['warning'] ?? '').toString().trim();
      if (warning.isNotEmpty) {
        _fail('Model not changed: $warning');
        return SetModelResult(
          status: SetModelStatus.error,
          value: applied,
          error: warning,
        );
      }
      // Parse the `--provider X` suffix that the gateway returns verbatim
      // (the picker appends it when the model lives under a named provider).
      final parts = applied.split(' --provider ');
      final liveModel = parts.first.trim();
      final liveProvider = parts.length > 1 ? parts.last.trim() : null;
      setLiveModel(liveModel,
          provider: liveProvider != null && liveProvider.isNotEmpty
              ? liveProvider
              : null);
      // `deferred` is the gateway's stashed-while-a-turn-streams path: the pick
      // is applied at the NEXT turn start and the gateway deliberately displays
      // it meanwhile. Show it, but say when it takes effect instead of implying
      // the conversation is already running it.
      if (res['deferred'] == true) {
        _statusLine = 'Model: $applied (applies from the next turn)';
        _notify();
        return SetModelResult(
          status: SetModelStatus.deferred,
          value: applied,
        );
      }
      _statusLine = 'Model: $applied';
      _notify();
      return SetModelResult(
        status: SetModelStatus.success,
        value: applied,
      );
    } catch (e) {
      // The gateway answers 4001 "session not found" when the NAMED session is
      // gone (config.set is session-scoped). That is not a user-facing error:
      // re-attach the stored conversation and retry once, exactly like send()'s
      // stale-runtime recovery.
      final stored = _activeStoredSessionId;
      if (retryOnStale &&
          !_canonical &&
          e is GatewayError &&
          e.code == 4001 &&
          stored != null &&
          stored.isNotEmpty) {
        await _recoverStaleActiveSession(stored);
        if (!_disposed && _client.state == GwConnectionState.open) {
          return setModel(value,
              confirmExpensive: confirmExpensive, retryOnStale: false);
        }
      }
      final msg = _shortError(e);
      _fail(msg);
      return SetModelResult(
        status: SetModelStatus.error,
        error: msg,
      );
    }
  }

  static String _shortError(Object e) {
    // GatewayError.toString() prefixes the message with 'GatewayError(N): '
    // (or 'GatewayError(-): ' when codeless); strip it so status lines and
    // the per-message failure caption read cleanly.
    var s = e.toString();
    final m = RegExp(r'^GatewayError\(([^)]*)\):\s*').firstMatch(s);
    if (m != null) s = s.substring(m.end);
    return s.length > 140 ? '${s.substring(0, 140)}…' : s;
  }

  Future<void> disconnect() async {
    ++_attachGen;
    _sessRefreshTimer?.cancel();
    _sessRefreshPending = false;
    // A notice belongs to the connection that pushed it. Leaving "disk almost
    // full" on screen after a reconnect would be a stale claim about a host we
    // are no longer talking to, and its withdraw key is long gone.
    for (final t in _noticeTimers.values) {
      t.cancel();
    }
    _noticeTimers.clear();
    _gatewayNotices.clear();
    _snackedText.clear();
    if (_noticeOnScreenKey != null && _pendingRequest == null) {
      _statusLine = '';
    }
    _noticeOnScreenKey = null;
    _billingStepUp = null;
    // Use a short detach cap: if the transport is already dead (e.g.
    // socket closed) the default 120s request timeout would stall the
    // entire disconnect. Refs are PRESERVED (not cleared) on timeout
    // so the user can re-attempt after reconnect; the queued images
    // are still bound to the old session on the gateway.
    await _detachPending(
      sessionId: _activeSessionId,
      timeout: const Duration(seconds: 20),
    );

    // Ordinary Disconnect must leave the GatewayClient reusable — the
    // connection sheet offers Reconnect. dispose() permanently poisons the
    // client and belongs only in ChatStore.dispose() during app teardown.
    _client.close();
    await _fg.stop();
    _conn = GwConnectionState.closed;
    _activeSessionId = null;
    _activeStoredSessionId = null;
    _pendingRequest = null;
    // The transport identity and the queued value prompts belong to the
    // connection that just closed: stale ids left here suppress the same
    // still-open request a reconnect re-delivers (`_requestKnown`), and an
    // old queued prompt would sit ahead of the new gateway's prompts.
    _pendingCardRequestId = null;
    _pendingValueRequests.clear();
    _clarifyAnswers.clear();
    _sessions.clear();
    _messages.clear();
    _activeGoal = null;
    _streaming = false;
    _statusLine = '';
    // Drop the tracked live state so a reconnect to a different gateway
    // never shows dots/status from the previous connection. The activity panel
    // is part of that state: a plan from the closed connection would otherwise
    // sit above an empty transcript, watermark included.
    _resetTrackedStatus();
    ++_rosterFetchSeq;
    ++_turnRosterSeq;
    ++_backgroundRosterSeq;
    _sessionDotStates.clear();
    _rosterRuntimeByStored.clear();
    _rosterBackground.clear();
    _lastGatewayStatus = '';
    _activeSessionSeenLive = false;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    // Round 73 (F8): orphan any in-flight pre-connect refresh so a slow answer
    // arriving after teardown cannot overwrite a credential saved later.
    _oauth?.orphanRefreshes();
    _eventSub?.cancel();
    _requestSub?.cancel();
    _sessRefreshTimer?.cancel();
    _processPollTimer?.cancel();
    _processPollTimer = null;
    _cancelProcessReconcile();
    _subagentPollTimer?.cancel();
    _subagentPollTimer = null;
    for (final t in _noticeTimers.values) {
      t.cancel();
    }
    _noticeTimers.clear();
    // Defensive native cleanup for app/model teardown paths that bypass the
    // explicit Disconnect/Quit action. Manifest stopWithTask remains a
    // secondary Android safeguard.
    unawaited(_fg.stop());
    _client.dispose();
    _notifier.dispose();
    if (!_notices.isClosed) unawaited(_notices.close());
    super.dispose();
  }
}
