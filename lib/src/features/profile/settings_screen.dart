import 'dart:async';

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_features.dart';
import '../../core/zend_format.dart' show DisplayCurrency;
import '../../core/zend_state.dart';
import '../../design/zend_modal.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_settings.dart';
import '../../design/zend_tokens.dart';
import '../../models/handle_label.dart';
import '../../navigation/zend_routes.dart';
import '../developer/developer_apps_screen.dart';
import '../links/my_links_screen.dart';
import '../providers/providers_screen.dart';
import '../send/offline_pay_screen.dart';
import '../ziro/customer/zendid_card.dart';
import 'bridge_kyc_screen.dart';
import 'connected_apps_screen.dart';
import 'connected_banks_screen.dart';
import 'currency_picker_sheet.dart';
import 'discover_web_screen.dart';
import 'delete_account_screen.dart';
import 'devices_screen.dart';
import 'email_settings_screen.dart';
import 'presence_privacy_sheet.dart';
import 'security_settings_screen.dart';

/// Settings, reached from You (spec §29: "Settings →").
///
/// ZendID sits on top as its own card: it's the one thing here most people come to set up.
/// Everything else is a short list of rows in five groups; anything with more than one
/// control (email, online status, PIN and app lock) opens its own screen or sheet so this
/// page stays one row per thing.
///
/// No "Support"/"Contact support" section here: that's the You tab's own top-level "Help"
/// row (spec §29), and duplicating it would be the redundancy §1.1 warns against.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final model = ZendScope.of(context);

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
                    icon: Icon(PhosphorIconsRegular.caretLeft, color: zt.textPrimary),
                  ),
                  Expanded(
                    child: Text(
                      'Settings',
                      style: TextStyle(
                        fontFamily: 'Geist',
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.96,
                        fontSize: 24,
                        color: zt.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const ZendIdSettingsCard(),

                    ZendSettingsGroup(
                      label: 'Security',
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.shieldCheck,
                          label: 'Security settings',
                          subtitle: model.isZkLoginAccount ? 'App lock, backup and limits' : 'PIN, app lock, backup and limits',
                          onTap: () => pushZendSlide(context, const SecuritySettingsScreen()),
                        ),
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.identificationBadge,
                          label: 'Raise your limits',
                          subtitle: 'Verify your identity to send and cash out more',
                          onTap: () => pushZendSlide(context, const BridgeKycScreen()),
                        ),
                      ],
                    ),

                    ZendSettingsGroup(
                      label: 'Money',
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.coins,
                          label: 'Currency',
                          subtitle: currencyLabel(DisplayCurrency.code),
                          onTap: () => showCurrencyPickerSheet(context),
                        ),
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.arrowsLeftRight,
                          label: 'Providers',
                          subtitle: 'Who handles your bank transfers',
                          onTap: () => pushZendSlide(context, const ProvidersScreen()),
                        ),
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.bank,
                          label: 'Connected banks',
                          subtitle: 'Where your cash outs go',
                          onTap: () => pushZendSlide(context, const ConnectedBanksScreen()),
                        ),
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.link,
                          label: 'My links',
                          subtitle: "Money links you sent and ones you're collecting",
                          onTap: () => pushZendSlide(context, const MyLinksScreen()),
                        ),
                      ],
                    ),

                    ZendSettingsGroup(
                      label: 'Apps & devices',
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.plugsConnected,
                          label: 'Connected apps',
                          subtitle: 'Apps you paid with Zend',
                          onTap: () => pushZendSlide(context, const ConnectedAppsScreen()),
                        ),
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.globe,
                          label: 'Discover on the web',
                          subtitle: 'Browsers you signed in on',
                          onTap: () => pushZendSlide(context, const DiscoverWebScreen()),
                        ),
                        if (developerToolsAvailable(context))
                          ZendSettingsTile(
                            icon: PhosphorIconsRegular.code,
                            label: 'Developer',
                            subtitle: 'Build apps on Zend',
                            onTap: () => pushZendSlide(context, const DeveloperAppsScreen()),
                          ),
                        // The offline test row is decided after a lookup, so it rides with
                        // the last row and brings its own divider (no stray line when it's off).
                        Column(
                          children: [
                            ZendSettingsTile(
                              icon: PhosphorIconsRegular.cpu,
                              label: 'Devices',
                              subtitle: 'Boards that take payments for you',
                              onTap: () => pushZendSlide(context, const DevicesScreen()),
                            ),
                            OfflinePayGate(
                              builder: (context) => Column(
                                children: [
                                  Divider(height: 1, thickness: 1, color: zt.border, indent: 48),
                                  ZendSettingsTile(
                                    icon: PhosphorIconsRegular.airplane,
                                    label: 'Pay without signal (test)',
                                    subtitle: 'Two-phone airplane-mode test',
                                    onTap: () => pushZendSlide(context, const OfflinePayScreen()),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),

                    ZendSettingsGroup(
                      label: 'Privacy',
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.eye,
                          label: 'Who sees my payments',
                          subtitle: 'Default for new payments in the Feed',
                          onTap: () => _pickDefaultVisibility(context),
                        ),
                        const _PresenceRow(),
                        ZendSettingsToggle(
                          icon: PhosphorIconsRegular.bell,
                          label: 'Notify network when I share',
                          value: model.notifyMutualsOnShare,
                          onChanged: (_) => unawaited(model.toggleNotifyMutualsOnShare()),
                        ),
                      ],
                    ),

                    ZendSettingsGroup(
                      label: 'Preferences',
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.envelopeSimple,
                          label: 'Email updates',
                          subtitle: 'Where and when Zend emails you',
                          onTap: () => pushZendSlide(context, const EmailSettingsScreen()),
                        ),
                        ZendSettingsToggle(
                          icon: PhosphorIconsRegular.moon,
                          label: 'Dark mode',
                          // The theme on screen, not the stored flag: when
                          // following the system the flag is false even in dark.
                          value: Theme.of(context).brightness == Brightness.dark,
                          onChanged: model.setDarkMode,
                        ),
                      ],
                    ),

                    // Drop is gated off for launch: see [ZendFeatures.drop].
                    if (ZendFeatures.drop)
                      const ZendSettingsGroup(label: 'Drop', children: [_DropDiscoverabilityTile()]),

                    // Google Play's User Data policy requires an app that offers in-app
                    // account creation to also offer a readily discoverable way to delete
                    // that account. The screen itself carries the confirmation, the balance
                    // check and the disclosure of what has to be retained.
                    ZendSettingsGroup(
                      gap: 32,
                      children: [
                        ZendSettingsTile(
                          icon: PhosphorIconsRegular.trash,
                          label: 'Delete account',
                          subtitle: 'Permanently remove your account',
                          destructive: true,
                          onTap: () => pushZendSlide(context, const DeleteAccountScreen()),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Online status & last seen ─────────────────────────────────────────────────

/// One row showing the current choice; the three options open in a sheet.
class _PresenceRow extends StatefulWidget {
  const _PresenceRow();

  @override
  State<_PresenceRow> createState() => _PresenceRowState();
}

class _PresenceRowState extends State<_PresenceRow> {
  String? _visibility;

  @override
  void initState() {
    super.initState();
    loadPresenceVisibility().then((v) {
      if (mounted) setState(() => _visibility = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final current = _visibility ?? 'everyone';
    return ZendSettingsTile(
      icon: PhosphorIconsRegular.eyeClosed,
      label: 'Online status & last seen',
      subtitle: presenceLabel(current),
      onTap: () async {
        final picked = await showPresencePrivacySheet(context, current);
        if (picked != null && mounted) setState(() => _visibility = picked);
      },
    );
  }
}

// ── Drop Discoverability Tile ─────────────────────────────────────────────────

class _DropDiscoverabilityTile extends StatelessWidget {
  const _DropDiscoverabilityTile();

  @override
  Widget build(BuildContext context) {
    final model = ZendScope.of(context);
    final service = model.dropDiscoverabilityService;

    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final zt = ZendTheme.of(context);
        final isOn = service.isDiscoverable;
        final isLoading = service.isLoading;

        return ClipRRect(
          borderRadius: BorderRadius.circular(ZendRadii.xl),
          child: ColoredBox(
            color: zt.bgSecondary,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 300),
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: isOn
                              ? zt.accentBright
                              : zt.textSecondary.withValues(alpha: 0.35),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Icon(
                        PhosphorIconsRegular.bluetoothConnected,
                        size: 20,
                        color: isOn ? zt.accentBright : zt.textSecondary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Be Discoverable',
                          style: TextStyle(
                            fontFamily: 'Geist',
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: zt.textPrimary,
                          ),
                        ),
                      ),
                      if (isLoading)
                        ZendLoader(
                          size: 20,
                          strokeWidth: 2,
                          color: zt.accentBright,
                        )
                      else
                        Switch.adaptive(
                          value: isOn,
                          onChanged: (_) => service.toggle(),
                          activeThumbColor: zt.accentBright,
                          activeTrackColor: zt.accentBright.withValues(
                            alpha: 0.4,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.only(left: 17),
                    child: Text(
                      isOn
                          ? 'Broadcasting a secure Bluetooth signal. People nearby can send you money via Drop automatically.'
                          : 'Let people nearby send you money via Drop — no need to share your @name.',
                      style: TextStyle(
                        fontFamily: 'Geist',
                        fontSize: 12,
                        color: zt.textSecondary,
                        height: 1.4,
                      ),
                    ),
                  ),
                  if (isOn && service.currentPayload != null) ...[
                    const SizedBox(height: 6),
                    Padding(
                      padding: const EdgeInsets.only(left: 17),
                      child: Row(
                        children: [
                          Icon(
                            PhosphorIconsRegular.record,
                            size: 10,
                            color: zt.accentBright,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Broadcasting as ${handleLabel(service.currentPayload!.zendtag)}',
                            style: ZendTextStyles.tabularNumeric.copyWith(
                              fontSize: 11,
                              color: zt.accentBright,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (!isOn && !isLoading && service.lastError != null) ...[
                    const SizedBox(height: 8),
                    Padding(
                      padding: const EdgeInsets.only(left: 17),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: ZendColors.destructive.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(ZendRadii.md),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              PhosphorIconsRegular.warningCircle,
                              size: 14,
                              color: ZendColors.destructive,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                service.lastError!,
                                style: const TextStyle(
                                  fontFamily: 'Geist',
                                  fontSize: 11,
                                  color: ZendColors.destructive,
                                  height: 1.4,
                                ),
                              ),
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
      },
    );
  }
}

/// Profile-level default for payment visibility (design revamp: make
/// visibility explicit and changeable). Per-payment choice still exists on
/// the send confirm step.
Future<void> _pickDefaultVisibility(BuildContext context) async {
  const options = [
    ('private', 'Only you and them', 'Nobody else sees the payment'),
    (
      'share_activity_amount_hidden',
      'Your network, no amount',
      'Mutuals see who and the note, not how much',
    ),
    ('share_activity_full', 'Your network', 'Mutuals see the whole payment'),
  ];
  final model = ZendScope.read(context);
  final picked = await showZendModalSheet<String>(
    context: context,
    builder: (ctx) {
      final zt = ZendTheme.of(ctx);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Who sees my payments',
                style: ZendTextStyles.title.copyWith(color: zt.textPrimary),
              ),
              const SizedBox(height: 12),
              for (final o in options)
                ListTile(
                  title: Text(o.$2),
                  subtitle: Text(o.$3),
                  onTap: () => Navigator.of(ctx).pop(o.$1),
                ),
            ],
          ),
        ),
      );
    },
  );
  if (picked == null) return;
  await model.walletService.apiClient.updateVisibilitySettings(
    defaultPreset: picked,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Default visibility updated')));
  }
}
