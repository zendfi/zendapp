import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../design/zend_primitives.dart';
import '../../design/zend_settings.dart';
import '../../design/zend_tokens.dart';
import 'provider_sheet.dart';

/// Settings → Providers: who handles bank transfers, and which are switched on.
class ProvidersScreen extends StatefulWidget {
  const ProvidersScreen({super.key});

  @override
  State<ProvidersScreen> createState() => _ProvidersScreenState();
}

class _ProvidersScreenState extends State<ProvidersScreen> {
  List<FiatProvider>? _providers;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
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

  String _status(FiatProvider p) {
    final state = !p.active
        ? 'Not active'
        : p.verified
        ? 'Active and verified'
        : 'Active';
    return '${p.summary} · $state';
  }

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
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                      children: [
                        ZendSettingsGroup(
                          children: [
                            for (final p in providers)
                              ZendSettingsTile(
                                icon: PhosphorIconsRegular.bank,
                                label: p.name,
                                subtitle: _status(p),
                                onTap: () async {
                                  await showProviderSheet(context, p);
                                  await _load();
                                },
                              ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            'Providers convert your money and pay banks. '
                            'Zend holds and sends it.',
                            style: TextStyle(
                              fontFamily: 'Geist',
                              fontSize: 13,
                              color: zt.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
