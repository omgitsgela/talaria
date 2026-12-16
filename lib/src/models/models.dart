import 'dart:collection';

/// Data models for the Talaria chat surface, decoded from tui_gateway
/// event payloads and RPC results.

class SessionRow {
  const SessionRow({
    required this.id,
    this.title = '',
    this.preview = '',
    this.startedAt = 0,
    this.lastActiveAt = 0,
    this.messageCount = 0,
    this.source = '',
    this.pinned,
    this.runtimeRevision,
    this.unread,
    this.resolvedId,
  });

  final String id;
  final String title;
  final String preview;
  final double startedAt; // unix seconds
  final double lastActiveAt; // unix seconds; 0 = gateway row lacked it
  final int messageCount;
  final String source;
  final bool? pinned; // null when the source does not report server pins
  final int? runtimeRevision;
  final bool? unread; // dashboard-only evidence
  final String? resolvedId; // physical alias from a stored picker row

  /// What "most recent" means for this row: the gateway's last-activity
  /// stamp when the source provided one, else creation time. REST
  /// /api/sessions rows carry `last_active`; the WS `session.list` row does
  /// not, so a fallback fetch leaves this 0 and we degrade to startedAt —
  /// which is exactly the pre-1.4.6 behavior, never a wrong zero-bucket.
  double get effectiveActivity => lastActiveAt > 0 ? lastActiveAt : startedAt;

  factory SessionRow.fromJson(Map<String, dynamic> j, {bool dashboard = true}) =>
      SessionRow(
        id: (j['id'] ?? j['resolved_id'] ?? '') as String,
        title: (j['title'] ?? '') as String,
        preview: (j['preview'] ?? '') as String,
        startedAt:
            j['started_at'] is num ? (j['started_at'] as num).toDouble() : 0,
        lastActiveAt: j['last_active'] is num
            ? (j['last_active'] as num).toDouble()
            : (j['last_active_at'] is num
                ? (j['last_active_at'] as num).toDouble()
                : 0),
        messageCount: j['message_count'] is int ? j['message_count'] as int : 0,
        source: (j['source'] ?? '') as String,
        pinned: j['pinned'] is bool ? j['pinned'] as bool : null,
        unread: dashboard && j['unread'] is bool ? j['unread'] as bool : null,
        resolvedId:
            j['resolved_id'] is String ? j['resolved_id'] as String : null,
        runtimeRevision: j['runtime_revision'] is int
            ? j['runtime_revision'] as int
            : null,
      );

  SessionRow copyWithTitle(String title) => _copy(title: title);

  SessionRow copyWithSidebar({bool? pinned, int? revision}) =>
      _copy(pinned: pinned, revision: revision);

  SessionRow _copy({String? title, bool? pinned, int? revision}) => SessionRow(
        id: id,
        title: title ?? this.title,
        preview: preview,
        startedAt: startedAt,
        lastActiveAt: lastActiveAt,
        messageCount: messageCount,
        source: source,
        pinned: pinned ?? this.pinned,
        runtimeRevision: revision ?? runtimeRevision,
        unread: unread,
        resolvedId: resolvedId,
      );
}

/// A live TUI session from `session.active_list` (process-local, not the
/// DB roster). Mirrors the desktop's multi-session footer row.
class ActiveRow {
  const ActiveRow({
    required this.id,
    this.title = '',
    this.model = '',
    this.cwd = '',
    this.isCurrent = false,
    this.running = false,
    this.status = '',
    this.sessionKey = '',
  });

  final String id;
  final String title;
  final String model;
  final String cwd;
  final bool isCurrent;
  final bool running;

  /// Gateway `session.active_list` status: `idle`, `working`, `waiting`
  /// (clarify/approval pending), or `starting`. Empty on older gateways.
  final String status;

  /// The STORED session key for this live session (`session_key` field).
  /// `id` is the runtime sid; roster rows are stored keys, so matching them
  /// against the live list needs this.
  final String sessionKey;

  factory ActiveRow.fromJson(Map<String, dynamic> j) => ActiveRow(
        id: (j['session_id'] ?? j['id'] ?? '') as String,
        title: (j['title'] ?? j['name'] ?? '') as String,
        model: (j['model'] ?? '') as String,
        cwd: (j['cwd'] ?? j['working_dir'] ?? '') as String,
        isCurrent: j['is_current'] == true || j['current'] == true,
        running: j['running'] == true ||
            j['busy'] == true ||
            j['status'] == 'working',
        status: (j['status'] ?? '') as String,
        sessionKey: (j['session_key'] ?? '') as String,
      );
}

/// The kind of a single, ordered segment of an assistant turn. The gateway
/// emits an assistant turn as an INTERLEAVED stream — think, call a tool,
/// think more, write some text, call another tool, finish — so the true
/// transcript is a sequence, not three separate buckets.
enum MessagePartKind { text, reasoning, tool }

/// One ordered segment of a turn. A [ChatMessage] is an ordered list of these,
/// preserving the order in which thinking / tool calls / prose actually
/// occurred (mirrors the desktop's ordered `parts` model).
class MessagePart {
  MessagePart(this.kind, {this.text = '', this.tool});
  final MessagePartKind kind;

  /// Prose (kind == text) or reasoning (kind == reasoning).
  String text;

  /// The tool call (kind == tool).
  ToolActivity? tool;
}

/// An out-of-band notice the gateway pushes BY KEY
/// (`tui_gateway/contracts/events.py::NotificationShowPayload`).
///
/// Fired for host-level facts the transcript never carries: the low-disk
/// auto-prune question, a slow model build, a credits warning, a sticky sign-in
/// link (`gateway/plugin_messages.py` re-publishes the SAME key on an edit and
/// withdraws it with `notification.clear`). Replacing by key and withdrawing by
/// key is the contract; stacking them leaves stale text permanently on screen.
class GatewayNotice {
  GatewayNotice({
    required this.key,
    required this.text,
    this.level = 'info',
    this.kind = 'sticky',
    this.ttlMs,
    this.detail = '',
  });

  final String key;
  final String text;

  /// info | warn | error | success
  final String level;

  /// sticky | ttl | agent
  final String kind;

  /// Self-expiry for `kind: ttl`; null means it stays until cleared.
  final int? ttlMs;

  /// The full text behind a short `text` (Desktop shows it in the toast body).
  final String detail;
}

/// A turn the gateway has admitted and not finished: a row of the canonical
/// snapshot's `pending` list (`CanonicalPendingAdmission`,
/// `tui_gateway/contracts/canonical_sessions.py`) and of every `session.info`
/// frame that list is published on (`session_authority.py::_publish_pending`).
///
/// This app read none of it until round 71, and the cost was the one state
/// where ignoring it is expensive. When the gateway restarts mid-turn, boot
/// marks the turn its dead owner had claimed as `unknown` and never replays it
/// (`_admission_store.py::recover_session_inputs`), and the drain refuses the
/// WHOLE FIFO behind it until a human acknowledges it
/// (`session_authority.py`, `if any(row['status'] == 'unknown' ...): raise
/// AuthorityRefusal('unknown_execution')`). A viewer that never looked at
/// `pending` shows a working conversation that can never produce a reply, offers
/// a Stop button that is a no-op on a row that is not running, and has no way to
/// reach the verb that un-pauses it — while Hermes Desktop's Discard does.
class ServerPendingAdmission {
  ServerPendingAdmission({
    required this.admissionId,
    required this.status,
    this.text = '',
    this.inputId = '',
    this.sequence = 0,
    this.outcome = '',
    this.authorityEpoch,
    this.executionGeneration,
    this.steering = false,
  });

  static const statusQueued = 'queued';
  static const statusStarted = 'started';
  static const statusUnknown = 'unknown';
  static const statusTerminal = 'terminal';

  /// What the retire verbs answer with (`AdmissionStatus`,
  /// `tui_gateway/contracts/canonical.py`).
  final String admissionId;

  /// `queued` | `started` | `unknown` | `terminal`.
  final String status;

  /// The user's own text, as the gateway stored it. Desktop shows it on the
  /// bubble this row becomes.
  final String text;
  final String inputId;
  final int sequence;
  final String outcome;

  /// The epoch of the owner that held the turn — NOT the snapshot's epoch.
  ///
  /// `recover_session_inputs` deliberately leaves the dead owner's value in
  /// place, so a snapshot with `authority_epoch: 3` legitimately carries a lost
  /// row stamped `2`. Comparing this to the snapshot epoch hides exactly the row
  /// that needs discarding.
  final int? authorityEpoch;

  /// The fence `prompt.resolve_unknown` must present: the ADMISSION's generation
  /// (stamped at claim, `_admission_store.py`), which is a different field from
  /// the snapshot's `execution_generation` even when the two coincide today.
  final int? executionGeneration;

  /// A queued correction of the running turn rather than a new turn.
  final bool steering;

  /// A turn lost across an owner restart: `unknown` is precisely that, per
  /// `prompt.resolve_unknown`'s own docstring ("a turn lost across an owner
  /// restart ... Never requeues the lost input").
  bool get lost => status == statusUnknown;
  bool get queued => status == statusQueued;
  bool get started => status == statusStarted;

  static ServerPendingAdmission? parse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['admission_id'];
    if (id is! String || id.isEmpty) return null;
    final gen = raw['execution_generation'];
    final epoch = raw['authority_epoch'];
    final seq = raw['sequence'];
    return ServerPendingAdmission(
      admissionId: id,
      status: (raw['status'] ?? '').toString(),
      text: (raw['text'] ?? '').toString(),
      inputId: (raw['input_id'] ?? '').toString(),
      sequence: seq is num ? seq.toInt() : 0,
      outcome: (raw['outcome'] ?? '').toString(),
      authorityEpoch: epoch is num ? epoch.toInt() : null,
      executionGeneration: gen is num ? gen.toInt() : null,
      steering: raw['steering'] == true,
    );
  }

  /// Rows of a `pending` value. A value that is not a list yields an empty
  /// list: callers must distinguish "no such key" from "an empty list" BEFORE
  /// calling this, because only the latter is evidence that nothing is blocked.
  static List<ServerPendingAdmission> parseList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (parse(row) != null) parse(row)!,
    ];
  }
}

/// A billing scope step-up waiting on a human (`billing.step_up.verification`).
/// Nothing else on a phone can unblock the parked flow, so the URL and code have
/// to be readable somewhere.
class BillingStepUp {
  BillingStepUp({required this.userCode, required this.verificationUrl});

  final String userCode;
  final String verificationUrl;
}

class ChatMessage {
  ChatMessage({
    required this.role,
    String text = '',
    List<ToolActivity>? tools,
    String reasoning = '',
    bool pending = false,
    String? error,
    this.time,
    List<MessagePart>? parts,
    List<String> attachments = const <String>[],
  })  : _id = _nextChatMessageId++,
        _pending = pending,
        _error = error,
        // Always own a MUTABLE copy: hydrators pass const/frozen lists, and
        // the history reconciler later mutates refs via setAttachments.
        _attachments = List<String>.from(attachments),
        _parts = parts != null ? List<MessagePart>.from(parts) : <MessagePart>[] {
    // Hydration / legacy construction: seed an ordered part list from the
    // bucket fields in canonical order (thinking precedes action precedes
    // answer). Live streaming builds the list order-preserving via the
    // append* mutators instead.
    if (parts == null) {
      if (reasoning.isNotEmpty) {
        _parts.add(MessagePart(MessagePartKind.reasoning, text: reasoning));
      }
      for (final t in (tools ?? const <ToolActivity>[])) {
        _parts.add(MessagePart(MessagePartKind.tool, tool: t));
      }
      if (text.isNotEmpty) {
        _parts.add(MessagePart(MessagePartKind.text, text: text));
      }
    }
    _effectiveReasoning = reasoning;
  }

  final String role; // user | assistant
  final List<MessagePart> _parts;

  /// Attachment refs carried BY the message itself: `@image:<staged path>`
  /// and `@file:<ref>` tokens. The bubble renders these as a thumbnail or a
  /// file chip, so a sent attachment always leaves a visible trace in the
  /// transcript instead of hiding inside the text (issue #33). They arrive
  /// two ways: the store sets them on its own optimistic row, and the
  /// hydrators parse them out of the gateway's persisted text (the gateway
  /// persists a user's images as trailing `@image:` lines,
  /// `tui_gateway/session_history.py` `_build_persist_message_with_image_refs`).
  final List<String> _attachments;
  List<String> get attachments => List.unmodifiable(_attachments);

  /// Replace the message's attachment refs (bumps revision so the row
  /// repaints). Used by the history reconciler when a durable read carries
  /// fresher refs than the retained row - without this, a merge that keeps
  /// the message object would silently drop the new attachment (#33 fix,
  /// round-56 review finding 1).
  void setAttachments(List<String> refs) {
    if (_attachments.length == refs.length) {
      var same = true;
      for (var i = 0; i < refs.length; i++) {
        if (_attachments[i] != refs[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _attachments
      ..clear()
      ..addAll(refs);
    _bumpRevision(content: true);
  }

  /// The gateway's ref token grammar: `@image:`/`@file:` plus a bare path or
  /// a quoted value (`format_reference_value` quotes values containing
  /// spaces). Mirrors the gateway's own `_IMAGE_REF_RE`.
  static const _refGrammar =
      r'''@(?:file|image):(?:`[^`]*`|"[^"]*"|'[^']*'|\S+)''';
  static final RegExp _wholeRefLine = RegExp('^$_refGrammar\$');

  /// Number of markdown fence markers (``` or ~~~) in [lines]. An ODD count
  /// means the text's tail is inside an unclosed code block, where a
  /// `@file:`/`@image:` look-alike is literal code, not an attachment.
  static int _fenceCount(List<String> lines) {
    var count = 0;
    for (final line in lines) {
      final t = line.trimLeft();
      if (t.startsWith('```') || t.startsWith('~~~')) count++;
    }
    return count;
  }

  /// Split a hydrated message's text into the display text and the attachment
  /// refs it carries. Trailing ref lines (the gateway's persisted image form)
  /// and leading ref tokens (the store's own `@file:` prepend form) are both
  /// recognized and removed from the display text, so the token never renders
  /// as raw text in a bubble. Mirrors the desktop's `extractImageRefs` and the
  /// gateway's own projection stripping.
  static ({String text, List<String> refs}) extractAttachmentRefs(
      String content) {
    final refs = <String>[];
    final lines = content.split('\n');
    // Trailing ref lines: the gateway's persisted image form (caption first,
    // `@image:` directives last). Mirrors `_IMAGE_REF_RE` full-match-per-line,
    // which anchors the token at the LINE START: a ref the gateway persisted
    // is never indented. An indented look-alike (`    @file:notes.txt` inside
    // a code sample) is literal text the user wrote, and the gateway's own
    // projection never strips it - so the app must not either (round-56
    // review finding 6).
    //
    // Open fences: with an ODD number of fence markers the trailing region
    // sits inside an unclosed code block, and every trailing line there is
    // literal code. Closed fences pair up (even), so ordinary fenced samples
    // keep their extraction - the gateway appends real refs AFTER the text.
    while (lines.isNotEmpty &&
        _wholeRefLine.hasMatch(lines.last) &&
        _fenceCount(lines) % 2 == 0) {
      refs.insert(0, lines.removeLast());
    }
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    // Leading ref tokens: the store's own `@file:` prepend form. A token must
    // end at whitespace or end-of-line, so a name that merely starts like a
    // token is not mistaken for one.
    while (lines.isNotEmpty) {
      final first = lines.first;
      final m = RegExp(
              r'''^(@(?:file|image):(?:`[^`]*`|"[^"]*"|'[^']*'|\S+))(?=\s|$)''')
          .firstMatch(first);
      if (m == null) break;
      refs.add(m.group(1)!);
      final rest = first.substring(m.end);
      if (rest.trim().isEmpty) {
        lines.removeAt(0);
      } else {
        lines[0] = rest.trimLeft();
      }
    }
    while (lines.isNotEmpty && lines.first.trim().isEmpty) {
      lines.removeAt(0);
    }
    return (text: lines.join('\n'), refs: refs);
  }

  /// Strip the ref token's quoting (the gateway quotes values containing
  /// spaces with backticks or quotes).
  static String unwrapAttachmentRef(String ref) {
    final value = ref.startsWith('@image:')
        ? ref.substring(7)
        : ref.startsWith('@file:')
            ? ref.substring(6)
            : ref;
    if (value.length >= 2) {
      for (final q in ['`', '"', "'"]) {
        if (value.startsWith(q) && value.endsWith(q)) return value.substring(1, value.length - 1);
      }
    }
    return value;
  }

  /// Monotonic identity for "this message's CONTENT changed" (row
  /// memoization) and "this message changed at all" (widget equality).
  /// Bumped by every content mutator below and by the [pending]/[error]
  /// setters. [revision] is the superset: the widget's `==` uses it so ANY
  /// visible-state change rebuilds exactly the row that changed.
  int _contentRevision = 0;
  int _revision = 0;

  int get contentRevision => _contentRevision;

  /// The message's full mutable-state generation: content AND pending/error.
  /// Used by [operator ==] so a widget built from this message is considered
  /// equal to one rebuilt from it only when nothing the widget renders can
  /// have changed (theme/markdown prefs are inherited widgets that rebuild
  /// dependents independently of `==`).
  int get revision => _revision;

  /// Stable instance identity, shared by [copy] snapshots. The transcript
  /// builder keys the row-widget memo bookkeeping (and tests) on this, so a
  /// snapshot and its live message map to the same entry.
  int get testMessageId => _id;

  /// Per-instance identity: distinguishes two messages whose fields are
  /// otherwise equal (two empty user messages in one transcript).
  final int _id;

  static int _nextChatMessageId = 0;

  void _bumpRevision({bool content = false}) {
    _revision++;
    if (content) {
      _contentRevision++;
      _invalidateCaches();
    }
  }

  /// The ordered segments, in the order they occurred.
  ///
  /// An unmodifiable VIEW over the internal list: O(1), no copy. Never
  /// retain it across mutations — read it during a build.
  List<MessagePart> get parts => UnmodifiableListView<MessagePart>(_parts);

  // ── Ordered, order-preserving mutations (live streaming) ────────────

  /// Append prose, extending a trailing text run or starting a new one.
  void appendText(String s) {
    if (s.isEmpty) return;
    if (_parts.isNotEmpty && _parts.last.kind == MessagePartKind.text) {
      _parts.last.text += s;
    } else {
      _parts.add(MessagePart(MessagePartKind.text, text: s));
    }
    _bumpRevision(content: true);
  }

  /// Append a reasoning chunk, extending a trailing reasoning run or starting
  /// a new one (this is what keeps a "thought → tool → more thought" turn
  /// ordered instead of collapsing it into one pre-tool blob).
  void appendReasoning(String s) {
    if (s.isEmpty) return;
    if (_parts.isNotEmpty && _parts.last.kind == MessagePartKind.reasoning) {
      _parts.last.text += s;
    } else {
      _parts.add(MessagePart(MessagePartKind.reasoning, text: s));
    }
    _bumpRevision(content: true);
  }

  void addTool(ToolActivity t) {
    _parts.add(MessagePart(MessagePartKind.tool, tool: t));
    _bumpRevision(content: true);
  }

  /// Replace the most recent text run with an authoritative text segment (a
  /// `message.interim` seals the segment that was streaming; a
  /// `message.complete` finalizes it). Prose that was already interleaved with
  /// earlier tools is preserved.
  ///
  /// The target is the LAST TEXT part, which is NOT necessarily `_parts.last`:
  /// a `tool.start` for the action that commentary introduced can land between
  /// the streamed deltas and the seal. Appending in that case printed the same
  /// sentence twice, once on each side of the tool block (reported
  /// 2026-09-16). The desktop replaces rather than appends for the same
  /// reason (`mergeFinalAssistantText` in apps/desktop/src/lib/chat-messages).
  void setText(String v) {
    final idx = _parts.lastIndexWhere((p) => p.kind == MessagePartKind.text);
    if (idx < 0) {
      if (v.isNotEmpty) _parts.add(MessagePart(MessagePartKind.text, text: v));
    } else if (v.isEmpty) {
      _parts.removeAt(idx);
    } else {
      _parts[idx].text = v;
    }
    _bumpRevision(content: true);
  }

  /// Overwrite the message's text parts with [texts] in order, preserving any
  /// reasoning/tool parts (used by the history merge, which reconciles only
  /// the prose of a stable-role message).
  void setTextParts(Iterable<String> texts) {
    _parts.removeWhere((p) => p.kind == MessagePartKind.text);
    for (final t in texts) {
      if (t.isNotEmpty) _parts.add(MessagePart(MessagePartKind.text, text: t));
    }
    _bumpRevision(content: true);
  }

  // ── Reads (bucket views over the ordered parts) ─────────────────────
  // These are HOT: the bubble calls [text]/[tools] on every rebuild of
  // every visible row, on every store notification. The derived values are
  // cached and invalidated by the mutators below, so a steady read is O(1)
  // instead of an O(parts) scan + string concatenation per call.

  String? _textCache;
  String? _reasoningCache;
  List<ToolActivity>? _toolsCache;

  /// Invalidate the derived caches. Every mutator that changes the part
  /// contents MUST call this — forgetting it here is a stale-read bug.
  void _invalidateCaches() {
    _textCache = null;
    _reasoningCache = null;
    _toolsCache = null;
  }

  /// All prose, in order.
  String get text {
    var c = _textCache;
    if (c == null) {
      final b = StringBuffer();
      for (final p in _parts) {
        if (p.kind == MessagePartKind.text) b.write(p.text);
      }
      c = _textCache = b.toString();
    }
    return c;
  }

  /// All reasoning across every reasoning run, in order.
  String get reasoning {
    var c = _reasoningCache;
    if (c == null) {
      final b = StringBuffer();
      for (final p in _parts) {
        if (p.kind == MessagePartKind.reasoning) b.write(p.text);
      }
      c = _reasoningCache = b.toString();
    }
    return c;
  }

  /// Every tool call, in order (the list is a snapshot, the tool objects
  /// are the live instances).
  List<ToolActivity> get tools {
    var c = _toolsCache;
    if (c == null) {
      final out = <ToolActivity>[];
      for (final p in _parts) {
        if (p.kind == MessagePartKind.tool) out.add(p.tool!);
      }
      c = _toolsCache = out;
    }
    return c;
  }

  ToolActivity? get lastTool {
    for (var i = _parts.length - 1; i >= 0; i--) {
      if (_parts[i].kind == MessagePartKind.tool) return _parts[i].tool;
    }
    return null;
  }

  /// The raw trace text always lives in [reasoning] (never destroyed by
  /// show/hide). [effectiveReasoning] is the DISPLAY view: the store blanks
  /// it when traces are hidden and restores it on reveal, mirroring the
  /// per-message contract the round 8 tests pin.
  String _effectiveReasoning = '';
  String get effectiveReasoning => _effectiveReasoning;

  /// Setting the DISPLAY view bumps [revision] whenever the value actually
  /// changed. The bubble's build memo is gated on [revision], and hiding or
  /// showing traces changes ONLY this display view (issue #8): without the
  /// bump, flipping the setting repainted nothing until some unrelated
  /// content change happened to land. Conditional on an actual change so
  /// rows whose value was already correct do not rebuild — the memoization
  /// win survives the toggle.
  set effectiveReasoning(String v) {
    if (_effectiveReasoning != v) {
      _effectiveReasoning = v;
      _bumpRevision();
    }
  }

  /// Local authoring time of this message (from the gateway's `timestamp`,
  /// Unix seconds, or `DateTime.now()` for optimistic local appends). Drives
  /// the transcript's time-category section breaks. Null when unknown.
  DateTime? time;
  bool _pending;
  bool get pending => _pending;
  set pending(bool v) {
    if (_pending != v) {
      _pending = v;
      _bumpRevision();
    }
  }
  String? _error;
  String? get error => _error;
  set error(String? v) {
    if (_error != v) {
      _error = v;
      _bumpRevision();
    }
  }

  bool get isEmpty =>
      _parts.isEmpty ||
      _parts.every((p) => p.kind == MessagePartKind.text && p.text.isEmpty);

  /// A shallow snapshot of this message: the SAME [role]/[time]/identity and
  /// the SAME parts list, but a frozen [revision]. Used only to memoize the
  /// row WIDGET in the transcript builder — snapshots never enter the live
  /// transcript's `_messages` list, so the store's mutation paths can't alias
  /// them.
  ChatMessage copy() => ChatMessage._copy(
        id: _id,
        role: role,
        parts: _parts,
        attachments: _attachments,
        effectiveReasoning: _effectiveReasoning,
        time: time,
        pending: _pending,
        error: _error,
        contentRevision: _contentRevision,
        revision: _revision,
      );

  ChatMessage._copy({
    required int id,
    required String role,
    required List<MessagePart> parts,
    required List<String> attachments,
    required String effectiveReasoning,
    required DateTime? time,
    required bool pending,
    required String? error,
    required int contentRevision,
    required int revision,
  })  : _id = id,
        role = role,
        _parts = parts,
        _attachments = attachments,
        _effectiveReasoning = effectiveReasoning,
        time = time,
        _pending = pending,
        _error = error,
        _contentRevision = contentRevision,
        _revision = revision;

  /// Equality over everything a rendered row depends on: instance identity,
  /// role, time, and the [revision] generation (content AND pending/error).
  /// Two snapshots of the same message at the same revision compare equal,
  /// which is exactly what the row-widget memoization compares.
  @override
  bool operator ==(Object other) =>
      other is ChatMessage &&
      other._id == _id &&
      other.role == role &&
      other.time == time &&
      other._revision == _revision;

  @override
  int get hashCode => Object.hash(_id, role, time, _revision);
}

class ToolActivity {
  ToolActivity({
    required this.name,
    this.toolId,
    this.state = ToolState.running,
    this.preview,
    this.summary,
    this.startedAt = 0,
    this.images = const [],
  });

  final String name;
  final String? toolId;
  ToolState state;
  String? preview;
  String? summary;
  double startedAt;

  /// Fetchable image sources this tool's result named, in result order. A tool
  /// that generates or downloads a picture reports it here, and the transcript
  /// shows it. Empty for every other tool.
  List<String> images;

  factory ToolActivity.fromEvent(Map<String, dynamic> j) => ToolActivity(
        name: (j['name'] ?? 'tool') as String,
        toolId: j['tool_id'] as String?,
        preview: (j['context'] ??
            j['preview'] ??
            j['command'] ??
            j['args']?.toString()) as String?,
      );
}

enum ToolState { running, done, error, generated }

/// Fetchable image sources inside a gateway tool result.
///
/// The gateway hands a client the PARSED result of a tool, and a tool that
/// generates or downloads a picture names it there: an `image` field holding a
/// URL, an `images` list, a nested `url`. Only sources this device can actually
/// fetch are returned, meaning an http(s) link to an image file or a data URL.
/// A server-side path is skipped on purpose: promising an image the phone cannot
/// load would be worse than showing nothing, so those keep the placeholder.
List<String> fetchableImageSources(Object? result, {int depth = 0}) {
  if (result == null || depth > 4) return const [];
  final found = <String>[];
  const keys = [
    'image',
    'image_url',
    'url',
    'urls',
    'images',
    'data_url',
    'result',
  ];
  const imagePath =
      r'\.(png|jpe?g|gif|webp|bmp|avif|heic)$';

  void consider(Object? value) {
    if (value is String) {
      final candidate = value.trim();
      if (candidate.startsWith('data:image/')) {
        if (!found.contains(candidate)) found.add(candidate);
        return;
      }
      if (!candidate.startsWith('http://') && !candidate.startsWith('https://')) {
        return;
      }
      final path = Uri.tryParse(candidate)?.path ?? '';
      if (RegExp(imagePath, caseSensitive: false).hasMatch(path) &&
          !found.contains(candidate)) {
        found.add(candidate);
      }
      return;
    }
    if (value is Map) {
      for (final key in keys) {
        if (value.containsKey(key)) consider(value[key]);
      }
      return;
    }
    if (value is List) {
      for (final item in value) {
        consider(item);
      }
    }
  }

  consider(result);
  return found;
}

/// A message the user queued to run after the current turn.
///
/// Held by the CLIENT rather than handed to the gateway, and that is the whole
/// point: the gateway keeps one queued prompt and offers no way to change it,
/// while a message that lives here has not committed anywhere yet, so it can be
/// edited or dropped before the running turn ends and it is sent. Mirrors the
/// desktop's composer queue, which persists its entries for the same reason.
class QueuedPrompt {
  QueuedPrompt({
    required this.id,
    required this.text,
    this.sessionId = '',
    double? queuedAt,
  }) : queuedAt =
            queuedAt ?? DateTime.now().millisecondsSinceEpoch.toDouble();

  final String id;
  String text;

  /// The conversation it belongs to, so a queue survives switching away and
  /// back. Empty means it belongs to whatever session is active when it drains.
  String sessionId;
  double queuedAt;

  Map<String, dynamic> toJson() =>
      {'id': id, 'text': text, 'session': sessionId, 'at': queuedAt};

  static QueuedPrompt? fromJson(Map<String, dynamic> j) {
    final id = (j['id'] ?? '').toString();
    final text = (j['text'] ?? '').toString();
    if (id.isEmpty || text.trim().isEmpty) return null;
    final at = j['at'];
    return QueuedPrompt(
      id: id,
      text: text,
      sessionId: (j['session'] ?? '').toString(),
      queuedAt: at is num ? at.toDouble() : null,
    );
  }
}

/// A steer the running turn has ACCEPTED but not yet shown in history.
///
/// Unlike [QueuedPrompt] this is not editable or droppable and is never
/// persisted: a canonical `session.steer` / `session.redirect` creates no
/// admission row and publishes no pending rows, and there is no withdraw verb
/// (`gateway/session_busy_controls.py`). The only mid-turn evidence is the
/// control's own ACK, so this is an ACK-driven, display-only record that the
/// store clears at the turn boundary, when the steer lands in history as a user
/// row. [generation] is the execution generation the correction was fenced on.
class PendingSteer {
  PendingSteer({
    required this.id,
    required this.text,
    required this.sessionId,
    required this.generation,
  });

  final String id;
  final String text;

  /// The conversation it belongs to (the STORED key), so the ownership filter
  /// hides it while another conversation is on screen.
  final String sessionId;
  final int generation;
}

class ModelOption {
  const ModelOption({
    required this.slug,
    this.provider,
    this.providerName,
    this.isCurrent = false,
    this.authenticated = true,
    required this.bare,
  });
  final String slug;
  final String? provider;

  /// Human-readable provider name (gateway `name`). Falls back to the
  /// provider slug in the UI when null/empty.
  final String? providerName;

  /// Bare model id with any `provider/` prefix the gateway echoes stripped.
  /// Matching the live "current model" against this (plus the provider)
  /// keeps the picker's checkmark correct after a switch — the gateway may
  /// echo the model as `provider/model` while the row slug is unprefixed.
  final String bare;

  /// Gateway's load-time "is this the active model" flag. Stale after any
  /// in-app switch; the store's live `modelIsCurrent` is the source of truth
  /// for the UI.
  final bool isCurrent;
  final bool authenticated;

  String get label => slug.length > 42 ? '${slug.substring(0, 39)}…' : slug;
}

class ProfileInfo {
  const ProfileInfo(
      {required this.name, this.isDefault = false, this.description = ''});
  final String name;
  final bool isDefault;
  final String description;
}

/// A provider and the models it offers, in first-seen order. Used by the
/// settings screen to render the model picker as collapsible per-provider
/// categories instead of one flat list.
///
/// NOTE: "current" is NOT stored here — the gateway bakes it in once at load
/// time. The picker asks the store (`providerIsCurrent`) for the live state.
class ProviderGroup {
  const ProviderGroup({
    required this.slug,
    required this.name,
    required this.models,
  });

  /// Gateway provider slug (the routing key, e.g. `openai`, `custom:lab`).
  final String slug;

  /// Human-readable provider label (falls back to [slug] when the gateway
  /// did not supply a name).
  final String name;
  final List<ModelOption> models;

  bool get allUnauthenticated =>
      models.isNotEmpty && models.every((m) => !m.authenticated);
}

/// Structured outcome of a model-switch attempt via `config.set model`.
///
/// The gateway's `confirm_required` handshake means a model switch may need
/// explicit user approval before applying. [SetModelStatus] distinguishes the
/// three outcomes so callers can present the right UI.
/// [deferred] is a real gateway outcome, not a failure: a switch requested
/// while a turn is streaming is stashed and applied at the NEXT turn start (the
/// gateway deliberately displays the pick meanwhile). Callers must not present
/// it as already active.
enum SetModelStatus { success, confirmRequired, error, disconnected, deferred }

class SetModelResult {
  const SetModelResult({
    required this.status,
    this.value = '',
    this.confirmMessage = '',
    this.error = '',
  });

  final SetModelStatus status;
  final String value;
  final String confirmMessage;
  final String error;

  bool get isSuccess => status == SetModelStatus.success;
  bool get isConfirmRequired => status == SetModelStatus.confirmRequired;
  bool get isError => status == SetModelStatus.error;

  /// Human-readable message for UI display (snackbar, dialog, etc.).
  String get message {
    switch (status) {
      case SetModelStatus.success:
        return value;
      case SetModelStatus.confirmRequired:
        return confirmMessage.isNotEmpty
            ? confirmMessage
            : 'This model may be expensive. Confirm to proceed?';
      case SetModelStatus.error:
        return error;
      case SetModelStatus.disconnected:
        return 'Not connected';
      case SetModelStatus.deferred:
        return value.isEmpty
            ? 'Applies from the next turn'
            : 'Model: $value (applies from the next turn)';
    }
  }
}

/// Outcome of a `command.dispatch`-style structured slash response.
///
/// `slash.exec` returns a plain `{output: ...}` for worker-executed commands
/// (`/help`, `/model`, `/compress`). For the pending-input built-ins
/// (`/queue`, `/steer`, `/retry`, `/goal`, `/undo`, …) it returns a structured
/// directive the client must ACT on — the same contract the desktop's
/// `parseCommandDispatch` consumes:
///   - `send`:    submit `message` as a prompt (works mid-turn — the gateway
///                busy-queues it). `notice` is an optional system line to show
///                first (e.g. `/goal`'s "⊙ Goal set …").
///   - `prefill`: drop `message` into the composer for editing (`/undo`).
///   - `exec`:    display-only `output`.
///   - `alias`:   re-run the command named by `target`.
///   - `skill`:   submit the expanded skill body in `message` (never render it).
class SlashDispatch {
  const SlashDispatch({
    required this.type,
    this.message = '',
    this.notice = '',
    this.output = '',
    this.target = '',
  });

  /// One of `send`, `prefill`, `exec`, `alias`, `skill`. Empty for the
  /// guard/no-op path.
  final String type;
  final String message;
  final String notice;
  final String output;
  final String target;

  bool get isSend => type == 'send';
  bool get isPrefill => type == 'prefill';
  bool get isExec => type == 'exec';
  bool get isAlias => type == 'alias';
  bool get isSkill => type == 'skill';

  /// Display text for display-only results (falls back to the notice).
  String get display => output.isNotEmpty ? output : notice;
}

/// One entry of the gateway's task list.
///
/// The gateway publishes the WHOLE list on every change (`todo.updated`,
/// `tool_progress._normalize_todo_state` → `{todos: [...], revision: N}`), so
/// the app never merges deltas — it replaces the snapshot and keeps the
/// revision as a watermark. [status] is the gateway's own word: `pending`,
/// `in_progress`, `completed` or `cancelled`.
class TodoItem {
  TodoItem({
    required this.id,
    required this.content,
    required this.status,
    this.parent = '',
  });

  final String id;
  final String content;
  final String status;

  /// Optional parent id for a nested subtask.
  final String parent;

  bool get isDone => status == 'completed';
  bool get isCancelled => status == 'cancelled';
  bool get isInProgress => status == 'in_progress';

  /// A row the reader can tick: neither open nor already finished.
  bool get isSettled => isDone || isCancelled;

  /// Parse one `todo.updated` snapshot; junk entries are skipped rather than
  /// crashing the transcript, and a non-list payload yields an empty list.
  static List<TodoItem> fromSnapshot(Object? todos) {
    if (todos is! List) return const [];
    final out = <TodoItem>[];
    for (final t in todos) {
      if (t is! Map) continue;
      final id = (t['id'] ?? '').toString();
      final content = (t['content'] ?? '').toString().trim();
      if (id.isEmpty && content.isEmpty) continue;
      out.add(TodoItem(
        id: id,
        content: content,
        status: (t['status'] ?? 'pending').toString(),
        parent: (t['parent'] ?? '').toString(),
      ));
    }
    return out;
  }
}

/// A delegated subagent, as the PARENT session's `subagent.*` events describe
/// it (`tui_gateway/tool_progress._subagent_payload`).
///
/// The gateway relays the child's lifecycle onto the parent's sid so a viewer
/// can show the branch it kicked off; the child's own token stream is mirrored
/// onto the child session and is deliberately not sent here (`subagent.text` is
/// skipped on the parent). Identity fields are optional on the wire — older
/// emitters omit them — so [id] falls back to a positional key.
class SubagentActivity {
  SubagentActivity({
    required this.id,
    this.goal = '',
    this.model = '',
    this.status = 'running',
    this.toolName = '',
    this.toolPreview = '',
    this.toolCount = 0,
    this.apiCalls = 0,
    this.depth = 1,
    this.summary = '',
    this.taskCount = 1,
    this.taskIndex = 0,
    DateTime? startedAt,
    DateTime? updatedAt,
  })  : startedAt = startedAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  final String id;
  String goal;
  String model;

  /// Gateway vocabulary. `running` until a terminal status arrives; the
  /// failure words the gateway itself uses are `failed`, `error`, `timeout`.
  String status;

  /// The tool the child is currently inside, when the relay says so.
  String toolName;
  String toolPreview;
  int toolCount;
  int apiCalls;
  int depth;
  String summary;
  int taskCount;
  int taskIndex;
  DateTime startedAt;
  DateTime updatedAt;

  /// Why this row stopped claiming to run, in words, when the reason is not one
  /// of the gateway's own status words. The host's live roster
  /// (`tools/delegate_tool_registry.py::_active_subagents`, projected by
  /// `tui_gateway/methods_subagents.py::_visible_subagent_records`) forgets a
  /// child once it ends, and the terminal relay frame went to whichever
  /// transport was attached at that moment (`server.py`, `write_json`). So a
  /// child this app knew only from a live frame can simply stop being listed —
  /// that says the work is over, not that it succeeded, and the panel says so.
  String note = '';

  /// Whether anything with authority said HOW this child ended. A terminal
  /// status from the relay or the roster is that kind of answer; the host just
  /// stopping listing it is not. The glyph draws a completion check only for the
  /// first, mirroring `BackgroundActivity.outcomeKnown`.
  bool outcomeKnown = true;

  /// Set when the host's roster no longer lists a child this app still believed
  /// was running: not running any more, with no reported outcome.
  bool endedWithoutVerdict = false;

  /// Statuses that mean the branch is finished. Deliberately a wide net: an
  /// unknown word renders as "finished" rather than leaving a spinner forever.
  static const Set<String> terminalStatuses = {
    'completed',
    'complete',
    'ok',
    'done',
    'failed',
    'error',
    'timeout',
    'interrupted',
    'dismissed',
    'stopped',
    'cancelled',
    'unknown',
  };

  /// Words the gateway uses BEFORE the child runs. `subagent.spawn_requested`
  /// is defined as "delegate_task accepted a child goal (before the child
  /// starts)" (`tui_gateway/contracts/events.py`), so it is an intent marker
  /// and must not drive a loading indicator.
  static const Set<String> preStartStatuses = {
    'pending',
    'spawn_requested',
    'queued',
  };

  /// A branch that reached a terminal status.
  bool get settled => terminalStatuses.contains(status);

  /// Words that mean the branch finished SUCCESSFULLY. Kept separate from
  /// `terminalStatuses` on purpose: `interrupted`, `cancelled`, `dismissed` and
  /// `stopped` are endings, and a completion check under any of them claims an
  /// outcome the host did not report.
  static const Set<String> successStatuses = {
    'completed',
    'complete',
    'ok',
    'done',
  };

  bool get success => successStatuses.contains(status);

  /// Ended, reported, and not a success. `unknown` is excluded: it is the
  /// gateway's word for having no verdict, which is the open-circle case.
  bool get unsuccessful => settled && !success && status != 'unknown';

  /// Accepted but not yet started.
  bool get pending => preStartStatuses.contains(status);

  /// Work the host or the relay still has in flight for this child. A child the
  /// roster stopped listing without a verdict is over, whatever status word the
  /// last live frame happened to carry.
  bool get running => !endedWithoutVerdict && !settled && !pending;
  bool get failed => const {'failed', 'error', 'timeout'}.contains(status);

  /// One-line description for the activity panel.
  String get label {
    if (goal.isNotEmpty) return goal;
    if (toolName.isNotEmpty) return toolName;
    return 'Delegated task';
  }
}

/// A side agent or agent-owned background process the conversation started.
///
/// Sources: `background.complete` / `btw.complete` (a /background or /btw side
/// agent's answer, `gateway/session_tui_side.py` — it never becomes session
/// history) and the process registry's `agent.terminal.output` /
/// `terminal.close` pair.
class BackgroundActivity {
  BackgroundActivity({
    required this.id,
    required this.kind,
    this.label = '',
    this.detail = '',
    this.note = '',
    this.running = true,
    DateTime? startedAt,
    DateTime? updatedAt,
  })  : startedAt = startedAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  final String id;

  /// `background` | `btw` | `process`.
  final String kind;
  String label;
  String detail;

  /// Why this row stopped reporting, in the gateway's own terms: `terminal.close`
  /// drops the read-only tab while the process keeps running
  /// (`tui_gateway/session_notifications.py` wires the registry's `on_close` to
  /// it), and a process that genuinely exits publishes nothing at all. So a row
  /// going quiet is the loss of a liveness source, not a completion, and the
  /// panel says which.
  String note;
  bool running;

  /// The host's own answer says this job ended badly (a non-zero `exit_code`,
  /// including the registry's `-15` for a kill). Without it a row reading
  /// "exit -15 (killed)" would wear a completion check.
  bool failed = false;

  /// Whether anything with authority said HOW this job ended, as opposed to it
  /// simply stopping. The host's `exit_code` is that kind of answer; a read-only
  /// tab closing, a turn ending, or a row going quiet is not. The panel draws a
  /// completion check only for the first, so a job this app merely stopped
  /// hearing about cannot wear one.
  bool outcomeKnown = false;
  DateTime startedAt;
  DateTime updatedAt;
}
