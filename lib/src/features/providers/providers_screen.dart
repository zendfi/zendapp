import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import 'provider_sheet.dart';

/// Settings → Providers: who handles bank transfers, and which are switched on.
class ProvidersScreen extends StatefulWidget {
  const ProvidersScreen({super.key, this.initial});

  /// Shown without fetching (previews).
  final List<FiatProvider>? initial;

  @override
  State<ProvidersScreen> createState() => _ProvidersScreenState();
}

class _ProvidersScreenState extends State<ProvidersScreen> {
  late List<FiatProvider>? _providers = widget.initial;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.initial == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
  }

  Future<void> _load() async {
    if (!mounted) return;
    try {
      final providers = await fetchProviders(context);
      if (!mounted) return;
      setState(() {
        _providers = providers;
        _failed = false;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Widget _card(ZendTheme zt, FiatProvider provider) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Material(
      color: zt.bgSecondary,
      borderRadius: BorderRadius.circular(ZendRadii.xl),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () async {
          await showProviderSheet(context, provider);
          await _load();
        },
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: ProviderHeader(provider),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final providers = _providers;

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 20, 0),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      PhosphorIconsRegular.caretLeft,
                      color: zt.textPrimary,
                    ),
                  ),
                  Text(
                    'Providers',
                    style: TextStyle(
                      fontFamily: 'Geist',
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: zt.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: providers == null
                  ? Center(
                      child: _failed
                          ? TextButton(
                              onPressed: _load,
                              child: const Text("Couldn't load. Try again"),
                            )
                          : const ZendLoader(),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 16),
                          child: Text(
                            'Zend never holds your money. Providers convert it '
                            'and move it to and from banks.',
                            style: TextStyle(
                              fontFamily: 'Geist',
                              fontSize: 14,
                              height: 1.4,
                              color: zt.textSecondary,
                            ),
                          ),
                        ),
                        for (final provider in providers) _card(zt, provider),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
