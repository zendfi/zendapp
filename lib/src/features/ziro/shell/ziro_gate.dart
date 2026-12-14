/// Decides what the Ziro merchant app shows: sign-in, or Ziro itself.
library;

import 'package:flutter/material.dart';

import '../../../design/zend_primitives.dart';
import '../merchant/ziro_home.dart';
import 'ziro_session.dart';
import 'ziro_sign_in_screen.dart';

class ZiroGate extends StatefulWidget {
  const ZiroGate({super.key, required this.session, this.homeBuilder});

  final ZiroSession session;

  /// What to show once signed in. Ziro's own screen unless a test says otherwise.
  final Widget Function(BuildContext context, ZiroSession session, VoidCallback signOut)? homeBuilder;

  @override
  State<ZiroGate> createState() => _ZiroGateState();
}

enum _Stage { starting, signedOut, signedIn }

class _ZiroGateState extends State<ZiroGate> {
  _Stage _stage = _Stage.starting;
  String? _notice;

  /// New each sign-in, so one person's Ziro never carries into the next person's.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    widget.session.onSignedOut = _sessionEnded;
    _start();
  }

  @override
  void dispose() {
    widget.session.onSignedOut = null;
    super.dispose();
  }

  Future<void> _start() async {
    final s = widget.session;
    if (s.returningFromGoogle) {
      try {
        await s.finishRedirect();
        return _signedIn();
      } on ZiroSignInException catch (e) {
        if (mounted) {
          setState(() {
            _notice = e.message;
            _stage = _Stage.signedOut;
          });
        }
        return;
      }
    }
    final stored = await s.restore();
    if (!mounted) return;
    setState(() => _stage = stored ? _Stage.signedIn : _Stage.signedOut);
  }

  void _signedIn() {
    if (!mounted) return;
    setState(() {
      _generation++;
      _notice = null;
      _stage = _Stage.signedIn;
    });
  }

  /// The server ended the session.
  void _sessionEnded() {
    if (!mounted || _stage != _Stage.signedIn) return;
    setState(() {
      _notice = 'You were signed out. Sign in again to carry on.';
      _stage = _Stage.signedOut;
    });
  }

  Future<void> _signOut() async {
    await widget.session.signOut();
    if (!mounted) return;
    setState(() {
      _notice = null;
      _stage = _Stage.signedOut;
    });
  }

  @override
  Widget build(BuildContext context) {
    switch (_stage) {
      case _Stage.starting:
        return const Scaffold(body: Center(child: ZendLoader()));
      case _Stage.signedOut:
        return ZiroSignInScreen(session: widget.session, notice: _notice, onSignedIn: _signedIn);
      case _Stage.signedIn:
        final build = widget.homeBuilder;
        if (build != null) return build(context, widget.session, () => _signOut());
        return ZiroHome(key: ValueKey(_generation), service: widget.session.service, onSignOut: () => _signOut());
    }
  }
}
