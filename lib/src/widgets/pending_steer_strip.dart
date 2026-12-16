import 'package:flutter/material.dart';

import '../models/models.dart';

/// The steers the running turn has accepted but not yet shown in history.
///
/// Display-only on purpose: a canonical `session.steer` / `session.redirect`
/// creates no admission row, publishes no pending rows, and offers no
/// withdraw/cancel/edit verb (`gateway/session_busy_controls.py`), so there is
/// nothing here to act on. The strip is ACK-driven and clears at the turn
/// boundary, when the post-turn history refresh replays each steer as a user
/// row. A visual clone of [QueuedPromptStrip] (same decoration and header/row
/// rhythm) but with zero action controls and a bounded, scrollable row list.
class PendingSteerStrip extends StatelessWidget {
  const PendingSteerStrip({super.key, required this.steers});

  final List<PendingSteer> steers;

  @override
  Widget build(BuildContext context) {
    if (steers.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.alt_route, size: 14, color: muted),
              const SizedBox(width: 6),
              Text(
                steers.length == 1
                    ? 'Steering the running turn'
                    : '${steers.length} steering the running turn',
                style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600, color: muted),
              ),
            ],
          ),
          Text(
            'Arrives after the next tool call.',
            style: theme.textTheme.labelSmall?.copyWith(color: muted),
          ),
          // Bound the band so a burst of steers cannot push the composer off
          // screen; the rows scroll within it. No actions live on these rows.
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 120),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final s in steers)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        s.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}