import 'dart:async';

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_state.dart';
import '../../design/zend_tokens.dart';
import '../../models/discover_models.dart';
import '../../navigation/zend_routes.dart';
import '../../services/appkit_service.dart';
import 'discover_category_screen.dart';
import 'discover_widgets.dart';

/// Discover tab: apps Zend has checked and listed, laid out like the web store at
/// discover.usezend.app. Featured, then the apps your people use, what's new, what's popular,
/// each category and any collections. Everything is built by the server; this only draws it.
/// Tapping an app opens its page, where **Get** or **Open** starts the consent flow.
class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen({super.key});
  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  /// The last home we got, kept for the session so coming back to the tab doesn't flash a spinner.
  /// It belongs to one person: on a shared phone, someone else's "your people" must never show.
  static StoreHome? _lastHome;
  static String? _lastHomeUser;

  StoreHome? _home;
  bool _failed = false;

  final _search = TextEditingController();
  Timer? _debounce;
  String _q = '';
  List<StoreCard>? _results;
  bool _searchFailed = false;
  int _searchSeq = 0;

  AppKitService get _svc =>
      AppKitService(ZendScope.of(context).walletService.apiClient);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_lastHomeUser == ZendScope.of(context).currentUserId && _home == null) {
        setState(() => _home = _lastHome);
      }
      _load();
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final user = ZendScope.of(context).currentUserId;
    try {
      final h = await _svc.discoverHome();
      _lastHome = h;
      _lastHomeUser = user;
      if (!mounted) return;
      setState(() {
        _home = h;
        _failed = false;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  void _onSearch(String raw) {
    final q = raw.trim();
    setState(() {
      _q = q;
      if (q.length < 2) {
        _results = null;
        _searchFailed = false;
      }
    });
    _debounce?.cancel();
    if (q.length < 2) return;
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      final seq = ++_searchSeq;
      try {
        final r = await _svc.storeSearch(q);
        // A slower, older answer must not replace a newer one.
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          _results = r;
          _searchFailed = false;
        });
      } catch (_) {
        if (mounted && seq == _searchSeq) setState(() => _searchFailed = true);
      }
    });
  }

  void _clearSearch() {
    _debounce?.cancel();
    _searchSeq++;
    _search.clear();
    setState(() {
      _q = '';
      _results = null;
      _searchFailed = false;
    });
  }

  void _seeAll(String key, String title) => pushZendSlide<void>(
    context,
    DiscoverCategoryScreen(categoryKey: key, title: title),
  );

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Same header rhythm as Chats and People: title, then a search pill, both fixed.
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
              child: SizedBox(
                height: 48,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Semantics(
                    header: true,
                    child: Text(
                      'Discover',
                      style: storeText(zt, 26, w: FontWeight.w700),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: TextField(
                controller: _search,
                textInputAction: TextInputAction.search,
                onChanged: _onSearch,
                style: storeText(zt, 14),
                decoration: InputDecoration(
                  hintText: 'Search apps',
                  hintStyle: storeText(zt, 14, c: zt.textSecondary),
                  prefixIcon: Icon(storeSearchIcon, color: zt.textSecondary, size: 18),
                  suffixIcon: _q.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear search',
                          onPressed: _clearSearch,
                          icon: Icon(
                            PhosphorIconsRegular.xCircle,
                            size: 18,
                            color: zt.textSecondary,
                          ),
                        ),
                  filled: true,
                  fillColor: zt.bgSecondary,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(ZendRadii.pill),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(bottom: 96),
                  children: _q.length >= 2 ? _searchBody() : _homeBody(zt),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _searchBody() {
    final r = _results;
    if (_searchFailed) {
      return [const StoreMessage("Couldn't search just now. Try again.")];
    }
    if (r == null) {
      return const [Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))];
    }
    if (r.isEmpty) {
      return [
        StoreMessage('No apps match "$_q".'),
        ..._categoryChips(_home?.nav ?? const []),
      ];
    }
    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Column(children: [for (final a in r) StoreRow(app: a)]),
      ),
    ];
  }

  List<Widget> _categoryChips(List<StoreNav> nav) {
    if (nav.isEmpty) return const [];
    return [
      SizedBox(
        height: 44,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          itemCount: nav.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, i) => ActionChip(
            label: Text(nav[i].title),
            onPressed: () => _seeAll(nav[i].key, nav[i].title),
          ),
        ),
      ),
    ];
  }

  List<Widget> _homeBody(ZendTheme zt) {
    final h = _home;
    if (h == null) {
      return [
        if (_failed)
          StoreMessage(
            "Couldn't load apps.",
            action: 'Try again',
            onAction: () {
              setState(() => _failed = false);
              _load();
            },
          )
        else
          const StoreSkeleton(),
      ];
    }
    if (h.total == 0) {
      return const [StoreMessage('New apps are on the way. Check back soon.')];
    }
    return [
      if (h.featured.isNotEmpty) ...[
        const SizedBox(height: 8),
        StoreHeroCarousel(heroes: h.featured),
      ],
      if (h.yourPeople.isNotEmpty) ...[
        const StoreSectionHeader('Your people use these'),
        StoreShelfRows(apps: h.yourPeople),
      ],
      if (h.all != null) ...[
        const StoreSectionHeader('All apps'),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(children: [for (final a in h.all!) StoreRow(app: a)]),
        ),
      ] else ...[
        if (h.fresh.isNotEmpty) ...[
          const StoreSectionHeader('New and noteworthy'),
          StoreShelfRows(apps: h.fresh),
        ],
        if (h.popular.isNotEmpty) ...[
          const StoreSectionHeader('Popular this week'),
          StoreShelfRows(apps: h.popular, ranked: true),
        ],
        if (h.nav.isNotEmpty) ...[
          const StoreSectionHeader('Categories'),
          ..._categoryChips(h.nav),
        ],
        for (final s in h.categories) ...[
          StoreSectionHeader(s.title, onSeeAll: () => _seeAll(s.key, s.title)),
          StoreShelfRows(apps: s.apps),
        ],
        for (final c in h.collections) ...[
          StoreSectionHeader(c.title, subtitle: c.subtitle),
          StoreShelfRows(apps: c.apps),
        ],
      ],
      const SizedBox(height: 24),
    ];
  }
}
