import 'package:flutter/material.dart';

import '../models/models.dart';
import '../store/chat_store.dart';

/// The work a conversation has running that its transcript cannot show.
///
/// None of this reaches the durable rows, so a viewer that paints only
/// transcript rows shows a busy conversation as idle:
///
///   * a task list exists only as full `todo.updated` snapshots;
///   * a delegated subagent is relayed onto the PARENT session's sid as
///     `subagent.start` / `subagent.tool` / `subagent.complete`;
///   * a `/background` or `/btw` side agent's answer exists ONLY as its
///     `*.complete` event, and an agent-owned process reports through
///     `agent.terminal.output` / `terminal.close`.
///
/// Queued prompts and a long-horizon `/goal` keep their own strips (the queue
/// is editable, the goal survives many turns); this panel carries the rest and
/// renders nothing when the conversation has none of it.
class ActivityPanel extends StatefulWidget {
  const ActivityPanel({required this.store, super.key});

  final ChatStore store;

  @override
  State<ActivityPanel> createState() => _ActivityPanelState();
}

class _ActivityPanelState extends State<ActivityPanel> {
  bool _collapsed = false;

  @override
  Widget build(BuildContext context) {
    // Live work: the panel follows the store itself instead of trusting that
    // some ancestor happens to rebuild this subtree, so a turn ending (or a
    // child completing) repaints the header motion immediately.
    return AnimatedBuilder(
      animation: widget.store,
      builder: (context, _) => _body(context),
    );
  }

  Widget _body(BuildContext context) {
    final store = widget.store;
    final todos = store.todos;
    final subagents = store.subagents;
    final side = store.backgroundTasks;
    if (todos.isEmpty && subagents.isEmpty && side.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    // Motion needs evidence that work is happening NOW, on this conversation:
    // a turn that is streaming, plus something inside it actually running. A
    // child that was only accepted (`spawn_requested`), and a plan left
    // `in_progress` after its turn ended, are intent markers — they render as
    // what they are and stay still.
    final working = store.streaming &&
        (subagents.any((s) => s.running) ||
            side.any((b) => b.running) ||
            todos.any((t) => t.isInProgress));
    final summary = <String>[
      if (todos.isNotEmpty) '${store.todosSettled}/${todos.length} tasks',
      if (subagents.isNotEmpty)
        subagents.length == 1
            ? '1 delegated task'
            : '${subagents.length} delegated tasks',
      if (side.isNotEmpty)
        side.length == 1 ? '1 side job' : '${side.length} side jobs',
    ];
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => setState(() => _collapsed = !_collapsed),
            child: Row(
              children: [
                if (working)
                  WorkingPulse(size: 10, color: theme.colorScheme.primary)
                else
                  Icon(Icons.fact_check_outlined,
                      size: 14, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    summary.join('  ·  '),
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
                Icon(
                  _collapsed
                      ? Icons.expand_more
                      : Icons.expand_less,
                  size: 18,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
          if (!_collapsed) ...[
            ConstrainedBox(
              // The panel sits above the composer, so unbounded growth here
              // shrinks the transcript viewport under a reader parked mid-page.
              // The glance surface is capped; the full plan stays on the host.
              constraints: const BoxConstraints(maxHeight: 216),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
            if (todos.isNotEmpty) ...[
              _Section(
                  label: 'Task list',
                  accent: theme.colorScheme.primary,
                  trailing: LinearProgressIndicator(
                    value: todos.isEmpty
                        ? 0
                        : store.todosSettled / todos.length,
                    minHeight: 3,
                    borderRadius: BorderRadius.circular(2),
                  )),
              for (final t in todos.take(_maxVisibleTodos))
                _TodoRow(item: t),
              if (todos.length > _maxVisibleTodos)
                _MoreRows(count: todos.length - _maxVisibleTodos),
            ],
            if (subagents.isNotEmpty) ...[
              _Section(
                  label: 'Delegated',
                  accent: theme.colorScheme.primary,
                  trailing: null),
              for (final s in subagents.take(_maxVisibleRows))
                _SubagentRow(item: s),
              if (subagents.length > _maxVisibleRows)
                _MoreRows(count: subagents.length - _maxVisibleRows),
            ],
            if (side.isNotEmpty) ...[
              _Section(
                  label: 'Side work',
                  accent: theme.colorScheme.primary,
                  trailing: null),
              for (final b in side.take(_maxVisibleRows)) _SideRow(item: b),
              if (side.length > _maxVisibleRows)
                _MoreRows(count: side.length - _maxVisibleRows),
            ],
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// A plan longer than this is summarized; the whole list is on the host and
  /// the composer strip is a glance surface, not a task manager.
  static const int _maxVisibleTodos = 8;

  /// Delegations and side processes are capped as well: a 10-child fan-out is
  /// real, but the composer strip is a glance surface, not a job browser.
  static const int _maxVisibleRows = 6;
}

class _MoreRows extends StatelessWidget {
  const _MoreRows({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 22, top: 2),
      child: Text(
        '+$count more',
        // A count is a structural label, so it gets full-contrast ink rather
        // than variant gray.
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSurface,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.label, required this.accent, this.trailing});

  final String label;
  final Color accent;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 8, 2, 2),
      child: Row(
        children: [
          Text(label,
              style: theme.textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700, color: accent)),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            Expanded(child: trailing!),
          ],
        ],
      ),
    );
  }
}

class _TodoRow extends StatelessWidget {
  const _TodoRow({required this.item});

  final TodoItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (IconData icon, Color color) = switch (item.status) {
      'completed' => (Icons.check_circle, theme.colorScheme.primary),
      'cancelled' => (Icons.remove_circle_outline,
          theme.colorScheme.onSurfaceVariant),
      'in_progress' => (Icons.arrow_right_alt, theme.colorScheme.primary),
      _ => (Icons.radio_button_unchecked, theme.colorScheme.onSurfaceVariant),
    };
    return Padding(
      padding: EdgeInsets.only(left: item.parent.isEmpty ? 2 : 18, top: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 6),
            child: Semantics(
                label: item.status.replaceAll('_', ' '),
                child: Icon(icon, size: 15, color: color)),
          ),
          Expanded(
            child: Text(
              item.content,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: item.isSettled
                    ? theme.colorScheme.onSurfaceVariant
                    : theme.colorScheme.onSurface,
                decoration:
                    item.isCancelled ? TextDecoration.lineThrough : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SubagentRow extends StatelessWidget {
  const _SubagentRow({required this.item});

  final SubagentActivity item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final detail = <String>[
      if (item.running && item.toolName.isNotEmpty)
        'in ${item.toolName}',
      if (item.toolCount > 0) '${item.toolCount} tools',
      if (item.apiCalls > 0) '${item.apiCalls} calls',
      if (item.taskCount > 1) 'task ${item.taskIndex + 1}/${item.taskCount}',
      // The gateway's own word for how it ended, when there is one. `endedWithoutVerdict`
      // rows still carry the last live status word ("running"), and printing that
      // under a row that is not running would contradict the glyph.
      if (!item.running &&
          !item.pending &&
          !item.endedWithoutVerdict &&
          item.status != 'completed')
        item.status,
    ];
    final summary = item.summary.split('\n').first;
    // A child the host stopped listing without ever publishing a terminal status
    // has an unknown outcome. Say which, rather than leaving a bare glyph.
    final tail = item.endedWithoutVerdict && item.note.isNotEmpty
        ? item.note
        : summary;
    return Padding(
      padding: const EdgeInsets.only(left: 2, top: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3, right: 7),
            child: _StatusGlyph(
                running: item.running,
                // `interrupted`, `cancelled`, `stopped` and `dismissed` are
                // endings the host reported, and none of them is a success.
                // Under `failed: item.failed` (failed|error|timeout only) every
                // other terminal word fell through to the completion check, so
                // an interrupted child wore a green tick beside its own word.
                failed: item.unsuccessful,
                // An open circle for both "accepted, not started" and "the host
                // stopped listing it and never said how it ended": the glyph must
                // not claim more than the evidence says. The gateway's own word
                // for having no verdict is the same case.
                pending: item.pending ||
                    item.endedWithoutVerdict ||
                    item.status == 'unknown'),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurface),
                ),
                if (detail.isNotEmpty ||
                    item.pending ||
                    (!item.running && tail.isNotEmpty))
                  Text(
                    [
                      if (detail.isNotEmpty) detail.join(' · '),
                      if (item.pending) 'accepted, not started yet',
                      if (!item.running && tail.isNotEmpty) tail,
                    ].join(' — '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: theme.colorScheme.onSurface),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SideRow extends StatelessWidget {
  const _SideRow({required this.item});

  final BackgroundActivity item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final kind = switch (item.kind) {
      'btw' => 'Side question',
      'process' => 'Process',
      _ => 'Background task',
    };
    final tail = item.detail.split('\n').first;
    return Padding(
      padding: const EdgeInsets.only(left: 2, top: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3, right: 7),
            child: _StatusGlyph(
                running: item.running,
                failed: item.failed,
                // A row that stopped without anyone with authority saying how it
                // ended - its read-only tab closed, a turn ended, the host simply
                // stopped reporting it - is not a completion. Open circle: the
                // glyph must not claim more than the evidence says.
                pending: !item.running && !item.failed && !item.outcomeKnown),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.label.isEmpty ? kind : item.label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurface),
                ),
                if (tail.isNotEmpty || item.note.isNotEmpty)
                  Text(
                    [
                      if (tail.isNotEmpty) tail,
                      if (item.note.isNotEmpty) item.note,
                    ].join(' — '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: theme.colorScheme.onSurface),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusGlyph extends StatelessWidget {
  const _StatusGlyph(
      {required this.running, required this.failed, this.pending = false});

  final bool running;
  final bool failed;

  /// Accepted but not started: an open circle, so the row neither spins nor
  /// claims completion.
  final bool pending;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (pending) {
      return Icon(Icons.radio_button_unchecked,
          size: 15, color: theme.colorScheme.onSurface);
    }
    if (running) {
      return SizedBox(
        width: 12,
        height: 12,
        child: CircularProgressIndicator(
            strokeWidth: 2, color: theme.colorScheme.primary),
      );
    }
    return Icon(
      failed ? Icons.error : Icons.check_circle,
      size: 15,
      color: failed ? theme.colorScheme.error : theme.colorScheme.primary,
    );
  }
}

/// A small breathing dot: motion that says "this conversation is working now"
/// without a spinner's implied progress. Used by the activity header and the
/// roster, so a busy conversation is recognizable at a glance from either.
class WorkingPulse extends StatefulWidget {
  const WorkingPulse({this.color, this.size = 9, super.key});

  /// The pulse has to read against whatever surface carries it (panel header,
  /// roster dot, the connection chip in the app bar), so the caller names the
  /// ink instead of the widget assuming `primary`.
  final Color? color;
  final double size;

  @override
  State<WorkingPulse> createState() => _WorkingPulseState();
}

class _WorkingPulseState extends State<WorkingPulse> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1100))
    ..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tint = widget.color ?? theme.colorScheme.primary;
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        return Opacity(
          opacity: 0.35 + 0.65 * t,
          child: Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              color: tint,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: tint.withValues(alpha: 0.45 * t),
                  blurRadius: 6 * t,
                  spreadRadius: 2 * t,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
