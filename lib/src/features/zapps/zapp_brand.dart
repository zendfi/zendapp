import 'package:flutter/material.dart';

/// A ZApp's own colour, from `brandColor` in its manifest, with the text colours that read on it.
/// Used to tint the screens Zend draws around the app (welcome, consent, loading) so opening a ZApp
/// feels like opening that app, not a page of Zend.
class ZAppBrand {
  const ZAppBrand._(this.color, this.on);

  /// The app's colour: the screen's background.
  final Color color;

  /// Text, icons and buttons on [color]: white on dark colours, Zend's ink on light ones.
  final Color on;

  Color get onSoft => on.withValues(alpha: 0.72);
  Color get onFaint => on.withValues(alpha: 0.5);

  /// The brand for `#rrggbb`, or null when there isn't one (or it isn't a colour).
  static ZAppBrand? from(String? hex) {
    if (hex == null || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(hex)) return null;
    final color = Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));
    final dark = color.computeLuminance() < 0.42;
    return ZAppBrand._(color, dark ? const Color(0xFFFFFFFF) : const Color(0xFF0F0F0E));
  }
}
