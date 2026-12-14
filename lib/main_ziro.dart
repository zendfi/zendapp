/// Entry point of the Ziro merchant app: the till, the activity list and phone set-up, without the
/// rest of Zend. Same accounts and the same Google sign-in (see `ziro_session.dart`).
///
///   flutter build web --release -t lib/main_ziro.dart
///
/// Served at ziro.usezend.app (`vercel.ziro.json`, `.github/workflows/web-ziro.yml`).
library;

import 'package:flutter/material.dart';

import 'src/features/ziro/shell/ziro_app.dart';
import 'src/features/ziro/shell/ziro_session.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugPrint('FlutterError: ${details.exception}');
  };
  runApp(ZiroApp(session: ZiroLiveSession.create()));
}
