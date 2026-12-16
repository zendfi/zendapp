import 'package:flutter/material.dart';

import '../../core/zend_state.dart';
import '../../design/zend_tokens.dart';
import '../../services/appkit_service.dart';
import '../links/zlink_sheets.dart' show PendingZlink;
import 'discover_widgets.dart';

/// For someone who followed a link to an app and isn't signed in yet: the app's icon and
/// "Sign in to open Owambe Rooms", so they know why they're here (zend-discover R12.3). Uses the
/// public listing, so it works signed out. If the app isn't listed or the call fails, nothing
/// shows and the normal welcome stays as it was. A Discover sign-in link gets its own line.
class ZAppWelcomeLine extends StatefulWidget {
  const ZAppWelcomeLine({super.key});

  @override
  State<ZAppWelcomeLine> createState() => _ZAppWelcomeLineState();
}

class _ZAppWelcomeLineState extends State<ZAppWelcomeLine> {
  String? _name;
  String? _icon;
  String? _text;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final p = PendingZlink.peek;
    if (p == null) return;
    if (p.isDiscoverAuth) {
      setState(() => _text = 'Sign in to continue to Zend Discover');
      return;
    }
    final slug = p.zappSlug;
    if (slug == null) return;
    try {
      final svc = AppKitService(ZendScope.of(context).walletService.apiClient);
      final d = await svc.publicStoreApp(slug);
      if (!mounted) return;
      setState(() {
        _name = d.card.name;
        _icon = d.card.iconUrl;
        _text = 'Sign in to open ${d.card.name}';
      });
    } catch (_) {
      // Not listed, or no connection: the plain welcome is fine.
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = _text;
    if (text == null) return const SizedBox.shrink();
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_name != null) ...[
            StoreIcon(name: _name!, url: _icon, size: 56),
            const SizedBox(height: 10),
          ],
          Text(
            text,
            textAlign: TextAlign.center,
            style: storeText(zt, 17, w: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
