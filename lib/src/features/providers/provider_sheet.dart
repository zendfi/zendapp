import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/zend_state.dart';
import '../../design/zend_country_flag.dart';
import '../../design/zend_modal.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_settings.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../navigation/zend_routes.dart';
import '../profile/bridge_kyc_screen.dart';
import '../profile/paj_kyc_screen.dart';

/// A company that converts money and moves it to and from banks. Zend never
/// holds anyone's money.
class FiatProvider {
  FiatProvider.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      summary = json['summary'] as String? ?? '',
      currencies = (json['currencies'] as List? ?? const []).cast<String>(),
      youCan = json['you_can'] as String? ?? '',
      providerGets = (json['provider_gets'] as List? ?? const [])
          .cast<String>(),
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

/// Flags, name, what it covers and where the user stands with it.
class ProviderHeader extends StatelessWidget {
  const ProviderHeader(this.provider, {super.key, this.offerActivate = true});

  final FiatProvider provider;

  /// Show the "Activate" chip. Off where an activate button is already on screen.
  final bool offerActivate;

  static const _flags = {
    'NGN': ZendCountry.ng,
    'USD': ZendCountry.us,
    'GBP': ZendCountry.gb,
    'EUR': ZendCountry.eu,
  };

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final flags = [for (final c in provider.currencies) ?_flags[c]];
    const size = 32.0;
    const step = 18.0;

    final status = !provider.available
        ? const ZendStatusChip('Unavailable')
        : provider.verified && provider.active
        ? const ZendStatusChip('Verified')
        : provider.active
        ? const ZendStatusChip('Active')
        : const ZendStatusChip('Activate', highlight: true);

    return Row(
      children: [
        if (flags.isNotEmpty) ...[
          SizedBox(
            width: size + step * (flags.length - 1),
            height: size,
            child: Stack(
              children: [
                for (var i = 0; i < flags.length; i++)
                  Positioned(
                    left: step * i,
                    child: ZendCountryFlag(country: flags[i], size: size),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                provider.name,
                style: TextStyle(
                  fontFamily: 'Geist',
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: zt.textPrimary,
                ),
              ),
              Text(
                provider.summary,
                style: ZendTextStyles.caption.copyWith(color: zt.textSecondary),
              ),
            ],
          ),
        ),
        if (provider.active || !provider.available || offerActivate) ...[
          const SizedBox(width: 8),
          status,
        ],
      ],
    );
  }
}

/// One fact in a card. Its icon column lines up with the card's dividers.
class _Fact extends StatelessWidget {
  const _Fact(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          Icon(icon, size: 20, color: zt.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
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
  }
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
        _error = e is ApiException
            ? e.userMessage
            : "Couldn't save. Try again.";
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

    Widget link(String label, String url) => TextButton(
      onPressed: () => _open(url),
      child: Text(label, style: muted),
    );

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.92,
      ),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(ZendRadii.xxl),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 14),
          const Center(child: ZendSheetHandle()),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
            child: ProviderHeader(provider, offerActivate: false),
          ),
          // Details scroll; the header and the action stay put.
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ZendSettingsGroup(
                    gap: 0,
                    children: [
                      _Fact(
                        PhosphorIconsRegular.arrowsLeftRight,
                        provider.youCan,
                      ),
                      _Fact(PhosphorIconsRegular.gauge, provider.limit),
                      _Fact(PhosphorIconsRegular.clock, provider.arrives),
                    ],
                  ),
                  ZendSettingsGroup(
                    label: '${provider.name} gets',
                    gap: 18,
                    children: [
                      for (final (i, item) in provider.providerGets.indexed)
                        _Fact(
                          i == 0
                              ? PhosphorIconsRegular.bank
                              : PhosphorIconsRegular.identificationCard,
                          item,
                        ),
                    ],
                  ),
                  ZendSettingsGroup(
                    label: 'Zend stores',
                    gap: 18,
                    children: [
                      _Fact(PhosphorIconsRegular.database, provider.zendKeeps),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      link('Terms', provider.termsUrl),
                      link('Privacy', provider.privacyUrl),
                      link('Support', 'mailto:${provider.supportEmail}'),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: muted.copyWith(color: ZendColors.destructive),
                    ),
                  ),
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
                  if (!provider.verified)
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
                    '${provider.name} keeps its own records after you turn it off.',
                    textAlign: TextAlign.center,
                    style: muted.copyWith(fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
