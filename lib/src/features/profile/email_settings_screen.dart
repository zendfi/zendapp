import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_state.dart';
import '../../design/zend_settings.dart';
import '../../design/zend_tokens.dart';
import 'email_change_sheet.dart';

/// Settings → Email updates. Web has no push, so for many people email is how they hear
/// that money arrived.
class EmailSettingsScreen extends StatelessWidget {
  const EmailSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        iconTheme: IconThemeData(color: zt.textPrimary),
        title: Text('Email updates', style: TextStyle(fontFamily: 'Geist', fontWeight: FontWeight.w700, fontSize: 17, color: zt.textPrimary)),
      ),
      body: const SafeArea(
        child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(16, 12, 16, 32), child: EmailSettingsSection()),
      ),
    );
  }
}

/// Where Zend emails updates, and which ones. Web has no push, so for many
/// people this is how they hear that money arrived.
class EmailSettingsSection extends StatefulWidget {
  const EmailSettingsSection({super.key});

  @override
  State<EmailSettingsSection> createState() => _EmailSettingsSectionState();
}

class _EmailSettingsSectionState extends State<EmailSettingsSection> {
  Map<String, dynamic>? _s;
  bool _failed = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final s = await ZendScope.of(context).walletService.apiClient.getEmailSettings();
      if (mounted) setState(() => _s = s);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _update({bool? instant, bool? summary, bool? backup, bool? resubscribe}) async {
    if (_saving) return;
    final before = _s;
    setState(() {
      _saving = true;
      _s = {
        ...?_s,
        'instant': ?instant,
        'summary': ?summary,
        'backup': ?backup,
        if (resubscribe == true) 'unsubscribed': false,
      };
    });
    try {
      final s = await ZendScope.of(context).walletService.apiClient.updateEmailSettings(
        instant: instant,
        summary: summary,
        backup: backup,
        resubscribe: resubscribe,
      );
      if (mounted) setState(() => _s = s);
    } catch (_) {
      if (mounted) {
        setState(() => _s = before);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("That didn't save. Try again.")),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeEmail() async {
    final s = await showEmailChangeSheet(context);
    if (s != null && mounted) {
      setState(() => _s = s);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Saved. Updates will go to your new email.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final s = _s;
    if (s == null) {
      return ZendSettingsGroup(
        gap: 0,
        children: [
          ZendSettingsTile(
            icon: PhosphorIconsRegular.envelopeSimple,
            label: 'Email updates',
            subtitle: _failed ? "Couldn't load. Tap to try again." : 'Loading…',
            onTap: () {
              setState(() => _failed = false);
              _load();
            },
          ),
        ],
      );
    }

    final hasEmail = s['has_email'] == true;
    final unsubscribed = s['unsubscribed'] == true;
    final undeliverable = s['undeliverable'] == true;
    final on = hasEmail && !unsubscribed && !undeliverable;
    String addressLine() {
      if (!hasEmail) return 'Add an email to get updates';
      if (undeliverable) return "Emails to ${s['email_masked']} didn't arrive. Use a different one.";
      return s['email_masked'] as String? ?? '';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (unsubscribed && hasEmail) ...[
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: zt.bgCard,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'You turned off Zend emails',
                    style: TextStyle(fontFamily: 'Geist', fontSize: 14, color: zt.textPrimary),
                  ),
                ),
                TextButton(
                  onPressed: _saving ? null : () => _update(resubscribe: true),
                  child: const Text('Turn back on'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        ZendSettingsGroup(
          gap: 0,
          children: [
            ZendSettingsTile(
              icon: PhosphorIconsRegular.envelopeSimple,
              label: hasEmail ? 'Email' : 'Add email',
              subtitle: addressLine(),
              onTap: _changeEmail,
            ),
            ZendSettingsToggle(
              icon: PhosphorIconsRegular.arrowDownLeft,
              label: 'Money updates',
              subtitle: "When money arrives, a link is collected or someone asks you to pay",
              value: on && s['instant'] != false,
              onChanged: on && !_saving ? (v) => _update(instant: v) : null,
            ),
            ZendSettingsToggle(
              icon: PhosphorIconsRegular.listBullets,
              label: 'Daily summary',
              subtitle: "Messages and reactions you haven't seen, once a day",
              value: on && s['summary'] != false,
              onChanged: on && !_saving ? (v) => _update(summary: v) : null,
            ),
            if (s['has_push'] == true)
              ZendSettingsToggle(
                icon: PhosphorIconsRegular.bellSimple,
                label: 'Email me even when I have the app',
                subtitle: "Only if you haven't opened Zend after a notification",
                value: on && s['backup'] != false,
                onChanged: on && !_saving ? (v) => _update(backup: v) : null,
              ),
          ],
        ),
      ],
    );
  }
}

