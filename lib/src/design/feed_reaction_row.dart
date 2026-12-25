import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../models/activity_edge.dart';
import 'zend_tokens.dart';

/// The line under a feed item: up to three emoji with their counts, then the
/// comment indicator. Payment rows and ZApp cards share this one widget, so
/// the two always read the same.
///
/// Emoji are set as text with a count, no chip (zend-site's `.feed-reactions`).
/// Yours reads in ink, everyone else's in the faint grey. The comment icon is
/// filled with the accent when there is something to read, and outlined and
/// muted when there is not. It shows even at zero, so the row advertises that
/// commenting is possible.
class FeedReactionRow extends StatelessWidget {
  const FeedReactionRow({
    super.key,
    required this.reactions,
    required this.commentCount,
  });

  final List<EdgeReactionCount> reactions;
  final int commentCount;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final total = reactions.fold<int>(0, (sum, r) => sum + r.count);
    return Row(
      children: [
        if (total == 0)
          Icon(
            PhosphorIconsRegular.smileyWink,
            size: 16,
            color: zt.textSecondary,
            semanticLabel: 'No reactions yet',
          )
        else
          for (final r in reactions.take(3))
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: r.emoji,
                      style: ZendTextStyles.emoji.copyWith(fontSize: 15),
                    ),
                    TextSpan(text: ' ${r.count}'),
                  ],
                ),
                style: ZendTextStyles.tabularNumeric.copyWith(
                  fontSize: 13,
                  fontWeight: r.reactedByMe ? FontWeight.w600 : FontWeight.w500,
                  color: r.reactedByMe ? zt.textPrimary : zt.faint,
                ),
              ),
            ),
        const SizedBox(width: 14),
        Icon(
          commentCount > 0
              ? PhosphorIconsFill.chatCircle
              : PhosphorIconsRegular.chatCircle,
          size: 15,
          color: commentCount > 0 ? zt.accent : zt.textSecondary,
        ),
        if (commentCount > 0) ...[
          const SizedBox(width: 4),
          Text(
            '$commentCount',
            style: ZendTextStyles.tabularNumeric.copyWith(
              fontSize: 12,
              color: zt.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ],
    );
  }
}
