import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'config.dart';
import 'client.dart';

/// What `GET /api/media` answered for one gateway-local image.
///
/// The distinction between the failure kinds is the point: a photo the host
/// does not have, a photo it will not serve (type or size), and a read this app
/// was not allowed to make need different words in the diagnostics line, and
/// only the first two are the host's answer.
class MediaBytes {
  const MediaBytes(
      {required this.ok,
      this.bytes,
      this.status,
      this.detail = '',
      this.mimeType = ''});

  final bool ok;
  final Uint8List? bytes;

  /// HTTP status when the endpoint answered at all.
  final int? status;
  final String detail;
  final String mimeType;
}

class ProbeResult {
  const ProbeResult({
    required this.ok,
    this.version,
    this.authRequired = false,
    this.detail = '',
  });
  final bool ok;
  final String? version;
  final bool authRequired;
  final String detail;

  String get summary => ok
      ? 'Gateway reachable${version != null ? ' (v$version)' : ''}${authRequired ? ' · OAuth gated' : ''}'
      : 'Unreachable: $detail';
}

/// Read-only HTTP checks against the gateway (public endpoints only —
/// `PUBLIC_API_PATHS`), used by the connect screen before opening the WS.
class GatewayHttp {
  GatewayHttp(this.config, {http.Client? client})
      : _client = client ?? _buildClient();

  final GatewayConfig config;
  final http.Client _client;

  void close() => _client.close();

  static http.Client _buildClient() {
    final hc = HttpClient()..userAgent = 'Talaria/1.0';
    return IOClient(hc);
  }

  Map<String, String> _headers() => config.authHeaders;

  /// GET /api/health — public liveness probe.
  Future<ProbeResult> health() async {
    try {
      final res = await _client
          .get(Uri.parse(config.httpUrl('/api/health')), headers: _headers())
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final body = _tryJson(res.body);
        return ProbeResult(
          ok: true,
          version: body?['version'] as String?,
          authRequired: body?['auth_required'] == true,
        );
      }
      return ProbeResult(ok: false, detail: 'HTTP ${res.statusCode}');
    } catch (e) {
      return ProbeResult(ok: false, detail: _netError(e));
    }
  }

  /// GET /api/status — richer public probe (version, gateway state).
  Future<ProbeResult> status() async {
    try {
      final res = await _client
          .get(Uri.parse(config.httpUrl('/api/status')), headers: _headers())
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final body = _tryJson(res.body);
        return ProbeResult(
          ok: true,
          version: body?['version'] as String?,
          authRequired: body?['auth_required'] == true,
        );
      }
      if (res.statusCode == 401) {
        return ProbeResult(
            ok: false, authRequired: true, detail: '401 — auth required');
      }
      return ProbeResult(ok: false, detail: 'HTTP ${res.statusCode}');
    } catch (e) {
      return ProbeResult(ok: false, detail: _netError(e));
    }
  }

  /// The gateway's advertised auth flows (public /api/status `auth_flows`).
  /// Returns an empty list when the gateway predates the field.
  /// [throwOnTransportError] distinguishes "the gateway did not answer"
  /// (throw, so a caller can retry a gateway that is still starting) from
  /// "it answered but advertises no flows" (empty list). Callers that only
  /// want the list keep the swallow-everything default.
  Future<List<String>> authFlows(
      {bool throwOnTransportError = false}) async {
    try {
      final res = await _client
          .get(Uri.parse(config.httpUrl('/api/status')), headers: _headers())
          .timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        if (throwOnTransportError) {
          throw GatewayError('gateway answered /api/status with '
              'HTTP ${res.statusCode}');
        }
        return const [];
      }
      final body = _tryJson(res.body);
      final flows = body?['auth_flows'];
      if (flows is! List) return const [];
      return flows.map((e) => e.toString()).toList();
    } catch (_) {
      if (throwOnTransportError) rethrow;
      return const [];
    }
  }

  /// GET /api/sessions?order=recent — the SAME roster source Hermes Desktop's
  /// chat sidebar uses (verified in web/src/components/ChatSessionList.tsx).
  /// Unlike the WS `session.list` row, REST rows carry `last_active` (the
  /// freshest stamp across the compression chain), which is what lets the
  /// roster bucket by most-recent-reply instead of creation date. Gated
  /// gateways accept the native-OAuth bearer here (dashboard_auth middleware
  /// bearer path). Returns null when REST listing is unavailable for any
  /// reason (auth mode this gateway rejects, older gateway, transport error)
  /// — the caller falls back to the WS roster unchanged.
  Future<List<Map<String, dynamic>>?> roster(
      {int limit = 100, String? excludeSources}) async {
    // The endpoint caps limit at 100 (le=100), so a generous roster like
    // Talaria's 600-row pull pages through it. ``total`` in the envelope
    // bounds the loop; a short page ends it early.
    const pageSize = 100;
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    var offset = 0;
    try {
      int? total;
      while (out.length < limit && (total == null || offset < total)) {
        final qp = <String, String>{
          'limit': '${(pageSize).clamp(1, 100)}',
          'offset': '$offset',
          'order': 'recent',
        };
        if (excludeSources != null && excludeSources.isNotEmpty) {
          qp['exclude_sources'] = excludeSources;
        }
        final uri = Uri.parse(config.httpUrl('/api/sessions'))
            .replace(queryParameters: qp);
        final res = await _client
            .get(uri, headers: {..._headers(), 'Accept': 'application/json'})
            .timeout(const Duration(seconds: 12));
        if (res.statusCode != 200) return offset == 0 ? null : out;
        final body = _tryJson(res.body);
        if (body == null) return offset == 0 ? null : out;
        final list = body['sessions'];
        if (list is! List) return offset == 0 ? null : out;
        final page = list.whereType<Map<String, dynamic>>().toList();
        for (final row in page) {
          final id = row['id'];
          if (id is String && seen.add(id)) out.add(row);
        }
        if (body['total'] is int) total = body['total'] as int;
        if (page.length < pageSize) break;
        offset += page.length;
      }
      return out;
    } catch (_) {
      return offset == 0 ? null : out;
    }
  }

  /// Read the exact listed row's fence without opening its transcript.
  Future<int?> sidebarRevision(String id) async {
    final path = '/api/sessions/${Uri.encodeComponent(id)}/mutation-snapshot';
    try {
      final res = await _client
          .get(Uri.parse(config.httpUrl(path)), headers: _headers())
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;
      final row = _tryJson(res.body);
      if (row?['session_id'] != id || row?['exists'] != true) return null;
      final revision = row?['runtime_revision'];
      return revision is int && revision >= 0 ? revision : null;
    } catch (_) {
      return null;
    }
  }

  /// Mint a single-use WS ticket on a gated gateway. Requires a valid
  /// bearer token (native OAuth) or session cookie.
  Future<String?> mintWsTicket() async {
    if (config.oauthToken.isEmpty && config.bearerToken.isEmpty) return null;
    final res = await _client
        .post(Uri.parse(config.httpUrl('/api/auth/ws-ticket')),
            headers: _headers())
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 401) {
      // The auth gate answers 401 with a JSON body naming WHY (verified
      // against the gateway: hermes_cli/dashboard_auth/middleware.py
      // _unauth_response -> {error: session_expired|unauthenticated,
      // reason, login_url}). Discarding it (the old behavior) made a dead
      // credential look like a generic network failure, which fed the
      // endless reconnect loop and left the app unable to explain itself.
      final body = _tryJson(res.body);
      final kind = (body?['error'] ?? '').toString();
      throw GatewayAuthError(
        'Gateway rejected the stored sign-in (HTTP 401)',
        sessionExpired: kind == 'session_expired',
        reason: (body?['reason'] ?? '').toString(),
        loginUrl: body?['login_url']?.toString(),
      );
    }
    if (res.statusCode != 200) {
      throw HttpException('WS ticket HTTP ${res.statusCode}');
    }
    final ticket = _tryJson(res.body)?['ticket'];
    if (ticket is! String || ticket.isEmpty) {
      throw const FormatException('Gateway returned an invalid WS ticket');
    }
    return ticket;
  }

  /// Full connect test the desktop performs: HTTP probe + WS upgrade.
  Future<ProbeResult> testConnection() async {
    final h = await health();
    if (!h.ok) return h;
    if (h.authRequired && config.oauthToken.isEmpty && config.bearerToken.isEmpty) {
      return ProbeResult(
          ok: false,
          authRequired: true,
          detail:
              'Gateway requires sign-in. Add a token or use the OAuth flow.');
    }
    final ws = GatewayClient(config);
    try {
      await ws.connect();
      await ws.request('gateway.ping', const {}, 5000);
      return h;
    } on GatewayAuthError catch (e) {
      // Issue #39: collapsing an explicit auth rejection into "Unreachable:
      // WebSocket authentication or RPC validation failed" read as a network
      // fault and sent users debugging their VPN when the gateway answered
      // fine and simply refused a dead credential. The connection reached
      // the gateway - say so, and say what the gateway said.
      return ProbeResult(
          ok: false,
          authRequired: true,
          detail: e.sessionExpired
              ? 'Reached the gateway; it ended this sign-in. Sign in again.'
              : 'Reached the gateway; it rejected this credential. Sign in again.');
    } catch (_) {
      return const ProbeResult(ok: false, detail: 'WebSocket authentication or RPC validation failed');
    } finally {
      await ws.dispose();
    }
  }

  /// GET /api/media?path=... — one gateway-local image, as bytes.
  ///
  /// Why this exists: a photo the user sent is stored on the host and the
  /// durable transcript row names it by the staged server path
  /// (`session_history.py::_build_persist_message_with_image_refs`). A phone
  /// cannot read that disk, so a reloaded conversation used to show text only.
  /// The gateway already exposes the honest read:
  /// `hermes_cli/web_routers/files.py::get_media` answers
  /// `{"data_url": "data:<mime>;base64,..."}` for a path inside its media roots,
  /// extension-allowlisted and size-capped (25 MiB), and it is auth-gated by the
  /// same bearer/`X-Hermes-Session-Token` gate this config already satisfies for
  /// `GET /api/sessions`. Failures are reported, never swallowed into "no image":
  /// 404 (gone), 413 (over the cap), 415 (type refused), 401/403 (not allowed)
  /// are different answers for the diagnostics line.
  Future<MediaBytes> mediaBytes(String path,
      {Duration timeout = const Duration(seconds: 15)}) async {
    if (path.trim().isEmpty) {
      return const MediaBytes(ok: false, detail: 'empty path');
    }
    try {
      final uri = Uri.parse(config.httpUrl('/api/media'))
          .replace(queryParameters: {'path': path});
      final res = await _client
          .get(uri, headers: {..._headers(), 'Accept': 'application/json'})
          .timeout(timeout);
      if (res.statusCode != 200) {
        return MediaBytes(
            ok: false,
            status: res.statusCode,
            detail: 'HTTP ${res.statusCode}');
      }
      final body = _tryJson(res.body);
      final dataUrl = body?['data_url'];
      if (dataUrl is! String || dataUrl.isEmpty) {
        return const MediaBytes(ok: false, status: 200, detail: 'no data_url');
      }
      final comma = dataUrl.indexOf(',');
      final head = comma == -1 ? '' : dataUrl.substring(0, comma);
      if (!head.startsWith('data:image/')) {
        return const MediaBytes(ok: false, status: 200, detail: 'not an image');
      }
      if (!head.contains(';base64')) {
        return const MediaBytes(
            ok: false, status: 200, detail: 'image data is not base64');
      }
      final Uint8List bytes;
      try {
        bytes = base64Decode(dataUrl.substring(comma + 1));
      } catch (_) {
        return const MediaBytes(
            ok: false, status: 200, detail: 'unreadable image data');
      }
      if (bytes.isEmpty) {
        return const MediaBytes(ok: false, status: 200, detail: 'empty image');
      }
      final semi = head.indexOf(';');
      return MediaBytes(
          ok: true,
          bytes: bytes,
          mimeType: semi > 5 ? head.substring(5, semi) : 'image/*');
    } catch (e) {
      return MediaBytes(ok: false, detail: _netError(e));
    }
  }

  static Map<String, dynamic>? _tryJson(String body) {
    try {
      final d = jsonDecode(body);
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  static String _netError(Object e) {
    if (e is SocketException) return e.osError?.message ?? e.message;
    if (e is TimeoutException) return 'timed out';
    return e.toString();
  }
}
