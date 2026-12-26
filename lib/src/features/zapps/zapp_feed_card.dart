import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/zend_format.dart';
import '../../core/zend_state.dart';
import '../../design/feed_reaction_row.dart';
import '../../design/zend_avatar.dart';
import '../../design/zend_motion_widgets.dart';
import '../../design/zend_tint.dart';
import '../../design/zend_tokens.dart';
import '../../models/activity_edge.dart';
import '../../design/zend_verified_badge.dart';
import 'zapp_card.dart';
import 'zapp_card_sheet.dart';

/// Reaction and comment calls reuse the activity edge endpoints; the server routes this kind
/// to its own tables.
const kAppCardKind = 'app_card';

DateTime appCardTime(Map<String, dynamic> card) =>
    DateTime.tryParse(card['created_at'] as String? ?? '')?.toLocal() ??
    DateTime.fromMillisecondsSinceEpoch(0);

String appCardPosterName(Map<String, dynamic> card) {
  final p = card['poster'] as Map? ?? const {};
  final name = (p['display_name'] as String?)?.trim() ?? '';
  if (name.isNotEmpty) return name;
  final tag = (p['zendtag'] as String?) ?? '';
  return tag.isEmpty ? 'Someone' : '@$tag';
}

String _posterInitial(Map<String, dynamic> card) {
  final n = appCardPosterName(card).replaceFirst('@', '');
  return n.isEmpty ? '?' : n[0].toUpperCase();
}

/// A ZApp card shown as an Activity item. It is laid out exactly like a payment row: no box, a
/// hairline between rows, the poster's face with the app's small face tucked under its corner,
/// a one-line headline, then the app's own template as the body, then the shared reaction row.
/// Tapping opens the card with every comment.
///
/// What stays different on purpose: the app's name is always in the headline, in ink, so a
/// person can tell a ZApp made this and not Zend; and the body is drawn by core from the app's
/// slots, so an app can't imitate a payment.
class ZAppFeedCard extends StatefulWidget {
  const ZAppFeedCard({super.key, required this.card, this.divider = false});

  final Map<String, dynamic> card;

  /// Draws a hairline above the row, as payment rows do. Off for the first row under a day header.
  final bool divider;

  @override
  State<ZAppFeedCard> createState() => _ZAppFeedCardState();
}

class _ZAppFeedCardState extends State<ZAppFeedCard> {
  List<EdgeReactionCount> _reactions = const [];
  late int _comments = (widget.card['comment_count'] as num?)?.toInt() ?? 0;

  String get _id => widget.card['id'] as String;

  @override
  void initState() {
    super.initState();
    unawaited(_loadReactions());
  }

  Future<void> _loadReactions() async {
    final svc = ZendScope.read(context).activityDataService;
    // Same settle delay as the other items, so a fast scroll costs nothing.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (!mounted) return;
    try {
      final r = await svc.getEdgeReactions(kAppCardKind, _id);
      if (mounted) setState(() => _reactions = r);
    } catch (_) {}
  }

  Future<void> _open() async {
    final svc = ZendScope.read(context).activityDataService;
    await showAppCardSheet(context, widget.card);
    if (!mounted) return;
    svc.invalidateEdgeReactions(kAppCardKind, _id);
    unawaited(_loadReactions());
    try {
      final c = await svc.getEdgeComments(kAppCardKind, _id);
      if (mounted) setState(() => _comments = c.length);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final poster = widget.card['poster'] as Map? ?? const {};
    final app = widget.card['app'] as Map?;
    final appName = app?['name'] as String? ?? 'an app';
    // A bot's post has no app behind it, so no app face and no "on App".
    final hasApp = widget.card['template'] != 'post' && app != null;
    final posterSeed = poster['user_id'] as String?;
    final nameColor = posterSeed == null || posterSeed.isEmpty
        ? null
        : ZendTint.of(posterSeed, isDark: zt.isDark).name;
    return ZendPressScale(
      child: InkWell(
        onTap: _open,
        borderRadius: BorderRadius.circular(ZendRadii.card),
        child: Container(
          decoration: widget.divider
              ? BoxDecoration(
                  border: Border(top: BorderSide(color: zt.border)),
                )
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 18),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Two faces, as on a payment: the poster's, with the app's tucked under its
              // corner in a page-coloured ring.
              SizedBox(
                width: 54,
                height: 52,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    ZendAvatar(
                      radius: 22,
                      photoUrl: poster['avatar_url'] as String?,
                      initials: _posterInitial(widget.card),
                      seed: posterSeed,
                    ),
                    if (hasApp)
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: Theme.of(context).scaffoldBackgroundColor,
                            shape: BoxShape.circle,
                          ),
                          child: ZendAvatar(
                            radius: 12,
                            // The app's own logo when it has one, else its first letter.
                            photoUrl: app['icon_url'] as String?,
                            initials: appName.isEmpty
                                ? '?'
                                : appName[0].toUpperCase(),
                            seed: app['slug'] as String? ?? appName,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    RichText(
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      text: TextSpan(
                        style: TextStyle(
                          fontFamily: 'Geist',
                          fontSize: 15.5,
                          height: 1.35,
                          color: zt.textPrimary,
                        ),
                        children: [
                          TextSpan(
                            text: appCardPosterName(widget.card),
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: nameColor,
                            ),
                          ),
                          if (poster['human_verified'] == true)
                            verifiedBadgeSpan(),
                          if (poster['automated'] == true) automatedBadgeSpan(),
                          if (hasApp) ...[
                            const TextSpan(text: ' on '),
                            TextSpan(
                              text: appName,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      formatRelativeTime(appCardTime(widget.card)),
                      style: ZendTextStyles.caption.copyWith(color: zt.faint),
                    ),
                    const SizedBox(height: 8),
                    // The app's own card, drawn by core, as the body of this row.
                    ZAppCard(card: widget.card, inFeed: true),
                    const SizedBox(height: 12),
                    FeedReactionRow(
                      reactions: _reactions,
                      commentCount: _comments,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
