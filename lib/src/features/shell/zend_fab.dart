import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../design/zend_tokens.dart';

/// The floating "Zend" action: the app's one verb (spec §4).
///
/// Tap opens Zend (send, request). Press and hold and it grows into a pill with a second
/// choice, **Scan**, so scanning lives one gesture away without a button of its own:
///
/// * Lift your finger without moving and the pill stays open; tap a side.
/// * Or slide onto a side and let go, in one motion.
///
/// Zend sits where the button was, so a hold never lands on Scan by accident. The pill closes
/// itself after a few seconds, and when the button hides.
class ZendFab extends StatefulWidget {
  const ZendFab({
    super.key,
    required this.onZend,
    required this.onScan,
    this.openFor = const Duration(seconds: 4),
  });

  final VoidCallback onZend;
  final VoidCallback onScan;

  /// How long the pill stays open without being used.
  final Duration openFor;

  @override
  State<ZendFab> createState() => _ZendFabState();
}

enum _Pick { scan, zend }

class _ZendFabState extends State<ZendFab> {
  static const _size = 56.0;
  static const _openWidth = 188.0;

  final _pillKey = GlobalKey();
  bool _open = false;
  _Pick? _hover;
  Offset? _holdStart;
  bool _slid = false;
  Timer? _closeTimer;

  @override
  void dispose() {
    _closeTimer?.cancel();
    super.dispose();
  }

  void _expand() {
    HapticFeedback.mediumImpact();
    setState(() {
      _open = true;
      _hover = null;
      _slid = false;
    });
    _armClose();
  }

  void _collapse() {
    _closeTimer?.cancel();
    if (!_open && _hover == null) return;
    setState(() {
      _open = false;
      _hover = null;
      _holdStart = null;
      _slid = false;
    });
  }

  void _armClose() {
    _closeTimer?.cancel();
    _closeTimer = Timer(widget.openFor, _collapse);
  }

  void _choose(_Pick p) {
    _collapse();
    switch (p) {
      case _Pick.scan:
        widget.onScan();
      case _Pick.zend:
        widget.onZend();
    }
  }

  /// Which side of the open pill a global point is over, if any.
  _Pick? _sideAt(Offset global) {
    final box = _pillKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final local = box.globalToLocal(global);
    if (local.dy < 0 || local.dy > box.size.height) return null;
    if (local.dx < 0 || local.dx > box.size.width) return null;
    return local.dx < box.size.width / 2 ? _Pick.scan : _Pick.zend;
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final reduced = ZendMotion.reduced(context);
    final duration = reduced ? Duration.zero : ZendMotion.standard;
    return Semantics(
      container: true,
      button: true,
      label: 'Zend',
      hint: 'Press and hold for scan',
      onTap: _open ? null : widget.onZend,
      onLongPress: _expand,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // Closed: a tap is Zend. Open: each side takes its own tap.
        onTap: _open ? null : widget.onZend,
        onLongPressStart: (d) {
          _holdStart = d.globalPosition;
          _expand();
        },
        onLongPressMoveUpdate: (d) {
          final start = _holdStart;
          if (start == null) return;
          // A small wobble is not a slide.
          if (!_slid && (d.globalPosition - start).distance < 24) return;
          _slid = true;
          final side = _sideAt(d.globalPosition);
          if (side != _hover) {
            if (side != null) HapticFeedback.selectionClick();
            setState(() => _hover = side);
          }
          _armClose();
        },
        onLongPressEnd: (d) {
          final picked = _slid ? _sideAt(d.globalPosition) : null;
          _holdStart = null;
          if (picked != null) {
            _choose(picked);
          } else {
            // Let go without choosing: stay open for a tap.
            setState(() => _hover = null);
            _armClose();
          }
        },
        child: AnimatedContainer(
          key: _pillKey,
          duration: duration,
          curve: ZendMotion.springSnappy,
          width: _open ? _openWidth : _size,
          height: _size,
          decoration: BoxDecoration(
            color: zt.accent,
            borderRadius: BorderRadius.circular(_size / 2),
            boxShadow: const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 12,
                offset: Offset(0, 4),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Closed: the Z mark.
              IgnorePointer(
                child: AnimatedOpacity(
                  duration: duration,
                  opacity: _open ? 0 : 1,
                  child: ColorFiltered(
                    colorFilter: ColorFilter.mode(zt.onAccent, BlendMode.srcIn),
                    child: Image.asset(
                      'assets/icons/zend-icon-navbar.png',
                      width: 26,
                      height: 26,
                      fit: BoxFit.contain,
                    ),
                  ),
                ),
              ),
              // Open: two sides, Scan then Zend.
              if (_open)
                Positioned.fill(
                  child: Row(
                    children: [
                      Expanded(
                        child: _Side(
                          label: 'Scan',
                          icon: PhosphorIconsRegular.scan,
                          lit: _hover == _Pick.scan,
                          onTap: () => _choose(_Pick.scan),
                        ),
                      ),
                      Expanded(
                        child: _Side(
                          label: 'Zend',
                          lit: _hover == _Pick.zend,
                          onTap: () => _choose(_Pick.zend),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Side extends StatelessWidget {
  const _Side({
    required this.label,
    required this.lit,
    required this.onTap,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final bool lit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: ZendMotion.quick,
        // The side under the finger lifts a little, in the page colour at low strength.
        color: lit ? zt.onAccent.withValues(alpha: 0.16) : Colors.transparent,
        alignment: Alignment.center,
        // Scales down while the pill is still opening, so the labels grow with it.
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 18, color: zt.onAccent),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'Geist',
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: zt.onAccent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
