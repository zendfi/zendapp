/// The ZendID card at the top of Settings: what ZendID is and whether it's set up.
library;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../core/zend_features.dart';
import '../../../core/zend_state.dart';
import '../../../design/zend_settings.dart';
import '../../../design/zend_tokens.dart';
import '../../../navigation/zend_routes.dart';
import '../shared/ziro_service_for_model.dart';
import 'zendid_screen.dart';

/// Where someone's ZendID stands, read from palm pay status and the real-person check.
enum ZendIdState { loading, notSetUp, partial, on, paused, unavailable }

class ZendIdSettingsCard extends StatefulWidget {
  const ZendIdSettingsCard({super.key});

  @override
  State<ZendIdSettingsCard> createState() => _ZendIdSettingsCardState();
}

class _ZendIdSettingsCardState extends State<ZendIdSettingsCard> {
  ZendIdState _state = ZendIdState.loading;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final model = ZendScope.read(context);
    try {
      final svc = ziroServiceFor(model);
      final c = await svc.config(refresh: true);
      var human = false;
      if (ZendFeatures.humanBadge) {
        try {
          human = (await model.walletService.apiClient.getHumanVerification())['badge'] == true;
        } catch (_) {}
      }
      ZendIdState s;
      if (!c.enabled) {
        s = human ? ZendIdState.partial : ZendIdState.unavailable;
      } else {
        final me = await svc.api.me();
        // On a phone the hand finder ships in the app (nothing to download), so warm it for
        // people who use ZendID; in a browser it's a download, so only once they open ZendID.
        if (me.isOn && !kIsWeb) svc.vision.prepare(palmModel: false).ignore();
        s = me.isOn
            ? ZendIdState.on
            : me.isPaused
                ? ZendIdState.paused
                : (human ? ZendIdState.partial : ZendIdState.notSetUp);
      }
      if (mounted) setState(() => _state = s);
    } catch (_) {
      if (mounted) setState(() => _state = ZendIdState.notSetUp);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final (String subtitle, String? chip, bool cta) = switch (_state) {
      ZendIdState.on => ('Pay at shops with your palm', 'On', false),
      ZendIdState.paused => ('Paying with your palm is paused', 'Paused', false),
      ZendIdState.partial => ("You're a real person. Add your palms to pay at shops.", 'Finish', true),
      ZendIdState.unavailable => ('Pay at shops with your palm. Coming soon.', null, false),
      ZendIdState.loading || ZendIdState.notSetUp => ("Pay with your palm and show you're a real person", 'Set up', true),
    };
    return ZendSettingsGroup(
      gap: 0,
      children: [
        Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () async {
              await pushZendSlide(context, const ZendIdScreen());
              if (mounted) _load();
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(color: zt.accent, borderRadius: BorderRadius.circular(14)),
                    alignment: Alignment.center,
                    child: Icon(PhosphorIconsRegular.handPalm, size: 24, color: zt.onAccent),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('ZendID', style: TextStyle(fontFamily: 'Geist', fontSize: 17, fontWeight: FontWeight.w700, color: zt.textPrimary)),
                        const SizedBox(height: 2),
                        Text(subtitle, style: ZendTextStyles.caption.copyWith(color: zt.textSecondary)),
                      ],
                    ),
                  ),
                  if (chip != null) ...[const SizedBox(width: 8), ZendStatusChip(chip, highlight: cta)],
                  const SizedBox(width: 4),
                  Icon(PhosphorIconsRegular.caretRight, size: 16, color: zt.textSecondary),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
