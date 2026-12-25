import 'package:flutter/material.dart';

import '../../core/zend_state.dart';
import '../../design/zend_motion_widgets.dart' show ZendRise;
import '../../design/zend_tokens.dart';
import '../../models/discover_models.dart';
import '../../services/appkit_service.dart';
import '../links/zlink_sheets.dart' show PendingZlink;
import 'discover_widgets.dart';
import 'zapp_brand.dart';

/// Loads the public listing of the ZApp a signed-out visitor followed a link to, or null when
/// there is no such link, the app isn't listed, or the call fails (the normal welcome then stays).
Future<StoreDetail?> loadPendingZAppPreview(BuildContext context) async {
  final slug = PendingZlink.peek?.zappSlug;
  if (slug == null) return null;
  try {
    return await AppKitService(
      ZendScope.of(context).walletService.apiClient,
    ).publicStoreApp(slug);
  } catch (_) {
    return null;
  }
}

/// What the welcome screen shows instead of Zend's own headline when someone is opening a ZApp:
/// the app's icon, name and one line about it, in the app's colour. Zend is only a small line at
/// the bottom of the screen ("Built on Zend"), so it reads as opening that app (zend-discover R12.3).
class ZAppEntryHero extends StatelessWidget {
  const ZAppEntryHero({super.key, required this.app, required this.brand});
  final StoreDetail app;
  final ZAppBrand? brand;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final fg = brand?.on ?? zt.textPrimary;
    final soft = brand?.onSoft ?? zt.textSecondary;
    final faint = brand?.onFaint ?? zt.textSecondary;
    final c = app.card;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ZendRise(
          child: StoreIcon(name: c.name, url: c.iconUrl, size: 96),
        ),
        const SizedBox(height: 28),
        ZendRise(
          delay: const Duration(milliseconds: 80),
          child: Text(
            c.name,
            style: TextStyle(
              fontFamily: 'Geist',
              fontSize: 44,
              height: 1.0,
              fontWeight: FontWeight.w600,
              letterSpacing: -44 * 0.055,
              color: fg,
            ),
          ),
        ),
        if (c.tagline != null) ...[
          const SizedBox(height: 16),
          ZendRise(
            delay: const Duration(milliseconds: 180),
            child: Text(
              c.tagline!,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 18,
                height: 1.45,
                color: soft,
              ),
            ),
          ),
        ],
        if (c.developer != null) ...[
          const SizedBox(height: 12),
          ZendRise(
            delay: const Duration(milliseconds: 260),
            child: Text(
              'By ${c.developer!.name}',
              style: TextStyle(fontFamily: 'Geist', fontSize: 14, color: faint),
            ),
          ),
        ],
      ],
    );
  }
}

/// "Built on Zend", under the sign-in button in ZApp mode.
class BuiltOnZend extends StatelessWidget {
  const BuiltOnZend({super.key, this.brand});
  final ZAppBrand? brand;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 12),
      child: Text(
        "Built on Zend. It asks before it shares anything.",
        textAlign: TextAlign.center,
        style: TextStyle(
          fontFamily: 'Geist',
          fontSize: 12,
          color: brand?.onFaint ?? zt.textSecondary,
        ),
      ),
    );
  }
}

/// A one-line note for a Discover sign-in link ("Sign in to continue to Zend Discover").
class ZAppWelcomeLine extends StatelessWidget {
  const ZAppWelcomeLine({super.key});

  @override
  Widget build(BuildContext context) {
    if (PendingZlink.peek?.isDiscoverAuth != true) {
      return const SizedBox.shrink();
    }
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Text(
        'Sign in to continue to Zend Discover',
        textAlign: TextAlign.center,
        style: storeText(zt, 17, w: FontWeight.w600),
      ),
    );
  }
}
