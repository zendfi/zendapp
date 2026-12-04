/// Settings rows: a section label, a rounded group, nav rows and toggle rows.
///
/// One look for every settings-style screen (Settings, ZendID, Security…). These were
/// private copies in several screens; new screens should use these.
library;

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import 'zend_primitives.dart';
import 'zend_tokens.dart';

/// Small caps label above a group. No orange dot: settings screens have a run of these.
class ZendSettingsLabel extends StatelessWidget {
  const ZendSettingsLabel(this.label, {super.key});
  final String label;

  @override
  Widget build(BuildContext context) => ZendKicker(label, dot: false);
}

/// A label (optional) and a rounded card of rows with thin dividers between them.
/// Rows that build to nothing (e.g. a gated `SizedBox.shrink`) should be left out by the
/// caller rather than passed in, so the dividers stay right.
class ZendSettingsGroup extends StatelessWidget {
  const ZendSettingsGroup({super.key, this.label, required this.children, this.gap = 24});
  final String? label;
  final List<Widget> children;

  /// Space above the group (none for the first group on a screen: pass 0).
  final double gap;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: EdgeInsets.only(top: gap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (label != null) ...[ZendSettingsLabel(label!), const SizedBox(height: 8)],
          ClipRRect(
            borderRadius: BorderRadius.circular(ZendRadii.xl),
            child: ColoredBox(
              color: zt.bgSecondary,
              child: Column(
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    children[i],
                    if (i < children.length - 1) Divider(height: 1, thickness: 1, color: zt.border, indent: 48),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A row that opens something. [trailing] replaces the chevron (e.g. a status chip).
class ZendSettingsTile extends StatelessWidget {
  const ZendSettingsTile({
    super.key,
    required this.icon,
    required this.label,
    this.subtitle,
    this.onTap,
    this.trailing,
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final VoidCallback? onTap;
  final Widget? trailing;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final colour = destructive ? zt.destructive : zt.textPrimary;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Icon(icon, size: 20, color: destructive ? zt.destructive : zt.textSecondary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: TextStyle(fontFamily: 'Geist', fontSize: 15, fontWeight: FontWeight.w500, color: colour)),
                    if (subtitle != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Text(subtitle!, style: ZendTextStyles.caption.copyWith(color: zt.textSecondary)),
                      ),
                  ],
                ),
              ),
              if (trailing != null)
                trailing!
              else if (onTap != null)
                Icon(PhosphorIconsRegular.caretRight, size: 16, color: zt.textSecondary),
            ],
          ),
        ),
      ),
    );
  }
}

/// A row with a switch. A null [onChanged] shows the switch disabled.
class ZendSettingsToggle extends StatelessWidget {
  const ZendSettingsToggle({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Icon(icon, size: 20, color: zt.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: TextStyle(fontFamily: 'Geist', fontSize: 15, fontWeight: FontWeight.w500, color: zt.textPrimary)),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(subtitle!, style: TextStyle(fontFamily: 'Geist', fontSize: 13, color: zt.textSecondary)),
                  ),
              ],
            ),
          ),
          Switch.adaptive(
            value: value,
            onChanged: onChanged,
            activeThumbColor: zt.accentBright,
            activeTrackColor: zt.accentBright.withValues(alpha: 0.4),
          ),
        ],
      ),
    );
  }
}

/// A small status pill for a row's trailing slot ("On", "Set up").
class ZendStatusChip extends StatelessWidget {
  const ZendStatusChip(this.text, {super.key, this.highlight = false});
  final String text;

  /// Accent colours, for a call to action ("Set up").
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: highlight ? zt.accent : zt.bgPrimary,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(fontFamily: 'Geist', fontSize: 12, fontWeight: FontWeight.w600, color: highlight ? zt.onAccent : zt.textSecondary),
      ),
    );
  }
}
