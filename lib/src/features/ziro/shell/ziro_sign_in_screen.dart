/// The Ziro merchant app's front door: one button, Google, the same sign-in as Zend.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../design/zend_primitives.dart';
import '../../../design/zend_tokens.dart';
import 'ziro_session.dart';

class ZiroSignInScreen extends StatefulWidget {
  const ZiroSignInScreen({super.key, required this.session, required this.onSignedIn, this.notice});

  final ZiroSession session;
  final VoidCallback onSignedIn;

  /// Why they're here again ("You were signed out"), shown above the button.
  final String? notice;

  @override
  State<ZiroSignInScreen> createState() => _ZiroSignInScreenState();
}

class _ZiroSignInScreenState extends State<ZiroSignInScreen> {
  bool _busy = false;
  bool _warming = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_warm());
  }

  /// A browser opens Google's window only straight after a tap, so the sign-in is made ready
  /// first. The button shows busy meanwhile, instead of letting a tap through too early.
  Future<void> _warm() async {
    setState(() => _warming = true);
    try {
      await widget.session.warmSignIn();
    } finally {
      if (mounted) setState(() => _warming = false);
    }
  }

  Future<void> _signIn() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.session.signIn();
      if (!mounted) return;
      widget.onSignedIn();
    } on ZiroSignInException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final message = _error ?? widget.notice;
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(flex: 3),
              Text('Ziro', style: TextStyle(color: zt.textPrimary, fontSize: 40, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text(
                'Take payments with a palm scan.',
                style: TextStyle(color: zt.textSecondary, fontSize: 18),
              ),
              const SizedBox(height: 8),
              Text(
                'Ziro uses your Zend account. Money goes straight to your Zend.',
                style: TextStyle(color: zt.textSecondary, fontSize: 15),
              ),
              const Spacer(flex: 4),
              if (message != null) ...[
                Semantics(
                  liveRegion: true,
                  child: Text(
                    message,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _error != null ? zt.destructive : zt.textSecondary, fontSize: 14),
                  ),
                ),
                const SizedBox(height: 14),
              ],
              PrimaryButton(
                label: 'Continue with Google',
                isLoading: _busy || _warming,
                onPressed: _signIn,
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}
