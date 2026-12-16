import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../design/zend_tokens.dart';
import '../../models/discover_models.dart';
import '../../navigation/zend_routes.dart';
import 'app_detail_screen.dart';
import 'zapp_sheet.dart';

TextStyle storeText(
  ZendTheme zt,
  double size, {
  FontWeight w = FontWeight.w400,
  Color? c,
}) => TextStyle(
  fontFamily: 'Geist',
  fontSize: size,
  fontWeight: w,
  color: c ?? zt.textPrimary,
);

/// Opens an app's detail page. On desktop web it lands in the right-hand pane.
Future<void> openStoreApp(BuildContext context, String slug) =>
    pushZendSlide<void>(context, AppDetailScreen(slug: slug));

/// An app icon: the picture, or the first letter of its name on a soft tile.
class StoreIcon extends StatelessWidget {
  const StoreIcon({super.key, required this.name, this.url, this.size = 56});
  final String name;
  final String? url;
  final double size;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final letter = name.isEmpty ? '?' : name.characters.first.toUpperCase();
    final fallback = Center(
      child: Text(
        letter,
        style: storeText(zt, size * 0.42, w: FontWeight.w700, c: zt.textSecondary),
      ),
    );
    return Semantics(
      label: '$name icon',
      excludeSemantics: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.23),
        child: Container(
          width: size,
          height: size,
          color: zt.bgSecondary,
          child: url == null
              ? fallback
              : CachedNetworkImage(
                  imageUrl: url!,
                  fit: BoxFit.cover,
                  fadeInDuration: ZendMotion.quick,
                  errorWidget: (_, _, _) => fallback,
                  placeholder: (_, _) => const SizedBox.shrink(),
                ),
        ),
      ),
    );
  }
}

/// The pill at the end of a row: **Open** for an app the person has connected, **Get** otherwise.
/// Both start the same flow; Zend's own consent screen comes first for a new app.
class GetPill extends StatelessWidget {
  const GetPill({super.key, required this.app, this.large = false});
  final StoreCard app;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final label = app.connected ? 'Open' : 'Get';
    return Semantics(
      button: true,
      label: '$label ${app.name}',
      excludeSemantics: true,
      child: Material(
        color: zt.bgSecondary,
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: () => openZApp(context, app.slug),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: large ? 28 : 18,
              vertical: large ? 12 : 7,
            ),
            child: Text(
              label,
              style: storeText(
                zt,
                large ? 16 : 14,
                w: FontWeight.w700,
                c: zt.accent,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One app as a row: icon, name, one line about it, how many people use it, and Get or Open.
class StoreRow extends StatelessWidget {
  const StoreRow({super.key, required this.app, this.rank});
  final StoreCard app;

  /// Shown as a number in front of the icon, for charts.
  final int? rank;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return InkWell(
      onTap: () => openStoreApp(context, app.slug),
      borderRadius: BorderRadius.circular(ZendRadii.card),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            if (rank != null)
              SizedBox(
                width: 28,
                child: Text(
                  '$rank',
                  style: storeText(zt, 17, w: FontWeight.w700, c: zt.textSecondary),
                ),
              ),
            StoreIcon(name: app.name, url: app.iconUrl, size: 60),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    app.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: storeText(zt, 16, w: FontWeight.w600),
                  ),
                  if (app.tagline != null)
                    Text(
                      app.tagline!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: storeText(zt, 13, c: zt.textSecondary),
                    ),
                  Text(
                    app.socialLine,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: storeText(
                      zt,
                      12,
                      c: app.friendsUsing > 0 ? zt.accent : zt.textSecondary,
                      w: app.friendsUsing > 0 ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            GetPill(app: app),
          ],
        ),
      ),
    );
  }
}

/// A section title with an optional "See all".
class StoreSectionHeader extends StatelessWidget {
  const StoreSectionHeader(this.title, {super.key, this.subtitle, this.onSeeAll});
  final String title;
  final String? subtitle;
  final VoidCallback? onSeeAll;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: storeText(zt, 22, w: FontWeight.w700),
                  ),
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      style: storeText(zt, 14, c: zt.textSecondary),
                    ),
                  ),
              ],
            ),
          ),
          if (onSeeAll != null)
            TextButton(
              onPressed: onSeeAll,
              child: Text(
                'See all',
                style: storeText(zt, 14, w: FontWeight.w600, c: zt.accent),
              ),
            ),
        ],
      ),
    );
  }
}

/// A sideways shelf that shows three apps at a time per page and snaps page to page, with a peek of
/// the next page so it's clear there's more. With three apps or fewer it's just a list.
class StoreShelfRows extends StatelessWidget {
  const StoreShelfRows({
    super.key,
    required this.apps,
    this.perPage = 3,
    this.ranked = false,
  });
  final List<StoreCard> apps;
  final int perPage;

  /// Number the rows 1, 2, 3 (a chart).
  final bool ranked;

  @override
  Widget build(BuildContext context) {
    if (apps.isEmpty) return const SizedBox.shrink();
    final pages = <List<StoreCard>>[
      for (var i = 0; i < apps.length; i += perPage)
        apps.sublist(i, (i + perPage).clamp(0, apps.length)),
    ];
    final rows = pages.first.length;
    if (pages.length == 1) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Column(
          children: [
            for (var r = 0; r < pages.first.length; r++)
              StoreRow(app: pages.first[r], rank: ranked ? r + 1 : null),
          ],
        ),
      );
    }
    // Each row is about 78 high.
    return SizedBox(
      height: rows * 78.0 + 4,
      child: PageView.builder(
        padEnds: false,
        controller: PageController(viewportFraction: 0.92),
        itemCount: pages.length,
        itemBuilder: (context, i) => Padding(
          padding: EdgeInsets.only(left: i == 0 ? 20 : 8, right: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var r = 0; r < pages[i].length; r++)
                StoreRow(
                  app: pages[i][r],
                  rank: ranked ? i * perPage + r + 1 : null,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The Featured carousel: big cards, the first screenshot as the backdrop, one app each.
class StoreHeroCarousel extends StatefulWidget {
  const StoreHeroCarousel({super.key, required this.heroes});
  final List<StoreHero> heroes;

  @override
  State<StoreHeroCarousel> createState() => _StoreHeroCarouselState();
}

class _StoreHeroCarouselState extends State<StoreHeroCarousel> {
  final _controller = PageController(viewportFraction: 0.9);
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final heroes = widget.heroes;
    if (heroes.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        SizedBox(
          height: 360,
          child: PageView.builder(
            controller: _controller,
            itemCount: heroes.length,
            onPageChanged: (i) => setState(() => _page = i),
            itemBuilder: (context, i) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: _HeroCard(hero: heroes[i]),
            ),
          ),
        ),
        if (heroes.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < heroes.length; i++)
                  AnimatedContainer(
                    duration: ZendMotion.quick,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    width: i == _page ? 18 : 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: i == _page ? zt.textPrimary : zt.border,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _HeroCard extends StatelessWidget {
  const _HeroCard({required this.hero});
  final StoreHero hero;

  @override
  Widget build(BuildContext context) {
    final app = hero.card;
    const ink = Color(0xFF052F26);
    return Semantics(
      container: true,
      label: 'Featured: ${app.name}. ${hero.blurb ?? app.tagline ?? ''}',
      child: Material(
        color: ink,
        borderRadius: BorderRadius.circular(ZendRadii.sheet),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => openStoreApp(context, app.slug),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (app.preview != null)
                CachedNetworkImage(
                  imageUrl: app.preview!,
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                  errorWidget: (_, _, _) => const SizedBox.shrink(),
                ),
              // Dark to the bottom so the words are readable on any picture.
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.35, 1],
                    colors: [Color(0x00052F26), Color(0xF2052F26)],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'FEATURED',
                      style: TextStyle(
                        fontFamily: 'Geist',
                        fontSize: 12,
                        letterSpacing: 1.4,
                        fontWeight: FontWeight.w600,
                        color: Color(0xCCFFFFFF),
                      ),
                    ),
                    const Spacer(),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        StoreIcon(name: app.name, url: app.iconUrl, size: 56),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                app.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontFamily: 'Geist',
                                  fontSize: 22,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                              Text(
                                hero.blurb ?? app.tagline ?? '',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontFamily: 'Geist',
                                  fontSize: 13,
                                  color: Color(0xE6FFFFFF),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        _LightPill(app: app),
                      ],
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

class _LightPill extends StatelessWidget {
  const _LightPill({required this.app});
  final StoreCard app;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white,
    shape: const StadiumBorder(),
    child: InkWell(
      customBorder: const StadiumBorder(),
      onTap: () => openZApp(context, app.slug),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
        child: Text(
          app.connected ? 'Open' : 'Get',
          style: const TextStyle(
            fontFamily: 'Geist',
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: Color(0xFF0F0F0E),
          ),
        ),
      ),
    ),
  );
}

/// Small centred message for loading problems and empty results.
class StoreMessage extends StatelessWidget {
  const StoreMessage(this.text, {super.key, this.action, this.onAction});
  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.all(40),
      child: Column(
        children: [
          Text(
            text,
            textAlign: TextAlign.center,
            style: storeText(zt, 15, c: zt.textSecondary),
          ),
          if (action != null) ...[
            const SizedBox(height: 14),
            TextButton(onPressed: onAction, child: Text(action!)),
          ],
        ],
      ),
    );
  }
}

/// The icon used in the search field and elsewhere; kept here so screens share one look.
const storeSearchIcon = PhosphorIconsRegular.magnifyingGlass;

/// A grey placeholder block while the first load is in flight.
class StoreSkeleton extends StatelessWidget {
  const StoreSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget block(double h, {double? w, double r = 16}) => Container(
      height: h,
      width: w,
      decoration: BoxDecoration(
        color: zt.bgSecondary,
        borderRadius: BorderRadius.circular(r),
      ),
    );
    return ExcludeSemantics(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            block(300, r: 24),
            const SizedBox(height: 28),
            block(22, w: 160, r: 6),
            const SizedBox(height: 14),
            for (var i = 0; i < 3; i++) ...[
              Row(
                children: [
                  block(60, w: 60, r: 14),
                  const SizedBox(width: 14),
                  Expanded(child: block(40, r: 8)),
                ],
              ),
              const SizedBox(height: 14),
            ],
          ],
        ),
      ),
    );
  }
}
