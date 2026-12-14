/// The palm scanner: the camera preview with a palm-shaped window, drawn corners that say what's
/// happening, a progress trace around the window and a soft sweep while the palm is read.
///
/// One look for every place a palm is read (set-up, the till, paying from your own phone), so a
/// customer learns it once. The camera shows straight away: while the hand finder is still
/// loading the window says "Getting ready" and the customer can already line up their hand, so
/// the wait overlaps with what they'd do anyway.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ziro_vision/ziro_vision.dart' show ZiroVision;

import '../../../design/zend_tokens.dart';

/// What the scanner shows.
enum ZiroScanPhase {
  /// The hand finder is loading; the camera is already on.
  warming,

  /// Waiting for a palm in the window.
  looking,

  /// A palm is there but needs moving (closer, further, light, still, other hand).
  adjust,

  /// Reading: frames are being kept.
  reading,

  /// This palm is done.
  done,
}

/// The phase from the capture's state. [rawCode] is the last guide code from the camera.
ZiroScanPhase ziroScanPhase({required bool ready, String? rawCode, double progress = 0, bool done = false}) {
  if (done) return ZiroScanPhase.done;
  if (!ready) return ZiroScanPhase.warming;
  switch (rawCode) {
    case 'move_closer' || 'move_back' || 'too_dark' || 'too_bright' || 'hold_still' || 'other_hand' ||
        'center_palm' || 'open_hand' || 'flat_palm' || 'palm_side':
      return ZiroScanPhase.adjust;
    case 'ok':
      return ZiroScanPhase.reading;
  }
  return progress > 0 ? ZiroScanPhase.reading : ZiroScanPhase.looking;
}

/// The ZendID colours (chapter 07): pink, amber, cyan, violet.
const _zendIdColours = [Color(0xFFFF3D7F), Color(0xFFFFB020), Color(0xFF22B8D6), Color(0xFF8B5CF6)];
const _amber = Color(0xFFFFB020);

class ZiroScanner extends StatefulWidget {
  const ZiroScanner({
    super.key,
    required this.preview,
    required this.phase,
    this.progress = 0,
    this.topRight,
    this.topLeft,
    this.radius = 24,
  });

  /// Usually a `ZiroPreview`.
  final Widget preview;
  final ZiroScanPhase phase;

  /// 0..1 for the palm being read.
  final double progress;

  /// The camera switch, say.
  final Widget? topRight;

  /// The light button, say.
  final Widget? topLeft;
  final double radius;

  @override
  State<ZiroScanner> createState() => _ZiroScannerState();
}

class _ZiroScannerState extends State<ZiroScanner> with TickerProviderStateMixin {
  late final AnimationController _loop = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
  // Eased progress, so the trace glides between frame counts instead of jumping.
  late final AnimationController _trace = AnimationController(vsync: this, duration: ZendMotion.standard);
  double _from = 0;
  double _to = 0;

  @override
  void initState() {
    super.initState();
    _to = widget.progress;
    _trace.value = 1;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncLoop();
  }

  @override
  void didUpdateWidget(ZiroScanner old) {
    super.didUpdateWidget(old);
    final target = widget.phase == ZiroScanPhase.done ? 1.0 : widget.progress;
    if (target != _to) {
      _from = _current;
      _to = target;
      _trace.forward(from: 0);
    }
    _syncLoop();
  }

  double get _current => _from + (_to - _from) * ZendMotion.ease.transform(_trace.value);

  /// The pulse and sweep only run while there's something to show, and never with reduced motion.
  void _syncLoop() {
    final moving = !ZendMotion.reduced(context) && (widget.phase == ZiroScanPhase.warming || widget.phase == ZiroScanPhase.reading);
    if (moving && !_loop.isAnimating) {
      _loop.repeat();
    } else if (!moving && _loop.isAnimating) {
      _loop.stop();
    }
  }

  @override
  void dispose() {
    _loop.dispose();
    _trace.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = ZendMotion.reduced(context);
    final phase = widget.phase;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: ColoredBox(
        color: Colors.black,
        child: LayoutBuilder(builder: (context, c) {
          final window = _window(Size(c.maxWidth, c.maxHeight));
          return Stack(fit: StackFit.expand, children: [
            widget.preview,
            RepaintBoundary(
              child: AnimatedBuilder(
                animation: Listenable.merge([_loop, _trace]),
                builder: (context, _) => CustomPaint(
                  painter: _ScannerPainter(window: window, phase: phase, progress: _current, t: _loop.value, reduced: reduced),
                ),
              ),
            ),
            // A faint palm to aim at, until one is found.
            Positioned.fromRect(
              rect: window,
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: phase == ZiroScanPhase.warming || phase == ZiroScanPhase.looking ? 1 : 0,
                  duration: ZendMotion.standard,
                  child: Center(
                    child: AnimatedBuilder(
                      animation: _loop,
                      builder: (context, child) => Opacity(
                        opacity: phase == ZiroScanPhase.warming && !reduced ? 0.22 + 0.18 * _wave(_loop.value) : 0.32,
                        child: child,
                      ),
                      child: Icon(PhosphorIconsLight.handPalm, size: window.width * 0.5, color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
            // The tick when a palm is done.
            Positioned.fromRect(
              rect: window,
              child: IgnorePointer(
                child: Center(
                  child: AnimatedScale(
                    scale: phase == ZiroScanPhase.done ? 1 : 0.6,
                    duration: ZendMotion.celebrate,
                    curve: ZendMotion.bounce,
                    child: AnimatedOpacity(
                      opacity: phase == ZiroScanPhase.done ? 1 : 0,
                      duration: ZendMotion.quick,
                      child: Container(
                        width: 72,
                        height: 72,
                        decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
                        child: const Icon(Icons.check_rounded, size: 44, color: Colors.black),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // "Getting ready", under the window, only while loading.
            Positioned(
              left: 0,
              right: 0,
              top: math.min(window.bottom + 12, c.maxHeight - 40),
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: phase == ZiroScanPhase.warming ? 1 : 0,
                  duration: ZendMotion.standard,
                  child: const Center(child: _ReadyBar()),
                ),
              ),
            ),
            if (widget.topRight != null) Positioned(top: 10, right: 10, child: widget.topRight!),
            if (widget.topLeft != null) Positioned(top: 10, left: 10, child: widget.topLeft!),
          ]);
        }),
      ),
    );
  }

  /// A palm-shaped window (a little taller than wide), centred, a bit above the middle. The
  /// camera only reads a palm whose centre is inside it: keep in step with
  /// `PalmGate.window` in ziro_vision (and its Kotlin and Swift copies).
  static Rect _window(Size s) {
    var w = math.min(s.width * 0.72, s.height * 0.58);
    var h = w / 0.8;
    if (h > s.height * 0.72) {
      h = s.height * 0.72;
      w = h * 0.8;
    }
    final cx = s.width / 2, cy = s.height * 0.46;
    return Rect.fromCenter(center: Offset(cx, cy), width: w, height: h);
  }
}

double _wave(double t) => 0.5 - 0.5 * math.cos(t * 2 * math.pi);

/// "Getting ready" with a bar that fills as the palm reader loads ([ZiroVision.loadProgress]),
/// so a first load that takes a while still visibly moves. The bar eases between updates.
class _ReadyBar extends StatelessWidget {
  const _ReadyBar();

  @override
  Widget build(BuildContext context) {
    final reduced = ZendMotion.reduced(context);
    return ValueListenableBuilder<double>(
      valueListenable: ZiroVision.loadProgress,
      builder: (context, value, _) => Container(
        width: 200,
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
        decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(14)),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Semantics(
            liveRegion: true,
            label: 'Getting ready, ${(value * 100).round()} percent',
            child: const ExcludeSemantics(
              child: Text('Getting ready', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500)),
            ),
          ),
          const SizedBox(height: 8),
          TweenAnimationBuilder<double>(
            tween: Tween(end: value),
            duration: reduced ? Duration.zero : const Duration(milliseconds: 300),
            builder: (context, v, _) => ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                value: v,
                minHeight: 4,
                color: Colors.white,
                backgroundColor: Colors.white.withValues(alpha: 0.2),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _ScannerPainter extends CustomPainter {
  _ScannerPainter({required this.window, required this.phase, required this.progress, required this.t, required this.reduced});

  final Rect window;
  final ZiroScanPhase phase;
  final double progress;
  final double t;
  final bool reduced;

  static const _r = 28.0;

  @override
  void paint(Canvas canvas, Size size) {
    final rr = RRect.fromRectAndRadius(window, const Radius.circular(_r));
    final active = phase == ZiroScanPhase.reading || phase == ZiroScanPhase.done;

    // Dim everything outside the window, a little less once a palm is being read.
    final dim = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(rr);
    canvas.drawPath(dim, Paint()..color = Colors.black.withValues(alpha: active ? 0.38 : 0.5));

    final gradient = SweepGradient(colors: [..._zendIdColours, _zendIdColours.first], transform: const GradientRotation(-math.pi / 2))
        .createShader(window);

    // A faint full outline, then the progress trace in the ZendID colours.
    canvas.drawRRect(rr, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = Colors.white.withValues(alpha: 0.22));
    if (progress > 0) {
      final metric = (Path()..addRRect(rr)).computeMetrics().first;
      final part = metric.extractPath(0, metric.length * progress.clamp(0, 1));
      canvas.drawPath(part, Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round
        ..shader = gradient);
    }

    // Corners: white while looking, amber when the palm needs moving, ZendID colours when read.
    final corner = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    switch (phase) {
      case ZiroScanPhase.warming:
        corner.color = Colors.white.withValues(alpha: reduced ? 0.6 : 0.35 + 0.45 * _wave(t));
      case ZiroScanPhase.looking:
        corner.color = Colors.white.withValues(alpha: 0.9);
      case ZiroScanPhase.adjust:
        corner.color = _amber;
      case ZiroScanPhase.reading || ZiroScanPhase.done:
        corner.shader = gradient;
    }
    const len = 30.0;
    final l = window.left, tp = window.top, r = window.right, b = window.bottom;
    final corners = Path()
      ..moveTo(l, tp + len)..lineTo(l, tp + _r)..arcToPoint(Offset(l + _r, tp), radius: const Radius.circular(_r))..lineTo(l + len, tp)
      ..moveTo(r - len, tp)..lineTo(r - _r, tp)..arcToPoint(Offset(r, tp + _r), radius: const Radius.circular(_r))..lineTo(r, tp + len)
      ..moveTo(r, b - len)..lineTo(r, b - _r)..arcToPoint(Offset(r - _r, b), radius: const Radius.circular(_r))..lineTo(r - len, b)
      ..moveTo(l + len, b)..lineTo(l + _r, b)..arcToPoint(Offset(l, b - _r), radius: const Radius.circular(_r))..lineTo(l, b - len);
    canvas.drawPath(corners, corner);

    // A soft band sweeping down the window while the palm is read.
    if (phase == ZiroScanPhase.reading && !reduced) {
      canvas.save();
      canvas.clipRRect(rr);
      final y = window.top + window.height * ZendMotion.ease.transform(t);
      final band = Rect.fromLTRB(window.left, y - 56, window.right, y + 4);
      canvas.drawRect(band, Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white.withValues(alpha: 0), Colors.white.withValues(alpha: 0.16), Colors.white.withValues(alpha: 0.5)],
          stops: const [0, 0.85, 1],
        ).createShader(band));
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ScannerPainter o) =>
      o.window != window || o.phase != phase || o.progress != progress || o.t != t || o.reduced != reduced;
}
