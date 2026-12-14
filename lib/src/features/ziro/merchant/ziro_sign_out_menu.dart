/// The menu that holds "Sign out" in the Ziro merchant app (the Zend app has its own).
library;

import 'package:flutter/material.dart';

class ZiroSignOutMenu extends StatelessWidget {
  const ZiroSignOutMenu({super.key, required this.onSignOut});
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
        tooltip: 'Menu',
        icon: const Icon(Icons.more_vert),
        onSelected: (_) => onSignOut(),
        itemBuilder: (_) => const [PopupMenuItem(value: 'out', child: Text('Sign out'))],
      );
}
