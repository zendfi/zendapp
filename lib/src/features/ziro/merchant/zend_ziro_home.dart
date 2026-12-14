/// Ziro inside the Zend app: the built-in `ziro` ZApp. Builds the service from the app's own
/// state, once, and hands it to [ZiroHome].
library;

import 'package:flutter/material.dart';

import '../../../core/zend_state.dart';
import '../shared/ziro_service.dart';
import '../shared/ziro_service_for_model.dart';
import 'ziro_home.dart';

class ZendZiroHome extends StatefulWidget {
  const ZendZiroHome({super.key});

  @override
  State<ZendZiroHome> createState() => _ZendZiroHomeState();
}

class _ZendZiroHomeState extends State<ZendZiroHome> {
  ZiroService? _svc;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _svc ??= ziroServiceFor(ZendScope.of(context));
  }

  @override
  Widget build(BuildContext context) => ZiroHome(service: _svc!);
}
