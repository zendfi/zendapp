import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/zend_state.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../models/discover_models.dart';
import '../../services/appkit_service.dart';
import 'discover_widgets.dart';
import 'zapp_share_stub.dart' if (dart.library.js_interop) 'zapp_share_web.dart';

/// One app's page: what it is, who made it, who uses it, what it can do. Built from the same
/// server payload as `discover.usezend.app/apps/<slug>`, with this person's "of your people" and
/// "connected" filled in. **Get** or **Open** starts the usual consent flow.
class AppDetailScreen extends StatefulWidget {
  const AppDetailScreen({super.key, required this.slug});
  final String slug;

  @override
  State<AppDetailScreen> createState() => _AppDetailScreenState();
}

class _AppDetailScreenState extends State<AppDetailScreen> {
  StoreDetail? _app;
  bool _missing = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final svc = AppKitService(ZendScope.of(context).walletService.apiClient);
    try {
      final d = await svc.storeApp(widget.slug);
      if (mounted) setState(() => _app = d);
    } catch (e) {
      if (!mounted) return;
      // A suspended or unlisted app is a 404: say so plainly instead of "try again".
      final gone = e is ApiException && e.statusCode == 404;
      setState(() {
        _missing = gone;
        _failed = !gone;
      });
    }
  }

  Future<void> _share(StoreDetail d) async {
    final url = d.shareUrl;
    if (url.isEmpty) return;
    if (deviceCanShare()) {
      await Share.share('${d.card.name} on Zend: $url');
      return;
    }
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Link copied')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final d = _app;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          tooltip: 'Back',
          icon: Icon(PhosphorIconsRegular.caretLeft, color: zt.textPrimary),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        actions: [
          if (d != null)
            IconButton(
              tooltip: 'Share ${d.card.name}',
              icon: Icon(PhosphorIconsRegular.shareNetwork, color: zt.textPrimary),
              onPressed: () => _share(d),
            ),
        ],
      ),
      body: d != null
          ? AppDetailView(app: d)
          : _missing
          ? const StoreMessage("This app isn't on Discover any more.")
          : _failed
          ? StoreMessage(
              "Couldn't load this app.",
              action: 'Try again',
              onAction: () {
                setState(() => _failed = false);
                _load();
              },
            )
          : const Center(child: CircularProgressIndicator()),
    );
  }
}

/// The page itself, without loading. Public so it can be tested with a payload in hand.
class AppDetailView extends StatelessWidget {
  const AppDetailView({super.key, required this.app});
  final StoreDetail app;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final c = app.card;
    final about = app.about ?? c.tagline;
    return ListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              StoreIcon(name: c.name, url: c.iconUrl, size: 104),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        c.name,
                        style: storeText(zt, 24, w: FontWeight.w700),
                      ),
                    ),
                    if (c.tagline != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          c.tagline!,
                          style: storeText(zt, 14, c: zt.textSecondary),
                        ),
                      ),
                    if (app.info.developer != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          app.info.developer!.name,
                          style: storeText(zt, 14, w: FontWeight.w600, c: zt.accent),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: Row(
            children: [
              GetPill(app: c, large: true),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  c.connected
                      ? 'Already on your Zend'
                      : 'Zend asks you before it shares anything',
                  style: storeText(zt, 12, c: zt.textSecondary),
                ),
              ),
            ],
          ),
        ),
        _FactsStrip(facts: app.facts),
        if (app.screenshots.isNotEmpty) _Screenshots(app: app),
        if (about != null) _About(text: about),
        if (app.whatsNew != null) _WhatsNew(item: app.whatsNew!),
        _SafetyCard(safety: app.safety),
        _InfoTable(info: app.info),
        if (app.moreFromDeveloper.isNotEmpty) ...[
          StoreSectionHeader('More from ${app.info.developer?.name ?? 'this developer'}'),
          StoreShelfRows(apps: app.moreFromDeveloper),
        ],
        if (app.similar.isNotEmpty) ...[
          const StoreSectionHeader('You might also like'),
          StoreShelfRows(apps: app.similar),
        ],
      ],
    );
  }
}

/// Up to four facts in a row, each a number or a short word over a label.
class _FactsStrip extends StatelessWidget {
  const _FactsStrip({required this.facts});
  final List<StoreFact> facts;

  @override
  Widget build(BuildContext context) {
    if (facts.isEmpty) return const SizedBox.shrink();
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          border: Border.symmetric(horizontal: BorderSide(color: zt.border)),
        ),
        child: IntrinsicHeight(
          child: Row(
            children: [
              for (var i = 0; i < facts.length && i < 4; i++) ...[
                if (i > 0) VerticalDivider(width: 1, color: zt.border),
                Expanded(
                  child: Semantics(
                    label: '${facts[i].value} ${facts[i].label}',
                    excludeSemantics: true,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          facts[i].value,
                          textAlign: TextAlign.center,
                          style: storeText(zt, 18, w: FontWeight.w700),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          facts[i].label,
                          textAlign: TextAlign.center,
                          style: storeText(zt, 11, c: zt.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Screenshots extends StatelessWidget {
  const _Screenshots({required this.app});
  final StoreDetail app;

  @override
  Widget build(BuildContext context) {
    const h = 380.0;
    return Padding(
      padding: const EdgeInsets.only(top: 22),
      child: SizedBox(
        height: h,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          itemCount: app.screenshots.length,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (context, i) {
            final s = app.screenshots[i];
            return Semantics(
              button: true,
              label:
                  'Screenshot ${i + 1} of ${app.screenshots.length}, enlarge',
              excludeSemantics: true,
              child: GestureDetector(
                onTap: () => _open(context, i),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: AspectRatio(
                    aspectRatio: s.aspect,
                    child: CachedNetworkImage(
                      imageUrl: s.thumbUrl,
                      fit: BoxFit.cover,
                      fadeInDuration: ZendMotion.quick,
                      placeholder: (_, _) => Container(
                        color: ZendTheme.of(context).bgSecondary,
                      ),
                      errorWidget: (_, _, _) => Container(
                        color: ZendTheme.of(context).bgSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  void _open(BuildContext context, int start) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (_) => _Viewer(shots: app.screenshots, start: start, name: app.card.name),
    );
  }
}

/// A screenshot, large. Swipe for the next one; pinch to zoom; the close button or back ends it.
class _Viewer extends StatefulWidget {
  const _Viewer({required this.shots, required this.start, required this.name});
  final List<StoreShot> shots;
  final int start;
  final String name;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late final _page = PageController(initialPage: widget.start);
  late int _i = widget.start;

  @override
  void dispose() {
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog.fullscreen(
    backgroundColor: Colors.transparent,
    child: Stack(
      children: [
        PageView.builder(
          controller: _page,
          itemCount: widget.shots.length,
          onPageChanged: (i) => setState(() => _i = i),
          itemBuilder: (_, i) => Semantics(
            label: '${widget.name} screenshot ${i + 1} of ${widget.shots.length}',
            image: true,
            child: InteractiveViewer(
              child: Center(
                child: CachedNetworkImage(
                  imageUrl: widget.shots[i].url,
                  fit: BoxFit.contain,
                  placeholder: (_, _) =>
                      const Center(child: CircularProgressIndicator()),
                ),
              ),
            ),
          ),
        ),
        SafeArea(
          child: Align(
            alignment: Alignment.topRight,
            child: IconButton(
              tooltip: 'Close',
              icon: const Icon(PhosphorIconsRegular.x, color: Colors.white),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
        ),
        if (widget.shots.length > 1)
          SafeArea(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  '${_i + 1} of ${widget.shots.length}',
                  style: const TextStyle(
                    fontFamily: 'Geist',
                    color: Colors.white70,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class _About extends StatefulWidget {
  const _About({required this.text});
  final String text;

  @override
  State<_About> createState() => _AboutState();
}

class _AboutState extends State<_About> {
  bool _more = false;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final long = widget.text.length > 220;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StoreSectionHeader('About this app'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Text(
            widget.text,
            maxLines: _more || !long ? null : 5,
            overflow: _more || !long ? TextOverflow.visible : TextOverflow.fade,
            style: storeText(zt, 15).copyWith(height: 1.45),
          ),
        ),
        if (long && !_more)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: TextButton(
              onPressed: () => setState(() => _more = true),
              child: Text(
                'more',
                style: storeText(zt, 14, w: FontWeight.w600, c: zt.accent),
              ),
            ),
          ),
      ],
    );
  }
}

class _WhatsNew extends StatelessWidget {
  const _WhatsNew({required this.item});
  final StoreWhatsNew item;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final meta = [
      if (item.version != null) 'Version ${item.version}',
      if (item.date.isNotEmpty) item.date,
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StoreSectionHeader("What's new"),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (meta.isNotEmpty)
                Text(meta, style: storeText(zt, 12, c: zt.textSecondary)),
              const SizedBox(height: 4),
              Text(item.text, style: storeText(zt, 15)),
            ],
          ),
        ),
      ],
    );
  }
}

/// "What this app can do". Every line is written by Zend on the server from the manifest.
class _SafetyCard extends StatelessWidget {
  const _SafetyCard({required this.safety});
  final StoreSafety safety;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget line(String t, {bool good = false}) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            good ? PhosphorIconsFill.checkCircle : PhosphorIconsRegular.dot,
            size: good ? 18 : 18,
            color: good ? zt.positive : zt.textSecondary,
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(t, style: storeText(zt, 14))),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StoreSectionHeader('What this app can do'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: zt.bgSecondary,
              borderRadius: BorderRadius.circular(ZendRadii.card),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  safety.reviewLabel +
                      (safety.reviewDate != null ? ' · ${safety.reviewDate}' : ''),
                  style: storeText(zt, 13, w: FontWeight.w600),
                ),
                if (safety.money.isNotEmpty)
                  line(safety.money, good: safety.nothingMoves),
                for (final l in safety.lines) line(l),
                if (safety.results != null) line(safety.results!),
                if (safety.bot != null) line(safety.bot!),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _InfoTable extends StatelessWidget {
  const _InfoTable({required this.info});
  final StoreInfo info;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final rows = <(String, String, String?)>[
      if (info.developer != null) ('Developer', info.developer!.name, null),
      if (info.categoryTitle.isNotEmpty) ('Category', info.categoryTitle, null),
      if (info.listedSince != null) ('Listed', info.listedSince!, null),
      if (info.version != null) ('Version', info.version!, null),
      if (info.website != null) ('Website', _host(info.website!), info.website),
      if (info.support != null) ('Support', info.support!, _support(info.support!)),
      if (info.privacy != null) ('Privacy', 'Privacy policy', info.privacy),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StoreSectionHeader('Information'),
        for (final (label, value, link) in rows)
          InkWell(
            onTap: link == null
                ? null
                : () => launchUrl(Uri.parse(link), mode: LaunchMode.externalApplication),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
              child: Row(
                children: [
                  SizedBox(
                    width: 100,
                    child: Text(label, style: storeText(zt, 14, c: zt.textSecondary)),
                  ),
                  Expanded(
                    child: Text(
                      value,
                      textAlign: TextAlign.right,
                      style: storeText(zt, 14, c: link == null ? null : zt.accent),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  static String _host(String url) => Uri.tryParse(url)?.host ?? url;
  static String _support(String v) => v.contains('@') ? 'mailto:$v' : v;
}
