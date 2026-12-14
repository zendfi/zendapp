/// The Ziro merchant app's root: the theme, a column that stays a sensible width on a wide
/// screen (a laptop or tablet till), and the gate.
library;

import 'package:flutter/material.dart';

import '../../../design/zend_theme.dart';
import '../../../design/zend_tokens.dart';
import 'ziro_gate.dart';
import 'ziro_session.dart';

class ZiroApp extends StatelessWidget {
  const ZiroApp({super.key, required this.session});

  final ZiroSession session;

  /// Wide enough for the till's keypad and the scanner window, no wider.
  static const double maxWidth = 560;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Ziro',
      theme: buildZendTheme(),
      darkTheme: buildZendDarkTheme(),
      themeMode: ThemeMode.system,
      builder: (context, child) => ColoredBox(
        color: ZendTheme.of(context).bgPrimary,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: maxWidth),
            child: child,
          ),
        ),
      ),
      home: ZiroGate(session: session),
    );
  }
}
