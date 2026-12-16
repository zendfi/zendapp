import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/zend_state.dart';
import '../../design/zend_avatar.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../services/appkit_service.dart';
import '../deeplink/deep_link_handler.dart';

/// "Sign in to Zend Discover on the web": the page the store sends people to
/// (`app.usezend.app/connect/discover`). The person confirms here, inside Zend,
/// and Zend sends them back to the store with a one-time code. Zend only follows
/// the return address if the server accepts it (design D6), so a made-up link
/// can't send anyone to another site.
Future<void> openDiscoverSignIn(BuildContext context, DeepLinkPayload p) {
  return Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute(builder: (_) => DiscoverSignInScreen(link: p)),
  );
}

class DiscoverSignInScreen extends StatefulWidget {
  const DiscoverSignInScreen({super.key, required this.link});
  final DeepLinkPayload link;

  @override
  State<DiscoverSignInScreen> createState() => _DiscoverSignInScreenState();
}

class _DiscoverSignInScreenState extends State<DiscoverSignInScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _allow() async {
    final svc = AppKitService(ZendScope.of(context).walletService.apiClient);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final to = await svc.authorizeDiscover(
        state: widget.link.discoverState!,
        challenge: widget.link.discoverChallenge!,
        returnTo: widget.link.discoverReturn!,
      );
      // Same tab on the web; the phone's browser in the installed app.
      final ok = await launchUrl(
        Uri.parse(to),
        mode: LaunchMode.externalApplication,
        webOnlyWindowName: '_self',
      );
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _busy = false;
          _error = "Couldn't open your browser. Try again.";
        });
        return;
      }
      // On the phone the person is in their browser now; leave this screen behind.
      if (Navigator.of(context).canPop()) Navigator.of(context).pop();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.errorCode == 'INVALID_REDIRECT' ? e.rawMessage : e.userMessage;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = "That didn't go through. Try again.";
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final model = ZendScope.of(context);
    final name = (model.currentDisplayName ?? '').trim();
    TextStyle s(double size, {FontWeight w = FontWeight.w400, Color? c}) =>
        TextStyle(
          fontFamily: 'Geist',
          fontSize: size,
          fontWeight: w,
          color: c ?? zt.textPrimary,
        );
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: ZendAvatar(
                      radius: 32,
                      photoUrl: model.currentAvatarUrl,
                      initials: model.selfInitial,
                      seed: model.currentUserId,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'Sign in to Zend Discover',
                    textAlign: TextAlign.center,
                    style: s(24, w: FontWeight.w700),
                  ),
                  if (name.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      'as $name',
                      textAlign: TextAlign.center,
                      style: s(15, c: zt.textSecondary),
                    ),
                  ],
                  const SizedBox(height: 18),
                  Text(
                    "Zend Discover wants to see which apps your people use. "
                    "It can't see your money, messages or contacts.",
                    textAlign: TextAlign.center,
                    style: s(15, c: zt.textSecondary),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: s(13, c: zt.textSecondary),
                    ),
                  ],
                  const SizedBox(height: 28),
                  PrimaryButton(
                    label: 'Allow',
                    isLoading: _busy,
                    onPressed: _busy ? null : _allow,
                  ),
                  TextButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    child: Text('Not now', style: s(14, c: zt.textSecondary)),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'You can sign out of Discover on the web any time in Settings.',
                    textAlign: TextAlign.center,
                    style: s(12, c: zt.textSecondary),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
