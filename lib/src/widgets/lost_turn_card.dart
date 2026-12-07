import 'package:flutter/material.dart';

/// The conversation is paused on a turn the gateway lost, and this card is the
/// only way out of that state from a phone.
///
/// When the gateway restarts while a turn is in flight, it marks that turn's
/// outcome as unknown and refuses to run ANYTHING queued behind it until a human
/// acknowledges it (`gateway/session_authority.py`: the drain raises
/// `unknown_execution` while any such row exists). Hermes Desktop has a Discard
/// control for exactly this case. Until round 71 the phone read none of it, so a
/// stalled conversation could only be repaired at a desk: the pill kept saying
/// working, Stop was a no-op, and every new message piled up behind a row that
/// could never settle.
///
/// The wording deliberately avoids the gateway's internal vocabulary
/// ("admission", "unknown execution", "FIFO"). It says what happened, what is
/// blocked, what the button does, and what does NOT get lost.
class LostTurnCard extends StatelessWidget {
  const LostTurnCard({
    super.key,
    required this.visible,
    this.lostText = '',
    this.queuedBehind = 0,
    this.busy = false,
    this.onDiscard,
  });

  final bool visible;

  /// The user's own message that the gateway was working on, as the host stored
  /// it. Naming it is what lets the user tell WHICH turn died.
  final String lostText;

  /// How many of the user's later messages are waiting behind it.
  final int queuedBehind;

  /// A discard request is in flight.
  final bool busy;

  final VoidCallback? onDiscard;

  static const _amber = Color(0xFFE0A800);

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final body = theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurface, height: 1.35);
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
      decoration: BoxDecoration(
        color: _amber.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _amber.withValues(alpha: 0.55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.pause_circle_outline, size: 16, color: _amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'This conversation is paused',
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'A turn was lost when the gateway restarted. Nothing queued here '
            'will run until it is discarded.',
            style: body,
          ),
          if (lostText.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'It was working on: “${lostText.trim()}”',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall
                  ?.copyWith(fontStyle: FontStyle.italic, height: 1.35),
            ),
          ],
          if (queuedBehind > 0) ...[
            const SizedBox(height: 4),
            Text(
              queuedBehind == 1
                  ? 'One of your messages is waiting behind it.'
                  : '$queuedBehind of your messages are waiting behind it.',
              style: body,
            ),
          ],
          const SizedBox(height: 4),
          Text(
            'Discarding does not delete anything. Your message stays in the '
            'transcript, so you can send it again.',
            style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant, height: 1.35),
          ),
          const SizedBox(height: 2),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: _amber,
                foregroundColor: theme.colorScheme.onSurface,
                textStyle: theme.textTheme.labelMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              onPressed: busy ? null : onDiscard,
              child: Text(busy ? 'Discarding…' : 'Discard lost turn'),
            ),
          ),
        ],
      ),
    );
  }
}
