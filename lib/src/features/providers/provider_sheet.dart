import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/zend_state.dart';
import '../../design/zend_modal.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../navigation/zend_routes.dart';
import '../profile/bridge_kyc_screen.dart';
import '../profile/paj_kyc_screen.dart';

/// A company that converts money and pays banks. Zend holds and sends it.
class FiatProvider {
  FiatProvider.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      summary = json['summary'] as String? ?? '',
      currencies = (json['currencies'] as List? ?? const []).cast<String>(),
      youCan = json['you_can'] as String? ?? '',
      providerGets = (json['provider_gets'] as List? ?? const []).cast<String>(),
      zendKeeps = json['zend_keeps'] as String? ?? '',
      limit = json['limit'] as String? ?? '',
      arrives = json['arrives'] as String? ?? '',
      termsUrl = json['terms_url'] as String? ?? '',
      privacyUrl = json['privacy_url'] as String? ?? '',
      supportEmail = json['support_email'] as String? ?? '',
      available = json['available'] as bool? ?? true,
      active = json['active'] as bool? ?? false,
      verified = json['verified'] as bool? ?? false;

  final String id;
  final String name;
  final String summary;
  final List<String> currencies;
  final String youCan;
  final List<String> providerGets;
  final String zendKeeps;
  final String limit;
  final String arrives;
  final String termsUrl;
  final String privacyUrl;
  final String supportEmail;
  final bool available;
  final bool active;
  final bool verified;
}

Future<List<FiatProvider>> fetchProviders(BuildContext context) async {
  final api = ZendScope.read(context).walletService.apiClient;
  return (await api.getProviders()).map(FiatProvider.fromJson).toList();
}

/// True when a transfer in [currency] can go ahead. Otherwise shows the
/// provider's sheet, so it can be switched on without leaving the flow.
///
/// One provider serves each currency today. A second one needs a choice here
/// and on the order request.
Future<bool> ensureProvider(BuildContext context, String currency) async {
  final List<FiatProvider> providers;
  try {
    providers = await fetchProviders(context);
  } catch (_) {
    // The server checks again on every order.
    return true;
  }
  if (!context.mounted) return false;
  final matching = providers
      .where((p) => p.currencies.contains(currency))
      .toList();
  if (matching.isEmpty || matching.any((p) => p.active && p.available)) {
    return true;
  }
  return showProviderSheet(context, matching.first);
}

/// What the provider does and receives. Returns true if it ends up switched on.
Future<bool> showProviderSheet(
  BuildContext context,
  FiatProvider provider,
) async {
  final active = await showZendModalSheet<bool>(
    context: context,
    isScrollControlled: true,
    useRootNavigator: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _ProviderSheet(provider),
  );
  return active ?? false;
}

class _ProviderSheet extends StatefulWidget {
  const _ProviderSheet(this.provider);

  final FiatProvider provider;

  @override
  State<_ProviderSheet> createState() => _ProviderSheetState();
}

class _ProviderSheetState extends State<_ProviderSheet> {
  bool _busy = false;
  String? _error;

  FiatProvider get provider => widget.provider;

  Future<void> _set(bool active) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ZendScope.read(
        context,
      ).walletService.apiClient.setProviderActive(provider.id, active);
      if (mounted) Navigator.of(context).pop(active);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is ApiException ? e.userMessage : "Couldn't save. Try again.";
      });
    }
  }

  Future<void> _verify() async {
    if (provider.id == 'paj') {
      await showPajKycScreen(context);
    } else {
      await pushZendSlide(context, const BridgeKycScreen());
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  Future<void> _open(String url) =>
      launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final muted = TextStyle(
      fontFamily: 'Geist',
      fontSize: 13,
      color: zt.textSecondary,
    );

    Widget fact(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 92, child: Text(label, style: muted)),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 14,
                height: 1.35,
                color: zt.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );

    Widget link(String label, String url) => TextButton(
      onPressed: () => _open(url),
      child: Text(label, style: muted),
    );

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.9,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(ZendRadii.xxl),
        ),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 14, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Center(child: ZendSheetHandle()),
            const SizedBox(height: 20),
            Text(provider.summary, style: muted),
            const SizedBox(height: 2),
            Text(
              provider.name,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 24,
                fontWeight: FontWeight.w700,
                color: zt.textPrimary,
              ),
            ),
            const SizedBox(height: 12),
            fact('You can', provider.youCan),
            fact('${provider.name} gets', provider.providerGets.join('\n')),
            fact('Zend keeps', provider.zendKeeps),
            fact('Limit', provider.limit),
            fact('Arrives', provider.arrives),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                link('Terms', provider.termsUrl),
                link('Privacy', provider.privacyUrl),
                link('Support', 'mailto:${provider.supportEmail}'),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 4),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: muted.copyWith(color: ZendColors.destructive),
              ),
            ],
            const SizedBox(height: 8),
            if (!provider.available)
              const PrimaryButton(
                label: 'Not available right now',
                onPressed: null,
              )
            else if (!provider.active)
              PrimaryButton(
                label: 'Activate ${provider.name}',
                isLoading: _busy,
                onPressed: _busy ? null : () => _set(true),
              )
            else ...[
              if (provider.verified)
                Text('Verified', textAlign: TextAlign.center, style: muted)
              else
                PrimaryButton(
                  label: 'Verify with ${provider.name}',
                  onPressed: _verify,
                ),
              TextButton(
                onPressed: _busy ? null : () => _set(false),
                child: Text(
                  'Turn off',
                  style: muted.copyWith(color: ZendColors.destructive),
                ),
              ),
              Text(
                'Zend stops using ${provider.name} for you. '
                '${provider.name} keeps its own records.',
                textAlign: TextAlign.center,
                style: muted.copyWith(fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
