/// Which camera frames are good enough to read a palm from: the palm is inside the scanner's
/// window, the hand is open, flat and turned palm-side to the camera, and it has been held still
/// for a moment. Kept frames are spread out in time, so reading a palm takes a deliberate
/// second or so instead of the first quarter-second a hand is seen.
///
/// The same rule, with the same numbers, runs in Kotlin (`PalmGate.kt`) and Swift
/// (`PalmGate.swift`); change all three together. Landmarks are MediaPipe's 21 hand points in
/// pixels of the analysis frame, which every platform mirrors to the selfie view.
///
/// The limits are first guesses, to be checked on real phones.
library;

import 'dart:math' as math;

abstract final class PalmGate {
  /// Width / height of the box the scanner draws its window in (portrait, as on every screen
  /// that reads palms). The window below matches `ZiroScanner._window` in the app.
  static const viewAspect = 0.78;

  /// The palm's centre must sit in the middle part of the window, this share of its size.
  static const windowInner = 0.7;

  /// Of the index, middle, ring and little fingers, how many must be straight: fingertip farther
  /// from the wrist than its middle joint, by [fingerReach].
  static const minOpenFingers = 3;
  static const fingerReach = 1.1;

  /// Palm width |P5−P17| over palm length |P0−P9|. A flat palm facing the camera is about 0.8;
  /// turned sideways the width shrinks, tipped towards the camera the length shrinks.
  static const flatMin = 0.45;
  static const flatMax = 1.5;

  /// Faster than this (palm widths a second) is moving, not held.
  static const maxSpeed = 1.0;

  /// Held still this long before frames count; then at most one kept frame per [gapUs].
  static const settleUs = 300000;
  static const gapUs = 150000;

  /// The palm-side check gives way after this long of refusing nothing else, so a phone where it
  /// misreads can't lock anyone out. At set-up the hand asked for is known (left, then right);
  /// paying, either hand is fine and only MediaPipe's left/right guess says which, so it's a
  /// short nudge there.
  static const palmSideGraceEnrolUs = 6000000;
  static const palmSideGracePayUs = 1500000;

  /// Centre of the palm: the wrist and the four finger bases.
  static (double, double) centre(List<(double, double)> p) {
    var x = 0.0, y = 0.0;
    for (final i in const [0, 5, 9, 13, 17]) {
      x += p[i].$1;
      y += p[i].$2;
    }
    return (x / 5, y / 5);
  }

  static double palmWidth(List<(double, double)> p) => _d(p[5], p[17]);

  /// The scanner's window in frame pixels: the frame is shown cover-fitted in a [viewAspect] box,
  /// and the window is the box's palm-shaped area (72% wide, 0.8 width/height, centred at 46%
  /// height).
  static (double, double, double, double) window(int w, int h) {
    double vx = 0, vy = 0, vw = w.toDouble(), vh = h.toDouble();
    if (w / h > viewAspect) {
      vw = h * viewAspect;
      vx = (w - vw) / 2;
    } else {
      vh = w / viewAspect;
      vy = (h - vh) / 2;
    }
    var ww = math.min(vw * 0.72, vh * 0.58);
    var wh = ww / 0.8;
    if (wh > vh * 0.72) {
      wh = vh * 0.72;
      ww = wh * 0.8;
    }
    return (vx + vw / 2, vy + vh * 0.46, ww, wh); // centre x, centre y, width, height
  }

  /// The first shape problem with this hand, as a guide code, or null when it's fine:
  /// `center_palm` (outside the window), `open_hand` (fingers curled), `flat_palm` (turned or
  /// tipped).
  static String? shape(List<(double, double)> p, int w, int h) {
    final (cx, cy) = centre(p);
    final (wx, wy, ww, wh) = window(w, h);
    if ((cx - wx).abs() > ww * windowInner / 2 || (cy - wy).abs() > wh * windowInner / 2) return 'center_palm';
    var open = 0;
    for (final f in const [5, 9, 13, 17]) {
      if (_d(p[0], p[f + 3]) > _d(p[0], p[f + 1]) * fingerReach) open++;
    }
    if (open < minOpenFingers) return 'open_hand';
    final len = _d(p[0], p[9]);
    if (len <= 0) return 'flat_palm';
    final r = palmWidth(p) / len;
    if (r < flatMin || r > flatMax) return 'flat_palm';
    return null;
  }

  /// Whether the palm side of [hand] ('left' or 'right') faces the camera, in a mirrored
  /// (selfie-view) frame. The wrist→index × wrist→little-finger turn flips with the back of the
  /// hand, and with the other hand.
  static bool palmSide(List<(double, double)> p, String hand) {
    final cross = (p[5].$1 - p[0].$1) * (p[17].$2 - p[0].$2) - (p[5].$2 - p[0].$2) * (p[17].$1 - p[0].$1);
    return hand == 'left' ? cross < 0 : cross > 0;
  }

  static double _d((double, double) a, (double, double) b) {
    final dx = a.$1 - b.$1, dy = a.$2 - b.$2;
    return math.sqrt(dx * dx + dy * dy);
  }
}

/// The time-based part: held still, the palm-side grace, the gap between kept frames.
/// One per capture; [resetHand] when a new hand starts.
class PalmPace {
  (double, double)? _last;
  int _lastUs = 0;
  int _steadySinceUs = 0;
  int _keptUs = -1 << 40;
  int? _sideFirstUs;
  bool _sideOff = false;

  void resetHand() {
    _last = null;
    _keptUs = -1 << 40;
    _sideFirstUs = null;
    _sideOff = false;
  }

  /// No hand in this frame: the next one starts settling again.
  void lost() => _last = null;

  /// Records where the palm is; true once it has been held still for [PalmGate.settleUs].
  bool steady(List<(double, double)> p, int tUs) {
    final c = PalmGate.centre(p);
    final width = PalmGate.palmWidth(p);
    final prev = _last;
    final dt = tUs - _lastUs;
    if (prev == null || dt <= 0 || width <= 0) {
      _steadySinceUs = tUs;
    } else {
      final dx = c.$1 - prev.$1, dy = c.$2 - prev.$2;
      final speed = math.sqrt(dx * dx + dy * dy) / width / (dt / 1e6);
      if (speed > PalmGate.maxSpeed) _steadySinceUs = tUs;
    }
    _last = c;
    _lastUs = tUs;
    return tUs - _steadySinceUs >= PalmGate.settleUs;
  }

  /// The palm-side check for [hand] ('' when unknown: passes), with its grace.
  bool palmSide(List<(double, double)> p, String hand, int tUs, {required bool enrol}) {
    if (_sideOff || hand.isEmpty || PalmGate.palmSide(p, hand)) {
      _sideFirstUs = null;
      return true;
    }
    final first = _sideFirstUs ??= tUs;
    if (tUs - first > (enrol ? PalmGate.palmSideGraceEnrolUs : PalmGate.palmSideGracePayUs)) {
      _sideOff = true;
      return true;
    }
    return false;
  }

  /// True when enough time has passed since the last kept frame; [keep] records it.
  bool due(int tUs) => tUs - _keptUs >= PalmGate.gapUs;
  void keep(int tUs) => _keptUs = tUs;
}
