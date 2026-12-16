import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_state.dart';
import '../../design/zend_tokens.dart';
import '../../models/discover_models.dart';
import '../../services/appkit_service.dart';
import 'discover_widgets.dart';

/// Every app in one category, with a sort control and "Show more" (what "See all" opens).
class DiscoverCategoryScreen extends StatefulWidget {
  const DiscoverCategoryScreen({
    super.key,
    required this.categoryKey,
    required this.title,
  });
  final String categoryKey;
  final String title;

  @override
  State<DiscoverCategoryScreen> createState() => _DiscoverCategoryScreenState();
}

class _DiscoverCategoryScreenState extends State<DiscoverCategoryScreen> {
  static const _sorts = [
    ('popular', 'Popular'),
    ('new', 'New'),
    ('name', 'A to Z'),
  ];

  String _sort = 'popular';
  List<StoreCard>? _apps;
  String? _cursor;
  int _total = 0;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load(replace: true));
  }

  Future<void> _load({required bool replace}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      if (replace) _apps = null;
    });
    try {
      final svc = AppKitService(ZendScope.of(context).walletService.apiClient);
      final page = await svc.storeApps(
        category: widget.categoryKey,
        sort: _sort,
        cursor: replace ? null : _cursor,
      );
      if (!mounted) return;
      setState(() {
        _apps = replace ? page.apps : [...?_apps, ...page.apps];
        _cursor = page.nextCursor;
        _total = page.total;
        _busy = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _failed = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final apps = _apps;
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
        title: Text(widget.title, style: storeText(zt, 22, w: FontWeight.w700)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 96),
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final (key, label) in _sorts)
                ChoiceChip(
                  label: Text(label),
                  selected: _sort == key,
                  onSelected: (_) {
                    if (_sort == key) return;
                    _sort = key;
                    _load(replace: true);
                  },
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (_failed && apps == null)
            StoreMessage(
              "Couldn't load these apps.",
              action: 'Try again',
              onAction: () => _load(replace: true),
            )
          else if (apps == null)
            const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: CircularProgressIndicator()),
            )
          else ...[
            if (apps.isEmpty)
              const StoreMessage('Nothing here yet. Check back soon.')
            else
              for (final a in apps) StoreRow(app: a),
            if (_cursor != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Center(
                  child: _busy
                      ? const CircularProgressIndicator()
                      : TextButton(
                          onPressed: () => _load(replace: false),
                          child: Text(
                            'Show more (${_total - apps.length} left)',
                          ),
                        ),
                ),
              ),
            if (_failed)
              const StoreMessage("Couldn't load more. Try again."),
          ],
        ],
      ),
    );
  }
}
