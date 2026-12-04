import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/zend_state.dart';
import '../../design/zend_modal.dart';
import '../../design/zend_tokens.dart';

/// Who sees when you're online and when you were last seen in chats.
const presenceOptions = [
  ('everyone', 'Everyone', 'Anyone you chat with'),
  ('contacts', 'Contacts only', "People you've transacted with"),
  ('nobody', 'Nobody', 'Appear offline to everyone'),
];

String presenceLabel(String value) =>
    presenceOptions.firstWhere((o) => o.$1 == value, orElse: () => presenceOptions.first).$2;

Future<String> loadPresenceVisibility() async =>
    (await SharedPreferences.getInstance()).getString('presence_visibility') ?? 'everyone';

/// Shows the choice and saves it. Returns the new value, or null if nothing changed.
Future<String?> showPresencePrivacySheet(BuildContext context, String current) async {
  final model = ZendScope.read(context);
  final picked = await showZendModalSheet<String>(
    context: context,
    builder: (ctx) {
      final zt = ZendTheme.of(ctx);
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Online status & last seen', style: ZendTextStyles.title.copyWith(color: zt.textPrimary)),
              const SizedBox(height: 12),
              for (final o in presenceOptions)
                ListTile(
                  title: Text(o.$2),
                  subtitle: Text(o.$3),
                  trailing: o.$1 == current ? Icon(Icons.check_circle, color: zt.accent) : null,
                  onTap: () => Navigator.of(ctx).pop(o.$1),
                ),
            ],
          ),
        ),
      );
    },
  );
  if (picked == null || picked == current) return null;
  try {
    await model.dmService.updatePresencePrivacy(picked);
    await (await SharedPreferences.getInstance()).setString('presence_visibility', picked);
    return picked;
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("That didn't save. Try again.")));
    }
    return null;
  }
}
