## 1.7.0

### build 82
Two features, both about how the session list mirrors the gateway.

- **Pins are now shared, not per-device.** Pinning a conversation writes to
  the gateway itself, and pins or unpins made in Hermes Desktop now show up
  in Talaria. The write goes through the gateway's revision-fenced
  mutation, so if another client moved that row first, the app refreshes
  and tells you instead of silently overwriting them. The first time you
  connect to a pin-capable gateway, pins you had set in the app are
  uploaded once; after that the server is the truth for both devices. Old
  sidecar gateways without pin support keep the old local behavior. Pinned
  conversations still lead both list views.

- **The dot beside each conversation title speaks the desktop's language
  now.** Pulsing accent: a turn is running. Filled amber: it is waiting for
  your input. Hollow ring: its delegated children or background processes
  are still working, even though its own turn has ended. Solid emerald:
  there is activity you have not opened yet. Small faint dot: idle.
  Conversations you never opened get real dots too: the app asks the
  gateway's own feeds for live turn state and background work. A dot is
  never guessed from timestamps; where the gateway gives no evidence,
  nothing is drawn.

906 tests (+21: pin fence, receipts, rollback, one-time migration, roster
status joins, staleness rejection, precedence), analyze at the 24-issue
baseline, both contract guards clean. Device behavior awaits your install.

## 1.6.4

### build 81
One fix for a bug build 80 shipped with, reported from the phone the same
day.

- **The steering strip and your queued follow-ups now drain even when the
  phone missed the turn's end event.** Clearing the strip and draining the
  queue were wired only to the local terminal event, which phones routinely
  lose: the repair path that learns from the host that the turn ended fixed
  the busy flag but not the cleanup, so an accepted steer sat in the strip
  indefinitely (and double-showed once history replayed it), and queued
  messages stranded. Cleanup now follows the host's authoritative idle
  verdict on every path: the idle repair, a session that is gone, and a
  replayed terminal event after a repair. The repair also unblocks the
  history pull that the stale flag was holding back, so the accepted steer
  lands in the transcript without waiting for the next broadcast. The strip
  clear now retires legacy wildcard-keyed entries with the same ownership
  rule the display itself uses.

885 tests (+8: lost-terminal, replay ordering, double-show geometry,
wildcard retirement, queue stranding), analyze at the 24-issue baseline.
The interleavings are proved in tests; device behavior awaits your install.

## 1.6.3

### build 80
Five problems reported from the phone on 2026-12-15. Each was reviewed against
the gateway source, fixed red-first, and proved by reverting it and watching
exactly its own tests fail.

- **A network change no longer signs you out.** The pre-dial token refresh
  swallowed transport failures and then dialed with the known-expired access
  token. The gateway answers an expired-but-refreshable token with the same
  401 it gives a dead session, so the app deleted the whole credential set,
  including the still-valid refresh token, and demanded a fresh sign-in. A
  transport-failed refresh is now its own kind of failure: the dial waits for
  the network instead of presenting a dead token, and a rejection of a
  known-expired token no longer burns a refreshable set (`chat_store.dart`,
  `oauth_flow.dart`).
- **Sign-in paths now tell you what happened.** The Home "Sign in again"
  button was fire-and-forget and its failure rendered nowhere; the
  post-sign-in dial on the connection screen disabled every button with no
  watchdog and no cancel. Failures now surface, the dial gets the same 25 s
  watchdog as Connect, a concurrent second sign-in is refused, and a stale
  "sign in again" marker no longer wipes a newer usable credential from the
  vault. A dial with an empty saved bearer consults the vault instead of
  dialing uncredentialed, and a gate refusal at the WebSocket handshake
  (HTTP 403) parks with sign-in guidance instead of retrying a dead
  credential forever.
- **The conversation list keeps its order.** Roster fetches had no ordering
  guard: a fetch that started first could apply last and roll the list back
  to the pre-reply order until the app was restarted. Each pull now stamps a
  monotonic token and discards itself when a newer pull has begun
  (`loadSessions`).
- **Mid-turn messages respect `/busy` again.** The canonical gateway moved
  busy-mode routing to the client (Hermes Desktop does this), and every
  mid-turn `prompt.submit` is FIFO-queued regardless of the global setting.
  Talaria now reads the session's busy mode and routes mid-turn text through
  `session.steer` / `session.redirect` with the generation fence, re-admits
  safely when the control is refused, and leaves legacy gateways and
  attachment sends exactly as they were.
- **A steering message is visible.** An accepted steer now shows in a small
  strip above the queue ("Steering the running turn") until the turn
  boundary clears it, the same way waiting prompts show. The gateway keeps
  no pending row for a steer and no client can cancel one, so the strip is
  display-only.
- **Cleared goals and dismissed background work leave the screen.** The app
  ignored `session.control.update`, the authoritative channel where a
  cleared goal arrives as `goal: null`, and it ignored process completion
  pushes; its poll stopped once rows settled while the host prunes finished
  processes silently. The goal bar and Side work rows now follow the host's
  verdicts, with one bounded 60 s reconcile for settled rows. A sparse or
  failed answer still keeps the rows it had, and a finished goal stays until
  you dismiss it.

877 tests (+37: 4 roster, 8 activity, 17 busy/steer, 8 auth), analyze at the
24-issue baseline with no new warnings or errors. The exact interleavings are
proved in tests; device behavior is pending your install.

## 1.6.2

### build 79
The review findings from the 1.6.0 hydration round, fixed. Eleven defects in that
round's own code; each one is now proved by reverting it and watching exactly its
own tests fail.

- **A delegated child whose outcome arrives late gets its outcome.** A roster
  read that stopped listing a child settled it as "how it ended was not
  reported". If a `subagent.complete` frame arrived afterwards, the row's status
  moved and the note did not: a child whose terminal outcome HAD been reported
  kept saying it hadn't for the rest of the session (`chat_store.dart`,
  `_applySubagentEvent`).
- **An interrupted child no longer wears a completion check.** `interrupted`,
  `cancelled`, `stopped` and `dismissed` are in `terminalStatuses`, `failed`
  covers only `failed|error|timeout`, and the row passed `failed: item.failed` —
  so every other terminal word fell through to the tick, printing a green check
  beside the word "interrupted". There is now a `success` predicate and the glyph
  follows it (`models.dart`, `activity_panel.dart`).
- **A child known only from live frames gets reconciled against the host.**
  `_applySubagentEvent` never called `_syncSubagentPolling()`, so the watch that
  exists to catch a terminal frame this client will never receive was never armed
  for exactly the children that need it.
- **The roster watch belongs to an open socket.** `_onState` re-armed only the
  process poll, so the child-roster timer kept firing at a transport that could
  not answer.
- **A slow roster answer can no longer silence the roster.** The read ordering
  tokens were zeroed at the connection/session boundary while a read could still
  be in flight; that answer kept its higher token, applied last, and raised the
  watermark above every genuine read that followed, so the panel stopped
  updating while diagnostics kept counting reads.
- **A failed opening roster read is retried.** Nothing re-asked when the first
  read never answered and nothing was running, so one transient failure left an
  empty Delegated panel for the whole turn. A turn boundary is now a discovery
  point, as it already was for processes.
- **Rows nobody reported an outcome for are prunable.** `_pruneActivity` removed
  only rows in a terminal word; an absence-settled row is neither running,
  settled nor pending, so it could never be removed while the genuinely finished
  rows were the only ones ever aged out — in exactly the away-then-back scenario
  the roster read exists for.
- **Photos: the ones you can see load first.** The transcript is reversed and the
  hydration pass walked it oldest-first, so past twelve photos the ones on
  screen were the ones left as "Image unavailable".
- **Photos: a lost read is not a lost photo.** The bounded byte cache can push
  out a picture an earlier pass fetched; the asked-once rule then refused to ask
  again for the life of the connection. A path is now re-asked when its bytes are
  gone and the host never actually refused it, and hydration restarts at a
  recovered connection, as it already did at connect. A 404 stays a 404.
- **Photos: the diagnostics line names the verdict.** `GET /api/media` answers
  404 / 413 / 415 / 401-403 distinctly and `MediaBytes` keeps `status` for that
  reason, but every failure was folded into one number printed as "unavailable on
  the host" — reporting the host's verdict for failures the host never gave. It
  now says "not on the host", "refused by the host", "could not be read", or "not
  usable image data", counts photos no pass has asked for yet, and no longer
  prints "photos:" twice.
- **Settings counts live work as live work**, not as every row the app
  remembers, and the picture cache is dropped when the gateway host changes,
  since it is keyed by that host's own paths.

840 tests (15 new), analyzer at the 24-info baseline with no warnings, both
contract guards clean (no new verbs). One 1.6.0 test expectation was updated: it
asserted the "unavailable on the host" wording this round replaces.

## 1.6.1

### build 78
A gateway restart in the middle of a turn paused the conversation, and the phone
had no way to un-pause it.

- **What the host actually does.** When the gateway restarts while a turn is in
  flight, boot marks that turn `unknown` and never replays it
  (`persistence/sqlite/authority/_admission_store.py::recover_session_inputs`),
  and the drain then refuses the WHOLE queue behind it until a human
  acknowledges it (`gateway/session_authority.py`: `if any(row['status'] ==
  'unknown' for row in pending): raise AuthorityRefusal('unknown_execution')`).
  A new message is still admitted — the unknown check lives in the drain's
  claim, not in submit — so `prompt.submit` answers `status: 'queued'`, this app
  set its working flag, and the conversation sat there looking busy forever.
  Hermes Desktop has a Discard button for exactly this
  (`ui-tui/src/hooks/useQueue.ts::cancelServerRow`); the phone read none of it.
- **The app now reads `pending`.** The canonical snapshot carries it on both
  `session.resume` and `session.create`
  (`tui_gateway/contracts/canonical_sessions.py::CanonicalSnapshot`), and the
  authority republishes it on every `session.info` frame
  (`session_authority.py::_publish_pending`). A key that is ABSENT teaches
  nothing and must never clear a known blockage; an empty list is evidence and
  does. Two field traps are encoded in tests: a lost row legitimately carries the
  DEAD owner's `authority_epoch` (the recovery sweep leaves it), so filtering rows
  by epoch equality hides exactly the row that needs discarding; and
  `prompt.resolve_unknown` fences on the ADMISSION's `execution_generation`, not
  the snapshot's.
- **A card where the wall is.** "This conversation is paused", what was lost, how
  many of the user's own messages are waiting behind it, and a Discard button —
  mounted in the composer column, so an empty or still-loading transcript cannot
  hide the escape control. It is never automatic: the gateway's own docstring
  makes acknowledging a lost turn an operator decision, and the ACP adapter posts
  a notice telling the human to `/discard` rather than doing it
  (`tests/acp_adapter/test_acp_reattach_unknown_notice.py`). Success pulls the
  transcript, because resolving writes a durable boundary row saying the turn was
  lost and can be sent again (`_admission_owner.py`).
- **Refusals are triaged, not relayed.** `stale_generation` re-reads the fence and
  retries exactly once, mirroring `interrupt()`; `not_found` clears the card;
  `-32601` keeps the card and names where the control lives instead; a row that
  went lost between the read and the tap is re-triaged to the resolve verb rather
  than showing the user the word `unknown_execution`.
- **The working indicator stops claiming a turn that cannot run.**
  `session_active_list.py::_status` has no word for a paused FIFO: with a lost
  turn at the head and anything queued behind it it reports `starting`, which this
  app projected into a working pill and a spinner. The host's admission list now
  outranks that projection, the conversation resolves to `stalled`, and the drawer
  dot draws an open amber ring labelled "Paused: a turn was lost" instead of a
  spinner. A live `started` turn still outranks the pause, and a working flag
  backed by `active_list` saying `working` is never hidden by an admission list
  that has not caught up.
- **Queued text stays on the phone** while the conversation is blocked, instead of
  being pushed into a FIFO that cannot move, and a send that IS admitted says so
  honestly rather than promising it will run when the current turn finishes. The
  keep-alive notification's "a turn is running" claim is re-targeted when the
  host's answer says the message is only queued.
- **Correction to the 1.6.0 notes.** That release claimed a child that failed
  while the app was away would now appear, from the `delegations` rows of the
  `subagent.list` reply. On a canonical gateway that does not happen: the
  authority's projection returns `'delegations': []` unconditionally
  (`gateway/session_ancillary.py:268`), and only the older `tui_gateway` handler
  populates it (`tui_gateway/methods_subagents.py:63`). The app-side code is
  harmless and correct for the legacy half, and the live-child roster half — the
  part the report was about — does work. Closing that gap needs a gateway change,
  which is not this app's to make unasked.

## 1.6.0

### build 77
Two reports from the device, one shared cause: state that a conversation owns
was only ever received live, so switching away and back lost it.

- **A delegated child survives a conversation switch.** The child's lifecycle is
  relayed onto the parent session's sid (`tui_gateway/tool_progress.py`,
  `_subagent_payload`), and `write_json` (`tui_gateway/server.py`) sends a
  session-scoped frame to the ONE transport attached at that moment. The resume
  snapshot carries `todo_state` and no child roster
  (`session_registry.py::_attach_todo_state`), and relay frames are never
  replayed — so the panel's Delegated section went blank on a switch and never
  came back. The app now reads the host's own roster, the verb Hermes Desktop
  already polls: `subagent.list` (`tui_gateway/methods_subagents.py`,
  `SessionParams` → `SubagentListResult`), on create, on resume, on switch and
  at turn end, always with the LIVE sid. A child that kept running while the
  phone was away is back on screen, rebuilt from the host answer alone.
- **A child that died while the app was away still appears.** The live roster
  forgets an ended child entirely; `delegations` in the same reply is the durable
  read of the async tasks that failed
  (`tools/async_delegation.py::failed_delegations_for_session`). Those rows now
  show as the failure they were, with the reported reason.
- **Losing the source is not the same as finishing.** The host's live roster
  drops a child the moment it ends, so a child this app knew only from a live
  frame can simply stop being listed. Such a row stops claiming to run and draws
  an open circle with a plain note — not a spinner, and not a completion check
  nobody reported. A settle on absence alone gets confirmed by later reads, and a
  child that spoke after the read began is newer than that answer.
- **A sent photo survives a conversation switch, an eviction, and an app
  restart.** The send path stages the photo with `image.attach_bytes` and the
  durable row names it by the staged HOST path
  (`session_history.py::_build_persist_message_with_image_refs`). The only bytes
  this device ever had were the picker's, kept in the process-local
  `AttachmentCache`, so after a switch the row rendered "Image unavailable" while
  the host still had the file. The app now hydrates: each loaded row's
  `@image:` refs are read back with `GET /api/media?path=…`
  (`hermes_cli/web_routers/files.py::get_media` — auth-gated, media-root
  restricted, extension-allowlisted, 25 MiB capped), which is the same gated REST
  surface the conversation roster already uses, so no new credential handling.
  One path is asked once per connection, a pass is capped at 12 reads, an inline
  data URL or an http image the phone can reach itself is never proxied, and a
  photo the host cannot serve stays as its row with an honest reason rather than
  vanishing.
- Settings → Diagnostics gained `delegated children` and `transcript photos`
  lines next to `background processes` — read counts and the refusal kinds, so
  "the host has nothing" can be told apart from "this app never asked".
- **A retired read was removed.** `session.create` answers its stored key as
  `stored_session_id`; the sidecar maps its internal `session_key` onto that name
  (`methods_session.py::_create_session`) and nothing emits a reply field called
  `session_key`. The dead fallback went, which is what
  `scripts/check_result_shapes.py` asked for. (`session.resume` genuinely does
  answer `session_key`; that site keeps its fallback.)

786 tests green (22 new). Every fix was proved by reverting it and watching
exactly its own tests fail.

## 1.5.9

### build 76
- **Background work shows up even when it started while the phone was away.**
  In 1.5.8 the `Side work` rows came only from `agent.terminal.output` and
  `terminal.close`. Those frames are routed to the one transport attached at
  that moment (`tui_gateway/server.py`, `write_json`) and are never replayed —
  the resume snapshot carries `todo_state`, never a process list. A watcher the
  agent started while this app was closed, or while a different conversation was
  attached, therefore had no route onto the screen at all. The app now asks the
  verb the desktop status stack already polls: `process.list`
  (`tui_gateway/methods_tools.py`, rpc 5010, `live_session=True`), on create, on
  resume, on conversation switch and at turn end, always carrying the LIVE sid
  because the verb is session-scoped.
- **A finished process can say how it ended.** The registry publishes nothing
  when a process exits (`tools/process_registry.py` — output and close only), so
  in 1.5.8 a finished job could only go quiet. The host's answer carries
  `exit_code` and `completion_reason` (a kill is recorded as `exit_code: -15`,
  `completion_reason: "killed"`), so a row reads `exit 0`, `exit 7`, or
  `exit -15 (killed)`, and a non-zero exit draws a failure glyph instead of a
  completion check. A side agent that failed publishes the same event with the
  wording `error: <reason>`, so a failed `/background` or `/btw` reads as failed
  too. A row whose outcome nobody actually reported draws an open circle: losing
  a liveness source is not the same as finishing.
- **The poll follows evidence, never intent.** A periodic read runs while the
  host's own last answer says something is running, or while a turn is live AND
  that host has answered this verb at least once; it stops when the conversation
  settles, when the host has no such verb, and when the socket is not open. An
  unknown-method answer (`-32601`, `tui_gateway/rpc_dispatch.py`) is the only
  definitive "no such verb here"; a timeout is a blip and backs off, rather than
  either hammering the host or quietly abandoning a watcher that never prints.
- **Each read belongs to the conversation that asked.** A refresh issued while
  another read is in flight is owed a read of its own, and an answer for a
  conversation the user has already left is discarded rather than painted here.
  The host's answer is authoritative for what it lists, but a row that reported
  itself after that read began is newer than the answer and is not erased by it.
- Settings → Diagnostics gained a `background processes` line — `2 running of 3
  listed after 4 reads`, or `process.list unsupported by the host`, or
  `process.list not answered yet`. That is the difference between "the host has
  nothing" and "this app never asked / never got an answer", which looked
  identical on screen.
- Review fixes from the first pass over this diff: an in-flight read is no
  longer shared between conversations; one timeout no longer ends the watch; a
  killed row no longer wears a completion check; and the poll no longer holds a
  timer open for a host that never answered the verb.

## 1.5.8

### build 75
- **Reasoning traces stream while the turn runs.** The gateway installs the
  reasoning sink PER TURN from the session flag `show_reasoning`, and that flag
  is runtime state. The app wrote it once, at attach; the runtime it wrote can
  go stale (idle reap, and a `prompt.submit` 4001 recovery silently re-resumes
  onto a different session id), so a later turn ran with no sink and the whole
  trace appeared only when the durable rows landed. The app now writes the flag
  on attach, on resume and on a new chat, treats the gateway's own echo as the
  confirmation, keeps that confirmation scoped to the (runtime, value) pair it
  was written for, and re-asserts it before any turn that would otherwise run
  unconfirmed.
- Settings → Diagnostics now carries how many `reasoning.delta` events and how
  many characters arrived for the current turn and the previous one. That is the
  difference between "the gateway streamed nothing" and "it streamed and the app
  did not paint it", which look identical on screen.
- **A conversation now shows the work its transcript cannot.** New panel above
  the composer: the task list with a progress bar, delegated children, side
  agents and agent-owned processes. Every row comes from what the gateway
  actually publishes — `todo.updated`, `subagent.*`, `background.complete`,
  `btw.complete`, `agent.terminal.output`, `terminal.close` — plus the
  `todo_state` the resume/create snapshot carries, which is not part of
  `messages`.
- **Working conversations move.** The header chip in the conversation view and
  the roster dot breathe while a turn runs, and the panel header moves only when
  a turn is running AND something inside it is actually running. A child that
  was only accepted, a process whose tab was closed, and a plan left
  `in_progress` after its turn ended all say what they are and stay still.
- Review fixes: a cleared plan no longer leaves a revision watermark that hides
  the NEXT conversation's plan; a revision-0 replay can no longer roll a newer
  plan backwards; a side agent's answer belonging to another conversation no
  longer lands in this panel; `terminal.close` reads as "the tab was closed",
  not process death (the registry drops the view, keeps the process, and
  publishes no exit event at all); the per-turn counters follow the turn
  boundary instead of the submit, so a mid-turn `/queue` no longer zeroes the
  running turn; delegations and side rows are capped and the panel's height is
  bounded, so a wide fan-out cannot resize the transcript under a reader;
  disconnect clears the panel and its watermark with everything else.

## 1.5.7

### build 74
- **`/steer` now actually steers.** 1.5.6 sent the text as a plain mid-turn
  prompt, which was wrong: the gateway applies the profile's busy mode to a
  busy prompt (`interrupt` by default), and when the model cannot redirect that
  falls back to QUEUEING the text for after the turn. That is exactly the
  behaviour reported: messages waiting until the turn ended.
- The app now uses the gateway's own correction verb, `session.steer`, fenced
  by the execution generation of the live claim. If the generation went stale,
  it re-reads the session once and retries against the generation actually
  running. An accepted steer answers `Steered into the running turn.`
- When nothing live can take the correction (a rejected steer, or a sidecar
  without the verb), the text is held in the app's editable queue and the
  result says so instead of pretending it landed.
- Verified on the live gateway: `session.steer` with the running claim's
  generation answered `{status: queued}` (accepted into the steer buffer); the
  same call with a stale generation answered `stale_generation`; a missing
  generation answered `invalid_params`.

## 1.5.6

### build 73
- **`/steer` works.** The gateway refuses `/steer` through `slash.exec` in
  every state; I confirmed it idle and again with a turn actually running. A
  steer on a gateway session is a prompt submitted while the turn runs, so the
  app now sends it that way. The durable acknowledgement is an admission, not
  an outcome, so the app says "Sent to the running turn." rather than claiming
  a steer the gateway may have delivered as a redirect or a queue. With no turn
  running it says so and sends the text as the next turn.
- `/steer` with no argument explains its usage and sends nothing.

## 1.5.5

### build 72
- **Slash commands the app should run itself no longer bounce.** A shared
  gateway session refuses `/new`, `/reset`, `/stop`, `/compact`, `/compress`,
  `/queue`, `/model`, `/clear`, `/exit` and `/quit` by design, so the app was
  showing the bare `unsupported_command` error for all of them. They now act
  locally: `/new` and `/reset` open a conversation, `/stop` interrupts,
  `/compact` and `/compress` compress, `/queue` (and `/q`) holds the message in
  the editable queue, `/model` opens the model picker or switches with an
  argument, and `/clear`, `/exit`, `/quit` explain what to do instead.
- **Refusals explain themselves.** When a terminal-only command is refused, the
  app shows the gateway's own replacement hint (`Run hermes backup --quick in a
  terminal.`) or a plain "that command runs in the Hermes terminal" instead of
  `slash.exec: unsupported_command`.
- Verified against the live gateway: `/help`, `/status`, `/reasoning high`,
  `/goal status`, `/usage`, `/context`, `/skills`, `/toolsets` and `/title`
  still run server-side; the ten above are exactly the refused set.

## 1.5.4

### build 71
- **Spinner status no longer lands in the trace.** On a canonical gateway
  `thinking.delta` is the classic CLI's status line ("(ｧ'ω') pondering..."), not
  model reasoning; appending it put status words at the top of every live
  trace. The app now ignores it on a canonical gateway and keeps the legacy
  reading for sidecars, where that channel really did carry reasoning.

## 1.5.3

### build 70
- **Live reasoning streams again.** The gateway installs its reasoning sink,
  and therefore emits `reasoning.delta`, only for a session whose
  `show_reasoning` flag is on. With the flag unset it uses the launch source's
  default, which is on for a TUI/Desktop launch and OFF for a session the app
  created. Every conversation started in the app therefore ran with no
  reasoning stream at all; the durable rows still carried reasoning, so traces
  appeared after a reload and stayed blank live.
- The app now mirrors its trace-visibility toggle onto the session on every
  attach (create and resume), writes the same session flag when the Settings
  switch changes, and reads the flag back when the model menu loads. The old
  read only saw the profile's display default, never the session's turn flag.
- Verified with a controlled pair of turns on the live gateway, same session
  and prompt: flag off produced zero reasoning deltas; flag on produced 57
  chunks and 197 characters of live reasoning.

## 1.5.2

### build 69
- **Delete works from the conversation list on a cold start.** The startup
  `session.create` answers with the full resume snapshot, but the connect path
  threw it away, so the app never learned the gateway was canonical until a
  conversation was opened. Deleting from the list therefore called the retired
  `session.delete` and got `unknown method`. The create snapshot is now
  recorded, and a cold start knows the authority immediately.
- **The protocol is settled once per connection.** When the roster comes from
  REST (the normal path), a one-row stored-scope `session.list` now answers
  which protocol the gateway serves. Only a reply that echoes `scope: stored`
  counts, because a legacy handler that ignores unknown keys would otherwise
  look canonical.
- **A retired verb self-heals.** If a delete still meets `-32601`, the app
  retries the write as a `session.mutate` with fences read from a resume
  instead of showing "unknown method".
- Verified live: a hidden scratch session created, resumed, detached and
  deleted through that path (`deleted_ids` returned, resume afterwards
  `not_found`).

## 1.5.1

### build 68
- **Deleting a conversation works again.** A canonical delete must carry
  `expected_generation`; the authority refuses a delete or compress without it
  as invalid_params before it looks at the session at all. The app sent the
  fence only for policy picks, so every delete (and every compress of a
  conversation that was not open) was refused with that error. Verified
  against the live gateway: the same delete without the fence answers
  `invalid_params`, with the fence it answers `revision_conflict` when the
  revision is wrong, and nothing is deleted on a refused fence.
- **Deleting from the conversation list** now reads the row's revision and
  generation first with a resume that is detached immediately, and names the
  physical row those counters belong to. Deleting the open conversation
  re-reads its fences and detaches before the write. A row that cannot be read
  says so instead of failing with a bare parameter error.
- **Compress** carries the same generation fence for the open conversation and
  reads it first for a listed one.

## 1.5.0

### build 67
Speaks the current Hermes gateway authority end to end. The gateway moved its
session verbs behind a canonical dispatcher, and several app calls were still
addressed to handlers it no longer serves.

- **Reading a conversation shows the reply again.** `session.resume` now answers
  rows the way an OpenAI message is shaped: `content`, not `text`. The reader
  took `text` only, so every reopened conversation hydrated without its prompts
  (a user row has no reasoning) and kept only the assistant rows that happened
  to carry reasoning. That is exactly the "only thinking traces" screen. Both
  read paths accept either key. Verified against the live gateway first: a
  60-row resume carried `content` on 60/60 rows and `text` on 0/60, while
  `session.history` still answers `text`.
- **Sending.** Every `prompt.submit` now carries an admission identity. The
  authority refuses a submit that names neither `submission_id` nor `input_id`
  as invalid params, before any turn starts, so sends were being discarded.
- **Photos reach the model.** Staged images are submitted as
  `attachments: [{path, mime}]`; the mime comes from the upload reply. Removing
  a staged image is local on this gateway, so it can no longer wedge a
  conversation switch on a retired `image.detach` verb.
- **Model picking** uses `session.mutate operation=model`, which is the
  revision-fenced verb the authority serves; `config.set key=model` is refused
  there with `use_session_mutation_model`. The expensive-model confirmation is
  now the token the gateway issued, sent back verbatim.
- **Rename, hide, delete, compress and workspace** use `session.mutate` and
  `session.detach`. The old `session.title`, `session.set_hidden`,
  `session.delete`, `session.compress`, `session.close` and
  `session.workspace.move` verbs answer method-not-found. Delete also clears the
  screen only after the delete commits, instead of blanking a conversation that
  still exists.
- **Reconnect** re-attaches the conversation it kept on screen and sends the
  replay epoch with its cursor. A dropped socket detaches its subscription, and
  a replay read is not an attach, so without both the recovered socket received
  no deltas and no completion.
- **The conversation list** asks for `scope: stored` with a valid page size and
  follows `next_cursor`. The old 600-row request exceeded the authority's 200
  cap and was refused, which left the fallback roster empty.
- **Cards for a question or approval** clear when another client answers it:
  the canonical retirement event is `clarify.settled` / `approval.settled`.
- **The context meter** reads the usage snapshot the resume already carries, and
  falls back to `session.stats`; `session.usage` is a sidecar name.
- **Settings** asks for model options for the open conversation, so opening
  Settings no longer repaints a pinned session as the profile default.

## 1.4.9

### build 66
Hotfix on 1.4.8 - one line, and it is the one that matches the reported screen.

- **The reply was inside the app but never reached the display.** The transcript
  identifies its rows by position, and each row caches the subtree it last
  rendered so a scroll does not re-paint everything. That cache was keyed on the
  message's revision, the theme and the markdown setting - and a message loaded
  from the gateway starts at revision zero. So when a re-attach replaced the
  transcript's message objects (it clears the list and installs new instances),
  the row at that position saw "revision 0, same theme, same markdown" and kept
  painting the PREVIOUS message's body: the thinking trace. The store held the
  answer the whole time; only the picture was stale, which is exactly what "no
  replies rendered, only thinking traces" looks like. The row now also records
  which message its cached body belongs to, and a different message at the same
  position always re-paints. A test that fails on 1.4.8 and passes here asserts
  the text is on screen, not merely in the store - the earlier tests checked the
  store and passed for that reason.

## 1.4.8

### build 65

- **A conversation stopped showing its replies, only thinking traces.** The
  gateway persists one assistant row PER SEGMENT: every segment that ended in a
  tool call is stored with an empty `content` and its reasoning only
  (`finish_reason='tool_calls'`), and the visible answer is a separate row. In
  the session this was reported against, 105 of the 118 live assistant rows carry
  no prose at all. While a turn is running the app re-reads the durable history,
  and those rows lag the live stream by one segment - so the row sitting at the
  answer's position had no text yet. Both merge paths then destroyed the reply:
  the same-length path copied that empty text over the answer, and the
  differing-length path treated the mismatch as a genuine divergence and deleted
  the answer row. An answer row is now never overwritten by a row that carries no
  text; a durable read still wins whenever it actually carries prose. Both paths
  are pinned by tests that fail on 1.4.7 and pass here.
- **`invalid params` now says what was wrong.** Every gateway refusal names the
  RPC it came from - a background read and a send used to produce identical
  banners. The field the gateway named is no longer dropped from the message, and
  the app refuses to send a parameter with no value at all, locally, where the
  key can be named: the canonical dispatcher rejects such a payload before its
  handler runs, and its answer is a bare `invalid_params`.
- **A refused send is no longer retried.** `4001` carries two opposite meanings:
  the older sidecar means "the runtime was reaped" - recoverable by re-resuming
  on the stored id and sending again - while the current dispatcher means "your
  payload is malformed", where re-resuming fixes nothing. A malformed prompt used
  to trigger a re-resume *and* a second submit, which could run a turn twice.
  Only the first meaning gets the recovery now.
- **A repeated sentence no longer stutters, and a needed one is no longer
  dropped.** The gateway tells the client whether an interim segment was already
  streamed (`already_streamed`, required on `message.interim`); the app now
  trusts that flag instead of guessing from whether the visible text happens to
  end with the segment. The guess appended a repeat when the sentence lived in an
  earlier part of the same bubble, and skipped a segment whose tail merely
  matched. A gateway that omits the flag still falls back to the old guard.
- **New outbound check, run against the live gateway:** `test/round65_outbound_payload_probe_test.dart`
  drives a realistic session through a recording client and
  `scripts/audit_outbound_payloads.py` replays every captured payload through the
  gateway's own parameter models. The existing key-name guard cannot see a
  parameter assembled in a variable and cannot see a VALUE at all, which is the
  class of break that took sign-in down in November.

## 1.4.7

### build 64
Sign-in works again against the updated Hermes gateway. 652 tests green (25 new).

- **Sign-in broke because the gateway moved, not because the app did.** A current
  gateway routes session verbs through a canonical dispatcher that validates the
  parameter names against a closed set and answers anything unexpected with
  `4001 invalid_params` before the handler runs. The app's first call after the
  handshake still sent `close_on_disconnect`, a key that is only legal on the
  older sidecar contract - so the connection opened, the sign-in completed, and
  then the very next RPC refused and tore the whole connect down. The key is gone
  from all three places it was sent. Nothing is lost: keeping the connection
  alive has always been the app's own foreground service, never that flag.
- **The blank token field was a symptom, not the fault.** The credential was
  never deleted - only a session the gateway itself rejects clears the vault, and
  a parameter refusal is not that. What was missing was that the connection never
  survived long enough to use it.
- **Approvals, clarifies and Stop speak the canonical shape.** A prompt now
  arrives carrying `prompt_id` and `execution_generation`, and must be answered
  with exactly `{session_id, prompt_id, execution_generation, choice}` (or
  `answer`): one extra key - including the older `request_id` - or a missing
  generation is a refusal. Stop was dead for the same reason; the gateway fences
  an interrupt by execution generation. The app now tracks the generation from
  every snapshot, and when the gateway calls its value stale it re-reads one
  snapshot and retries exactly once rather than retrying blindly. Older gateways
  keep working: the app answers a prompt in whichever shape it was published.
- **A prompt that parked while the phone was away comes back.** The canonical
  gateway replays parked prompts in the resume snapshot's `prompts` list instead
  of the older `pending_clarify` / `pending_approval` keys, and withdraws them
  with `approval.cancelled`. Both are handled now, so a reconnect re-arms the
  card instead of showing an idle conversation whose agent is actually waiting
  out its timeout - and a card that can no longer be answered leaves the screen.
- **Error banners name the real problem.** A refusal carries the offending field
  names in its payload; they were being discarded, so the whole message read as
  `invalid_params`.
- **Desktop-only prompts are declined honestly.** The phone used to answer the
  in-app preview, terminal and window reads, the tour and the theme cards with an
  empty value - which tells the agent the buffer really was empty, or that a
  click it asked for actually landed. It now sends the gateway's own "no window
  here shows this chat" code: a Desktop window that does show the conversation
  can still answer, and if none does the agent gets a real refusal at once
  instead of waiting out a deadline.
- **Six gateway events that were going unnoticed now reach the screen**: the
  backend reclaiming a live session (the app stops treating its id as live and
  says so), keyed host notices such as a low-disk warning or a slow model build
  (replaced by key, withdrawn by key, never re-toasted for the same text), the
  answers from `/background` and `/btw` side agents - which exist only in that
  event - a billing sign-in code waiting on the user, and complete reasoning
  blocks from providers that don't stream thinking.
- **Two permanent guards so the next gateway update doesn't do this again.** A
  test checks every outbound call's parameter names against a fixture generated
  from the gateway's own contract registry, and fails on any verb it has never
  seen. A second check does the same for the reply fields the app reads.

## 1.4.6

### build 63
Conversations sort by the latest reply, like the Hermes Desktop sidebar. 627 tests green (7 new).

- **The roster now buckets by LAST ACTIVITY, not creation date.** A
  conversation started in September and answered this morning now sits under
  Today at the top of the list, instead of sunk to Older. Talaria used to
  pull the roster over the WebSocket `session.list`, whose row drops the
  gateway's `last_active` stamp - so the only timestamp available was the
  creation time. The roster now comes from the same REST endpoint Hermes
  Desktop's sidebar uses (`/api/sessions?order=recent`, which sorts across a
  conversation's whole compression chain and carries the stamp), paged to
  cover the full 600-row fetch. If a gateway can't serve that endpoint, the
  old WebSocket pull remains as a fallback and behaves exactly as before.
- **Within every bucket, the freshest reply leads** - on both fetch paths,
  whatever order the rows arrive in.
- **A new reply now re-sorts the list live.** The roster change-detector
  previously ignored the activity stamp, so a reply landing on an old
  conversation wouldn't move it until some unrelated field happened to
  change.

## 1.4.5

### build 62
The finish of issue #39, from Angela's field trace: the sign-in completed and the phone reaped the app anyway. 620 tests green (3 new).

- **A signed-in token now shows up where Connect can use it.** The browser
  sign-in finished — the gateway logged the code exchanged and the token
  saved — but the app was stopped before it could dial, and the connect
  screen rebuilt its credential from the visible Bearer field, which was
  empty. Tapping Connect then dialed with no credential at all and the
  gateway refused the WebSocket upgrade with a bare 403. The saved token now
  hydrates the Bearer field from the app's own encrypted store, and a token
  the gateway has explicitly ended is never presented as usable.
- **The keep-alive now covers the re-auth case.** 1.4.4 pinned the app
  during sign-in only when no connection store existed on screen — but a
  FAILED connect keeps its store around for the error banners, and a store
  whose socket never connected never starts the keep-alive. So re-signing in
  from the error screen was exactly the one state left unprotected, and the
  app was reaped mid-browser again. The pin now fires whenever the store's
  socket isn't live.

## 1.4.4

### build 61
Browser sign-in no longer dies silently when the phone reaps the app mid-flow (issue #39). 617 tests green (2 new).

- **A browser sign-in now holds the keep-alive.** While you finish signing
  in in the browser, Talaria is backgrounded with no connection to protect
  it, and aggressive phone battery policies can kill its process right
  there — the browser still shows "sign-in received" because the callback
  page is drawn by the browser, but the code arrives for a dead app, and
  the relaunched app silently falls back to dialing with your old
  credential. "Talaria is signing in" now pins the app for the duration of
  the sign-in so the flow survives the browser step.
- **An interrupted sign-in now says so.** If a sign-in is killed mid-browser
  anyway (the OS always wins against the OS), the next time you open the
  sign-in screen it says what happened instead of failing invisibly.
- **The connection test stopped lying.** A gateway that answers and refuses
  a dead credential no longer reports "Unreachable: WebSocket
  authentication or RPC validation failed" (which reads as a network
  fault). It now says: "Reached the gateway; it ended this sign-in. Sign
  in again."

## 1.4.3

### build 60
One scroll fix, from Angela's report on 1.4.2. 615 tests green (3 new).

- **A response no longer throws you to the top of the conversation.** Reading
  just above the newest messages, the second reply of a session landed and the
  view jumped to the oldest message in the chat. Measured here at 360px up
  thrown to 114726.7px, landing on `question 0`. The cause was the one
  remaining place that trusted the transcript's total-height figure to decide
  how far to move you: that figure is an ESTIMATE in a scrolling list, and it
  can jump tens of thousands of pixels when tall new rows come into view. Its
  safety check could never refuse the move, because the target and the limit
  moved by the same amount. Magnitude was unbounded, and a turn that ends with
  an interim message produces exactly the history rewrite that triggered it.
  Your reading position is now held by measuring the row you are actually
  looking at and following only its real on-screen movement, on every layout
  pass rather than once per event. Nothing in the transcript moves you on the
  total-height estimate any more.
- **Your place in a long conversation survives a turn.** A reader parked
  mid-conversation used to slide up one message with every reply, because the
  hold had quietly stopped working: the row it tracked was a lifetime minimum
  that never reset, so after scrolling it pointed at a row that was no longer
  drawn and the correction did nothing. Measured across four turns: the same
  line now stays put while only the offset follows the real growth below it.
- **A message that arrives from another client no longer resets your reading
  position.** When the durable history gained rows that the open transcript did
  not have, the app treated the update as a wholesale rewrite and dropped the
  correction. It is an append: the rows above you are untouched, so your place
  is kept and the offset follows the added height exactly once.

# Changelog

All notable user-visible changes to Talaria. Versioning is `major.minor` for feature
rounds plus a monotonic `+build` code that is mirrored in `lib/src/app_version.dart`.


## 1.4.2

### build 59
One scroll fix from Angela's follow-up report. 612 tests green (1 new).

- **A full text reply no longer throws you to the top of the conversation.**
  Reading just above the newest messages (scrolled up even slightly) and a
  completed turn's full reply lands: the view flung through the whole
  conversation, all the way to the oldest message. The reading-position
  "hold" compensated using the list's total-height figure, which in a long
  conversation is only an ESTIMATE — tall new rows entering the view make it
  jump by tens of thousands of pixels that are not real growth (measured:
  reader at 156 thrown to 34,479 when a 46-line reply landed). The hold now
  measures the ACTUAL on-screen movement of the row you are looking at and
  corrects by exactly that, once — so estimate churn from streaming, the
  turn ending, or the history re-read can never move you. A parked reader
  stays parked; genuine growth at the newest end still keeps your place
  (the silent background re-read path keeps its measured compensation).

## 1.4.1

### build 58
Three queue/steer/yolo/scroll bug fixes from Angela's 1.4.0 report. 611 tests green (16 new).

- **`/queue` now sticks to the conversation it was made in.** A queued
  message used to display in EVERY conversation and, worse, run at the end of
  ANY conversation's turn: the queue was one global pile even though each
  entry records its conversation. Now a queue is paired to its conversation
  (by the stored session key, which survives reconnects), shows only there,
  and only ever drains into it — including across an app restart. Open an
  idle conversation with a waiting queue and it runs there, as intended.
- **`/steer` gives the same feedback every time.** While a turn runs, steer
  answers visibly; while the conversation is idle, the gateway still sends
  the message as a next-turn prompt and says so — but that notice was
  invisible in-app, so the same command felt random (feedback sometimes,
  silence other times). The gateway's own "sent as next turn" notice now
  shows as a toast, alongside the queued-while-running message.
- **`/yolo` is now a verified per-conversation toggle.** It used to run as a
  text command in the gateway's slash worker, and the app never checked the
  live session's actual flag — the "approvals are OFF" banner could show the
  PREVIOUS conversation's state and only moved when an unrelated event
  happened to arrive. `/yolo` now goes through the same verified toggle the
  desktop uses, confirms which way it moved, and switches conversations
  re-read each conversation's own state.
- **The transcript no longer snaps when a conversation's turn finishes.**
  A parked reader (scrolled up) was thrown to the newest message the moment
  a reply completed: the end of a turn collapses the transcript height, and
  the position-hold's shrink guard expired exactly at that moment, dragging
  the reader to a negative (impossible) offset that the follow logic then
  misread as "the user chose the newest end" — pinning the view there. The
  hold now never compensates a shrink and refuses out-of-range moves, and an
  out-of-range position can never re-arm the follow against your intent.

## 1.4.0

### build 57
Chat-window media and selection, at desktop parity. 594 tests green (19 new).

- **Delivered images now show up in chat, wherever the agent names them.**
  `MEDIA:` delivery tags used to render only when the tag sat alone on its
  own line; an agent that writes "here you go: MEDIA:/path/photo.png" mid-
  sentence showed raw text. The tag parser is now the desktop client's own
  rules ported to Dart: tags recognized anywhere in prose, paths with interior
  spaces anchored on a known file extension, quoted values as the escape hatch
  for odd names, and sentence punctuation that trails a tag stays prose.
  Degenerate captures (`MEDIA:...`, a bare word) stay plain text rather than
  becoming dead links.
- **Non-image deliveries become named chips, not raw paths.** A delivered
  PDF, audio clip, or archive renders as a chip naming the file; tapping it
  opens a detail sheet (name, kind, full path, and a copy-path button), since
  the phone cannot open a gateway-side file directly. Sent `@file:` attachment
  chips gained the same sheet.
- **Inline images keep their natural size.** Transcript images used to be
  letterboxed into a fixed 320x240 frame, so a wide screenshot floated in
  empty space. They now render at natural size, never upscaled, inside the
  same maximum frame; tap-to-zoom is unchanged.
- **Text selection works across a whole bubble.** Long-press → Select all
  previously stopped at the one text run it was pressed in; a reply split by
  a tool call copied only one half. Each bubble is now a single selection
  region (like the desktop), so selection and copy span every text part,
  fenced code blocks are copyable, and the selection region hugs the content
  so vertical scrolling still wins the gesture on the empty lane beside a
  bubble.

## 1.3.17

### build 56
Sign-in and re-auth, rebuilt after field testing. 575 tests green (34 new, including
nine written by an independent adversarial review before any fix was applied).

- **The sign-in page is now always reachable.** "Sign in with Hermes" used to appear
  only when a background gateway probe had already succeeded — which is exactly when
  you have a working credential, not when you need one. The OAuth tab now always
  offers the sign-in button, the Token tab offers a link into it, and a failed probe
  can no longer erase a sign-in option the app already knows about.
- **Gateway restarts are explained, not retried forever.** When the gateway ends your
  session (a restart or revocation), the stored credential is now retired the moment
  the server rejects it — over the HTTP ticket call (401) and over the socket itself
  (close code 4401) — and the app parks in "Sign-in required" with a plain-language
  reason instead of presenting a dead token to the gateway in a reconnect loop.
- **"Sign in again" from the connection sheet keeps your conversation.** Re-auth from
  inside the app re-dials the live connection with the fresh credential: the open
  conversation, its transcript, and queued work survive. Previously it tore down the
  whole session and opened a brand-new conversation.
- **Explicit sign-in opens the browser.** Pressing Sign in no longer short-circuits to
  a locally-stored token that the gateway may have already revoked; a new session
  starts with a real browser sign-in.
- **Abandoned browser sign-ins can be cancelled.** A Cancel button releases the sign-in
  flow at any stage — browser launch, callback wait, or token exchange — re-arms the
  form, and a cancelled flow can never silently complete into a stored session.
- **Failed connections now say why.** The connect screen shows the last failure (auth
  rejection vs. network) and re-arms after a stalled attempt instead of sitting on a
  spinner until the dial timeout. A gateway that was still starting up gets one quiet
  automatic re-discovery.
- **Safety hardening found in review:** saved proxy headers (e.g. Cloudflare Access
  secrets) are now bound to the gateway they were saved for and are never sent to a
  different host you type into the URL field; a slow superseded connection attempt can
  no longer undo a newer successful one; a late rejection-cleanup can no longer delete
  a credential from a sign-in that finished in the meantime.

## 1.3.16

### build 55
Fixes three open tracker bugs, then fixes six more found by an independent adversarial
review of those fixes. 545 tests green (23 new).

- **A sent attachment now leaves a trace (#33).** Attached images appeared nowhere in the
  transcript — not as text, not after a reload. Attachment refs became first-class message
  data: the store carries them on the row the moment you send, hydration pulls them out of
  the gateway's persisted text, and your bubble renders a thumbnail for an image and a chip
  naming a file. Reconciled history reads update retained rows too. Literal code is not
  mistaken for an attachment: an indented or unclosed-fence `@file:` look-alike stays text,
  exactly like the gateway's own line-anchored grammar.
- **Concurrent sudo/secret prompts queue instead of replacing (#31 remainder).** A second
  password prompt used to silently overwrite the first; the replaced request stayed parked
  until its timeout. Prompts now queue in arrival order (with a "N more prompts are waiting"
  note), a submission names the request its card was built for (a stale card can no longer
  answer a different request with the wrong secret), the gateway's real withdrawal event
  `request.cancel` is handled (the app had dead branches for events that never exist), and
  resume/reconnect re-arm and reconcile the gateway's `open_requests` snapshot — including
  retiring prompts another surface answered while you were disconnected.
- **Hiding the reasoning trace actually repaints the transcript (#8).** The display toggle
  changed what the row showed without moving the revision the row memo watches, so cached
  bubbles stayed frozen until an unrelated rebuild. The setter now bumps revision exactly
  when the displayed value changes.

## 1.3.15

### build 54
Fixes four defects found by an independent review of the previous round, each verified against the source
before it was changed:

- **A fresh chat was exempt from the switch fix.** The guard treated "no stored id on screen" as "nothing
  to drop", so opening a listed conversation from a fresh chat skipped the whole fix: the old transcript and
  goal bar stayed up and the loading card showed a placeholder instead of the target's name. A fresh chat
  can hold messages and a `/goal`, so it now counts as a different conversation. The test that pinned the
  old behaviour was inverted, with the reasoning recorded in it. (#36, #37)
- **Answering an approval used the on-screen conversation's id, not the request's.** The card is never
  suppressed, so it can belong to a conversation you are not viewing, and the gateway resolves a
  `request_id` only inside that session's own queue. Replying with the active session's id found nothing,
  returned a success with `resolved: 0`, and left the agent parked until it was withdrawn, while the card
  had already disappeared optimistically. The reply now carries the request's own session. (#35)
- **The capability advertisement could be lost for a whole connection.** A fast `gateway.ready` can be
  processed before the connection state flips to open, in which case the request threw and the bare catch
  swallowed it with no retry, permanently disabling approvals on that connection. The advertisement is now
  also sent when the connection becomes open, and it is idempotent.
- **Switching wiped an approval card that belonged to another conversation**, leaving that request
  unanswered until withdrawal. The clear on the switch path is gone; the incoming conversation's own card is
  re-armed from the resume reply.

Known outstanding from the same review, not yet fixed: an early stored-id assignment is not restored when a
switch FAILS (the store can then claim one conversation while attached to another), and the goal refresh
coalesces and staleness-guards across sessions.

## 1.3.14

### build 53
- **Approval, sudo and password prompts now actually appear.** The app never told the gateway it can answer
  server-to-client requests. The gateway's contract says it outright: a client that never sends
  `client.capabilities` with `server_requests: true` gets every such request "failed fast instead of
  stalling the agent". Its log shows the consequence in the user's own words, repeatedly: "Command approval
  was withdrawn before the user answered (the attached client cannot answer approval requests (update the
  Hermes app))". The desktop showed the prompt because it advertises the capability. The app now advertises
  it on every connection, so a reconnect re-advertises too. (#35)
- **A prompt is never suppressed.** An earlier change scoped the approval card to the active conversation by
  session id, which could also hide a prompt that DID arrive, since the request's session id is not
  guaranteed to share an id space with the client's own. The card is now always shown: a prompt the user
  cannot see leaves the agent blocked or withdrawn, a far worse outcome than a decision shown beside the
  wrong conversation.
- `/yolo` reports the gateway's own computed state (which ORs the per-session flag, `--yolo`, and
  `approvals.mode: off`), so it is not tracked locally. If `/yolo` itself does not take effect, that is the
  gateway-side class in #32 and needs the pending gateway restart.

## 1.3.13

### build 52
Three reports, investigated from source.

- **Switching conversations now shows a loading state.** The transcript's loading state is
  `messages.isEmpty && loading`, so while the PREVIOUS conversation's messages were still on screen
  nothing indicated a load in progress: the old transcript simply sat there until the new history
  arrived, which read as no loading screen and slow switching. A switch to a different conversation now
  drops the transcript immediately so the loading state appears. Re-resuming the SAME conversation (a
  stale-runtime recovery, for instance) still keeps its messages. (#34)
- **A model switch can be silently ignored (still open, gateway-side).** The app already reports the
  gateway's `warning` and `deferred` answers correctly, but the gateway can answer a model switch with
  success while applying nothing when the session id is unresolved; its fix is in source and needs a
  gateway restart. It cannot be detected from the app, because `session.info` deliberately displays the
  picked model even when the live agent kept the old one. (#32)
- **An attached image leaves no trace in the conversation view (still open).** The user bubble renders
  text only, and images travel a separate path from file refs, so an image reaches the model with nothing
  visible in the transcript. (#33)

## 1.3.12

### build 51
Fixes from an adversarial read-only code review (gpt-6-astra). Five findings were reported; three are fixed
here, one is fixed in part, and two remain open on the tracker.

- **A conversation created on the phone now acquires its stored session id.** The stored key was only ever
  set by re-opening a conversation from history, so a conversation created and used in the app had none:
  4001 recovery was skipped and notifications carried no navigation payload, which is why a reply sent
  after a notification tap failed with "session not found". The key is now adopted from the gateway's
  `session.active_list` reconcile, which is the authoritative source because `session.create` may omit it.
- **A reply can no longer be submitted into the wrong conversation.** The stale-runtime recovery read the
  active session id AFTER its await, so if the user switched conversations while a submit was in flight,
  the recovery re-attached the new conversation and then delivered the earlier conversation's text into it.
  The send's target is now pinned when it is sent; if the on-screen conversation has changed, the failure is
  surfaced instead of retargeted. The working indicator and status line are likewise no longer painted onto
  a conversation the user switched to.
- **Creating a new conversation no longer inherits the previous one's approval card.** A pending decision
  survived into the new conversation, and answering it would have paired the old request id with the new
  session id.
- **The password prompt's field is keyed to its request.** The card keeps the typed value in its own
  controller, so without a key a secret typed for one prompt was still in the field when a different prompt
  replaced it, and Send would have answered the second request with the first secret.

Still open on #31: a queue for concurrent password prompts, and an unconfirmed report that a respond event
from another conversation clears the current card.

## 1.3.11

### build 50
- **A notification tap now attaches the conversation properly.** Tapping a notification opened the app to
  the right conversation, but a reply then failed with "session not found". The routing SKIPPED the resume
  whenever the tapped conversation was the one already on screen. After a cold start that conversation is
  on screen from its saved history while its runtime session no longer exists, because the gateway reaps a
  runtime id when the socket drops. The reply was therefore sent to a dead id. Routing now resumes unless
  the on-screen session is genuinely LIVE, so a real live turn is still never reset, but a stale one is
  re-attached. (#30)

## 1.3.10

### build 49
- **The sign-in button is no longer missing when a reauth is needed.** When the app detected that an OAuth
  token had stopped working, the warning appeared in place of the button, leaving no way to actually sign
  in again and get a new token. The button was rendered only when the app had confirmed the gateway
  supports the native flow, and confirming it requires asking the gateway with a working credential --
  precisely what has just expired. The probe fails, the flag stays false, and the action disappears at the
  exact moment it is needed. A recorded reauth now always offers the sign-in action; a gateway that
  genuinely cannot do the native flow answers the attempt with a clear error instead of an unreachable
  message. The rule lives in a pure function with tests for all three cases. (#29)

## 1.3.9

### build 48
- **The message box starts at its full size.** It began one line tall and grew as you typed, which read as
  the input resizing underneath you. The field now fills the height the composer already reserves from the
  moment it appears, and text starts at the top rather than centred. The composer's total height is
  unchanged, so the transcript viewport still cannot resize while text is being selected, which is what
  caused the jump-to-bottom thrash in earlier builds. (#28)

## 1.3.8

### build 47
- **An approval only appears in the conversation it belongs to.** The approval card was set into
  whatever conversation happened to be open, without checking which session the request came from, so a
  decision belonging to a background session could be presented as though it belonged to the one on
  screen. It is now scoped to its session, and the case is covered by a test.
- **Approvals and password prompts raise a notification.** Previously only the old event path notified;
  the request path that actually carries approvals did not, so an approval arriving while the app was in
  the background could be missed entirely. Both now notify. The notification carries the conversation it
  belongs to, so a tap returns you to the right place. The tap payload was also wrong for requests from
  other conversations: it always used the ACTIVE conversation's id. It now either names the request's own
  conversation or deliberately carries none, rather than a wrong one.
- **The app can now notice a dropped network.** The liveness ping only started when the gateway
  advertised `heartbeat` in its ready message, and this gateway does not, so the timer never ran: a
  silently dropped connection left the app believing it was connected, nothing tore the socket down, and
  the reconnect loop therefore never ran either. The gateway does implement `gateway.ping`, so the ping
  now always runs. With no traffic for 45 seconds the socket is closed and the existing backoff reconnect
  takes over.
- **The composer's buttons now form a 2x2 block**, with the microphone above the paperclip as asked, and
  the message box takes the width that the old single row of three buttons was using. The field's height
  is deliberately unchanged: it is fixed so the transcript's viewport does not resize while you select
  text, which used to cause a jump-to-bottom thrash.

## 1.3.7

### build 46
- **The sign-in screen now says WHY it wants you to sign in again.** A gateway restart ends a
  server-side OAuth session, so the stored token stops working. The app already detected that, but the
  screen never learned it, and kept pre-filling the dead token from its saved configuration, so a session
  that had ENDED looked exactly like a live one. Two copies of the token, one of them stale. The reason is
  now recorded when the session ends, and the screen explains it: "The gateway was restarted, which ends a
  signed-in session. Sign in again to reconnect." The ended token is no longer presented as usable, and
  the notice clears on a successful sign-in and on a deliberate sign-out. (#26)
- Known gap, stated rather than hidden: the store-level behaviour is covered by three tests in
  `test/round49_reauth_notice_test.dart`, but the banner's RENDERING is not covered by a test. The
  connection screen schedules HTTP timeout timers that fail a widget test at teardown, so a widget test
  for it needs that screen's auth-flow discovery moved onto an injectable timeline first.

## 1.3.6

### build 45
- **Plain http is now scoped to your own network.** Google's published security guidance is not to enable
  cleartext application-wide. A gateway the user chooses makes a blanket refusal unusable, and a blanket
  allowance is what the guidance warns about, so the rule is by HOST instead. A private, loopback or
  link-local destination may use plain http, because that traffic never leaves the local network,
  including a bare LAN name such as `autumn` or a `.local`, `.lan`, `.internal` or `.home.arpa` name,
  which is how a self-hosted box is normally reached. Anything else must be https. An address typed with
  no scheme now takes the scheme its host deserves rather than silently defaulting to http, and pointing
  the app at a public host over plain http is refused with an explanation instead of putting your token
  and your prompts on the wire in the clear. This closes the single deviation from Google's published
  criteria that the compliance audit found.

## 1.3.5

### build 44
- **You can now authorize things from the app.** Approvals and the sudo password prompt could never
  appear, because the gateway asks for both with server→client REQUEST frames and the app treated every
  frame carrying an `id` as a reply to one of its own calls. It found no matching call, discarded the
  request, and the turn waited out the gateway's timeout. The app now answers that channel: an approval
  raises the existing card with its choices and its (server-redacted) command, a sudo or secret prompt
  appears as a masked field whose value goes straight to the gateway and is never stored, and anything
  the phone cannot serve is declined immediately so the agent never hangs. (#24)
- **`/yolo` now says whether it is actually on.** The gateway skips approvals when ANY of three things is
  true: the session flag `/yolo` sets, the process-wide flag, or `approvals.mode: off`. Typing `/yolo`
  successfully therefore never answered the real question. The app reads the gateway's own computed
  answer and shows a banner while approvals are off. (#24)
- **Attaching a file no longer fails silently.** The attach asked the gateway for a session that could be
  stale (the gateway answers 4001 after a restart), had no recovery, and then returned the error text as
  if it were an attachment reference, which the composer discarded. So nothing confirmed the file, and
  the SEND reported the session error about the wrong step. Attach now recovers from a stale session and
  retries, reports success with the filename and size, and reports a failure with a reason. Files over
  256 MiB are refused with an explanation instead of dropping the connection, and a large upload is
  allowed time proportional to its size rather than a flat two minutes. (#23)

## 1.3.4

### build 43
- **The automation filter actually changes what you see now.** Turning it on did switch the list, but the
  sessions it revealed were appended AFTER your own conversations. Measured on a real gateway, a
  conversation-with-a-person fills the first 175 rows of the 600-row roster window, so the revealed
  groups began around row 176, roughly 170 conversations below the fold, and the tap looked like it did
  nothing. It is now a view switch: the button shows the machine-driven sessions in place of your own,
  grouped by source and badged per row, and reads "Back to your conversations" while it is on. Pinned
  conversations lead both views, because a pin is an explicit act. (#20)
- Fixes a one-pixel overflow on the filter chip itself at phone width, and takes the analyzer from its
  24-issue baseline to 23.

## 1.3.3

### build 42
- **Conversations are grouped by where they came from.** A gateway keeps ONE session list and cannot
  filter it, so your conversations sit in the same list as the cron jobs, subagent runs, and every
  Telegram or API session. On a gateway in real use those outnumber human conversations several times
  over (cron 927, Telegram 709, desktop 125, cli 71, subagent 64, tui 46, API 18 on this one), which
  buries the conversations you actually had. Direct conversations stay in the roster under Pinned and
  the time buckets; everything else is held back by default behind a filter above the list that says how
  many are hidden. Turn it on to see them grouped by source, each row badged so a Telegram thread is
  never mistaken for your own conversation. The choice is remembered per gateway. Pinning a session
  always shows it, because a pin is an explicit act and outranks the category default. Only a source the
  app positively recognises as non-human is ever hidden, so a platform it has never heard of stays
  visible rather than vanishing. Search now also matches the platform name, so "telegram" or "api" finds
  those conversations, and the roster pulls more history while saying so when it has hit the limit
  instead of implying the list is complete. (#20)
- **The version shown in the app was five builds out of date.** `kAppVersion` was left at 1.2.6 while
  the pubspec moved to 1.3.2, so the splash, the About row and the bug-report header all reported the
  wrong version. Now 1.3.3, and the comment says why it drifted unnoticed: the test pins the shape of
  the label, not its value, so a version that simply never moves passes. (#21)

## 1.3.2

### build 41
- **Reading above the newest message no longer jumps to the beginning of the conversation.** The
  reading-position hold keeps your place by moving the view by however much the transcript grew. When
  it skipped a change while you were scrolling and the conversation kept growing underneath, the
  measurement it was comparing against went stale, and the next compensation carried the whole
  accumulated difference and clamped at the far end of the transcript, which is the start of the
  conversation. It now refuses a move that cannot fit above you (that is not real growth, it is a stale
  measurement), refreshes its measurement whenever it skips, and tracks it while your finger drives.
  Your place is kept, and a transcript that genuinely grows below you still moves the view by exactly
  that growth, once. (#19)

## 1.3.1\n
### build 40
- **Stopping a turn no longer leaves anything spinning.** Both the "Hermes is working…" indicator and a
  reasoning trace's spinner are driven by one flag on the row, and an interrupted turn does not always
  deliver the event that clears it. So a turn you stopped kept its indicator running, and repeating that
  left earlier messages stuck in a rendering state, each of them still believing it was working. The
  app now settles the transcript the moment you press Stop, and again whenever the gateway confirms the
  session is idle, so a stopped turn leaves neither a spinner nor a stuck row behind. What the
  interrupted turn had already thought is still kept. (#18)

## 1.3.0

### build 39
- **Queued messages are visible, editable and droppable.** `/queue` (and `/q`) used to hand the message
  straight to the gateway, which keeps one queued prompt and offers no way to see or change it, so it
  had already committed by the time you wanted to fix a typo. Queued messages are now held by the app:
  a strip above the composer shows what is waiting, labelled "Queued for the next turn", and each entry
  can be edited in place (loading it into the composer, where sending updates it instead of starting a
  turn), sent immediately, or dropped. Clearing the composer while editing drops it too. The queue is
  saved, so closing the app does not lose it, and a send that fails leaves the message queued rather
  than losing what you wrote. When the running turn ends the next queued message goes out with queue
  mode forced, so it still can never become a live correction of a running turn. (#17)

## 1.2.9

### build 38
- **Reading is no longer interrupted by a jump.** If you were scrolled up while a reply streamed,
  the view could occasionally jump to a different part of the conversation, sometimes to the very
  start of it. The reading-position hold compensates for new content arriving at the newest end, and
  it was also compensating when the transcript was *replaced* underneath you (which happens when the
  app recovers a session that the gateway has moved on from). Your offset no longer means the same
  content after a replacement, so the compensation was moving you to somewhere else entirely, once
  per layout pass, which is why the jump overshot. A replaced transcript is now recognised and left
  alone: your position is kept, and following the newest message still works as before. (#16)

## 1.2.8

### build 37
- **Images the agent produces now appear.** The gateway sends a client the parsed result of a tool,
  and a tool that generates or downloads a picture names it there. The transcript now looks for a
  fetchable source in that result, meaning a link to an image or embedded image data, and shows the
  picture under the tool row that made it, tappable to open full size. A source that is only a path
  on the gateway is still skipped, because a phone cannot load it, and the placeholder keeps saying
  so rather than showing a broken box. (#15)

## 1.2.7

### build 36
- **Select text across a whole reply.** In markdown mode every paragraph was its own selectable
  widget, so a selection could not leave the block it started in. The message body now renders
  inside a single selection region: one drag or one long-press extends across the whole reply, and
  "Select all" covers the message. Plain-text mode and the reasoning-trace body behave the same
  way, and a vertical drag on the transcript still scrolls the list. (#10)
- **Send photos from the gallery or the camera.** Attach one or more images, see what is pending
  with a preview, filename and size, and remove any of them before sending. Images are staged
  through the gateway's image path with its byte cap enforced before anything is uploaded, and
  removing a staged image detaches it server-side. Non-image files keep using the file path. (#11)
- **Images in replies render.** Data URLs, http(s) images, markdown image syntax and bare image
  paths all render: constrained to a phone-sized preview, rounded, and tappable to open full size.
  Anything the phone genuinely cannot fetch shows a labelled placeholder rather than a broken box,
  so a reply is never silently missing a picture. (#12)
- **A photo you sent now appears in the conversation.** The transcript names a sent photo by the
  gateway-staged path, which a phone cannot fetch, so it used to appear as a placeholder even though
  the app had the bytes moments earlier. Those bytes are now retained for the run under the same
  path, bounded in size and count, and the transcript draws from them. The placeholder is unchanged
  as the fallback. One limitation remains and is documented: an image the *agent* produces is named
  in the transcript but its bytes are never sent to a remote client, so it still shows a placeholder.
  (#11, #12)
- **Tap the context reading for a breakdown.** The compact reading in the title bar now opens a
  meter: category slices (system prompt, tools, memory, conversation) against the model's window,
  with used and remaining. It is fetched when you open it, so the ordinary turn path costs no extra
  round trip, and a gateway that does not report a breakdown shows nothing rather than a guess. (#13)
- **Reasoning level from Settings.** A Reasoning section reads the level currently in force, writes
  the global default, and re-reads afterwards so a write that did not stick is reported as not
  applied rather than shown as success. Unsupported levels are refused. (#14)

## 1.2.6

### build 35
- **Reading earlier no longer jitters.** With the reader scrolled away from the newest message,
  every streamed character still re-laid-out the transcript: the newest end grew, the content
  shifted, and the read-position correction moved it back, two phases per character. Those
  characters are off the bottom of the viewport while you read, so they are no longer painted
  per character at all: the app accumulates them and repaints in one frame when you return to
  the newest end. New messages, tool activity and the end of a turn still appear immediately,
  so the transcript is never frozen. (#1)
- **An expanded reasoning trace stays open while new content streams in.** A trace you had open
  collapsed by itself as soon as a new message started. The transcript is a reversed list, so
  appending a message moves every row's slot, and the rows were being re-created rather than
  moved, which discarded their state (the trace's expansion lives in that state). The rows now
  keep their identity across a shift, and their layout shape is constant rather than changing
  around the read divider. (#9)

## 1.2.5

### build 34
- **Scrolling up while a reply streams no longer snaps back to the newest message.** The real cause
  was not the streaming growth but a mid-stream SHRINK: the reasoning trace is an expandable row
  whose height changes as it animates or reflows, so the content size could drop by hundreds of
  pixels while a turn was running. The read-position hold applied that negative delta, which clamped
  the scroll offset onto the newest end, and the follow-to-bottom latch then re-armed off that
  clamped offset. From there every single streamed character pulled the view back to the bottom, so
  reading an earlier part of the conversation was impossible. Three changes fix it: the follow latch
  now changes only on a real user gesture (never on a programmatic move or a layout clamp), the hold
  ignores a shrinking extent while a turn is streaming (the offset is anchored at the newest end, so
  older content shrinking above the viewport does not move what is on screen), and a scroll that
  settles at the newest end re-arms following as before. (#1)
- The change is pinned by four tests, including the shrink-during-stream case that reproduced the
  original report exactly (`pixels` collapsing to `0.0`).

## 1.2.4

### build 33
- **`/queue` now actually queues.** The command submitted its message as a plain mid-turn
  prompt, so the gateway applied the session's busy mode to it: with the default `interrupt`
  mode the current turn could be redirected or even interrupted instead of the message running
  after it. `/queue` and its `/q` alias now pass `queued: true`, which forces queue mode on the
  gateway so a run-after message can never become a live correction of the running turn. Plain
  mid-turn sends and skill kickoffs keep the session's busy mode, matching the desktop. (#2)
- **Compression acknowledges when it starts.** Tapping *Compress context* was silent until the
  result toast at the end, and the gateway's own progress line only appears for conversations of
  four or more messages and was easy to miss. The app now shows a start notice the moment the
  request is accepted, and the gateway's progress text still fills the status line while it
  runs. (#3)
- **Scrolling while a reasoning trace streams is now pinned in tests.** Build 32 already let a
  live gesture win while a message streams; the reasoning path uses the same guard, and a
  regression test now proves the trace case directly so it cannot regress. (#1)
- CI pins `ubuntu-24.04` ahead of GitHub's October 19 migration of the `ubuntu-latest` label to
  Ubuntu 26, so the runner image does not change under the project. (#5)

## 1.2.3

### build 32
- **You can read while a reply streams.** Scrolling up during a streaming reply now holds your
  position with the response continuing to grow below, instead of the view being dragged back to the
  newest message on every streamed character. Following resumes when you return to the bottom.
- The cause was that the follow path jumped to the newest end without checking whether a gesture was
  in flight. A streamed reply delivers a change every few milliseconds, so each jump cancelled the
  drag before it could move the view far enough to stop following: the offset could never escape the
  near-bottom band. A live gesture now wins, and a content-size change can no longer re-arm the
  follow mid-drag either.

## 1.2.2

### build 31
- No user-visible changes. This build exists to correct the packaging metadata that an F-Droid
  submission depends on: Flutter is now pinned exactly (`flutter: 3.47.2`) rather than to the old
  `>=3.22.0` range, which both understated what the project needs and could not be read by F-Droid's
  build tooling, and the recipe now clones the Flutter SDK's stable branch and checks out the version
  the project declares, which is the convention other Flutter apps in their repository follow.

## 1.2.1

### build 30
- The connection screen offers **Sign in with Hermes** as soon as it knows the gateway, instead of
  only appearing after you press Test connection.
- That screen now also keeps the **bearer token field available alongside the sign-in button**, so a
  token minted elsewhere is still a way in. Previously the field vanished for exactly the gateways
  that support signing in, leaving no way to paste one.
- The connection screen shows the app's own logo in place of a generic aeroplane icon.
- Its tagline now comes from the same constant the splash uses, so the two screens can no longer
  disagree about the app's one-liner.
- Field explanations wrap properly. Flutter ellipsizes a helper after one line unless a line limit
  is set, which was hiding most of the token explanations on a phone.
- The README explains, in plain terms, the three ways to reach a gateway: the same Wi-Fi, a private
  network between your devices, or a hosted gateway shared with you.

## 1.2.0

### build 29
- The application ID is now `com.ionfyre.talaria`, under a domain the project owns, which is what
  F-Droid asks for. This installs as a **new app**: uninstall any earlier build first, and the
  saved gateway settings will not carry over.
- Markdown rendering moved from the discontinued `flutter_markdown` to `flutter_markdown_plus`.
- Prepared for F-Droid: listing text, screenshots and a per-version changelog under `fastlane/`, a
  submission recipe at `docs/fdroid/com.ionfyre.talaria.yml`, and a documented read against their
  inclusion policy.
- The README's privacy section now states plainly what the app does not do: no tracking, no
  analytics, no advertising, no crash reporting, no backend of ours, and nothing leaves the device
  unless you send it.
- Build documentation names OpenJDK (Temurin) explicitly, since F-Droid rejects proprietary build
  tools including Oracle's JDK.

## 1.1.3

### build 28
- A conversation can be searched from the conversation list. The filter matches titles and previews
  as you type, keeps the search box visible when nothing matches, and offers Clear search.
- Settings has a Diagnostics section that copies a bug report: app version, platform, gateway host,
  and the most recent error with its stack trace. Never the gateway token. The same report is offered
  in place when a screen hits an error, and the report panel now works in released builds, not only
  debug ones, so a bug can be reported without installing a debug APK.
- Fixed the app getting stuck on "Loading conversation…" after a force close and reopen.

## 1.1.2

### build 27
- Opening a long conversation now shows a loading state instead of the "Ask Hermes anything" empty
  state, which made a conversation that was still loading look like a brand new one, and could read
  as though the rest of the list had gone missing.
- A model switch is now sent only when the conversation is genuinely live on the gateway. A switch
  the gateway defers to the next turn, or refuses, is reported as such instead of being shown as
  applied, which is how the app bar could disagree with the model that actually answered.
- Searching the model list with no results no longer removes the search field, and offers a Clear
  search action to get back to the full list.

## 1.1.1

### build 26
- The app bar now shows how much of the model's context window the current conversation is
  using, right of the model name, for example `24.5k/128k`. It stays hidden until the gateway
  reports a real measurement, so it never shows a fabricated 0%.

## 1.1.0

### build 25
- Fixed assistant commentary being printed twice when a tool call followed it: the sentence
  appeared once before the tool block and once after it. An authoritative text update from
  the gateway now replaces the segment it belongs to instead of adding a second copy.

### build 24
- Clarify and approval prompts are answerable again. Replies now carry the request id the
  gateway resolves them by (and a question id for multi-question forms), so the card can be
  answered and cleared instead of sitting on screen. Multi-question prompts render every
  question with its own choices, and there is a Dismiss button.
- Expired requests clear their card, and a reply the gateway no longer knows about drops the
  card rather than re-arming it.

### build 23
- The gateway now reports an error instead of a false success when a session-scoped
  setting names a session that no longer exists; the app recovers by re-attaching the
  stored conversation and retrying once.
- Removed the trailing status pill from the transcript. It mostly echoed internal agent
  chatter and could sit on a stale "Using <tool>…" line for a whole turn. Failures now
  surface as a SnackBar so nothing goes silent.
- Fixed a transcript that could blank during a long turn on a very large conversation:
  context compaction rewrites the history mid-turn, so transcript reads are now deferred
  until the compaction reports done.

### build 22
- Changing the model in an open conversation now verifies it lands on that conversation's
  live session first, so the pick can no longer be applied to nothing.
- An empty history read can no longer wipe a transcript that is on screen, and a resume
  that hydrates no rows arms a follow-up read instead of leaving a blank view.
- Status notices only carry meaningful kinds; internal lifecycle narration is ignored.

### build 21
- Fixed unreadable blockquotes in dark mode (white text on the markdown package's
  hardcoded light-blue panel).

### build 20
- Streaming performance: transcript rows are memoized against a per-message revision so a
  streamed delta rebuilds only the row that changed; derived message text is cached; the
  conversation roster skips no-op refreshes.
- Fixed a bug where resuming or refreshing a conversation re-displayed reasoning traces
  that the user had hidden.

### build 19
- Fixed the follow/jump-to-latest arrow going stale when content size changed (expanding
  or collapsing a trace), rather than on scroll.

### build 18
- Hardened the transcript list against a render-tree assertion that could replace the
  conversation with an error screen after selecting text while streaming.

### build 17
- Recovery for a conversation whose runtime session was reaped after a background
  disconnect: the app re-attaches the stored session, so the next send, Stop, and the
  status dot work again.
- The reconnect banner no longer lingers after recovery.

### build 16
- Delete conversation now works, with a confirmation dialog and an honest result message,
  instead of silently doing nothing.

### build 15
- A send that never reaches the gateway no longer leaves a ghost message; the draft is
  restored to the composer instead.

### build 14
- Reading position is held while a reply streams in, so the transcript no longer drifts
  under the reader.

### build 13
- Assistant turns render in their true order: text, thinking, and tool activity are kept
  as an ordered part list instead of being regrouped by kind.
- Fixed composer thrash caused by a variable-height input resizing the transcript.
- Splash brand identity.

### build 12
- Conversation roster headers and time pills restyled for contrast.

### build 11
- Goal bar gains a close button that clears the goal through the gateway.

### build 10
- Reversed transcript list, so opening a long conversation anchors on the newest message
  instead of painting from the top and jumping.
- Fixed a status line that stuck on "Refreshing session…" after a reconnect.

### build 9
- Rich Markdown rendering for assistant replies (selectable text, working links, themed
  code blocks) with a settings toggle.
- Persistent goal bar mirroring the gateway's goal state.

### build 8
- Conversation list segmentation into pinned plus time buckets, with client-side pinning.

### builds 6–7
- Time-section breaks in the transcript (Today / Yesterday / date).

Older internal builds predate this changelog.
