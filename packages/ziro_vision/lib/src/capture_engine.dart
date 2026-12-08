/// The capture state machine for platforms whose pixels reach Dart (the web). A step-by-step
/// port of `android/.../CaptureSession.kt`, built on `stub_reference.dart`, so a web till
/// produces the same templates, guide codes and flash payload as the phones.
///
/// Feed it frames with [CaptureEngine.onFrame]; it emits the same event maps the native
/// plugins send on `zend/ziro_vision/events`.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'f16.dart';
import 'palm_gate.dart';
import 'portable_rng.dart';
import 'stub_reference.dart' as ref;

const int kFlashSide = 96;

/// The palm's part of the camera frame at full resolution (same mirroring as the analysis
/// frame). The palm crop is cut from it when present.
class PalmRegion {
  const PalmRegion({required this.rgba, required this.x, required this.y, required this.width, required this.height, required this.fullWidth, required this.fullHeight});
  final Uint8List rgba;
  final int x, y, width, height, fullWidth, fullHeight;
}

/// One analysis frame: RGBA, upright and mirrored (selfie view), as the phones prepare it.
class EngineFrame {
  const EngineFrame({required this.rgba, required this.width, required this.height, required this.tUs, this.landmarks, this.handed = '', this.roi});
  final PalmRegion? roi;

  final Uint8List rgba;
  final int width;
  final int height;

  /// Monotonic microseconds, the same clock as [CaptureEngine.flashShown].
  final int tUs;

  /// 21 × (x, y, z), MediaPipe-normalised to this frame, or null when no hand was found.
  final Float32List? landmarks;

  /// `left`, `right` or empty.
  final String handed;
}

enum _Phase { idle, neutral, flash, done }

class CaptureEngine {
  CaptureEngine({required this.emit, required this.nowMs});

  final void Function(Map<String, Object?>) emit;
  final int Function() nowMs;

  /// The stub's version; [palmVersion] is the model actually in use.
  static const stubVersion = 'palm-0';
  Float32List? _palmMatrix;

  /// A real palm model (the web runs it with onnxruntime-web): takes a CLAHE'd 224×224 crop,
  /// returns a unit 256-D embedding. Null: the stub.
  Future<Float32List> Function(Uint8List claheCrop)? _embedder;
  String _modelVersion = stubVersion;
  String get palmVersion => _modelVersion;

  /// Crops averaged per hand with a real model (the stub always averages 8).
  int _modelCrops = 8;

  /// Set once the model has loaded. Pass null to go back to the stub. [crops]: how many of a
  /// hand's sharpest crops to embed (fewer is faster where the model runs slowly).
  void useModel(Future<Float32List> Function(Uint8List claheCrop)? embedder, String version, {int crops = 8}) {
    _embedder = embedder;
    _modelVersion = embedder == null ? stubVersion : version;
    _modelCrops = crops.clamp(1, needFrames);
  }

  /// Bumped by start and stop, so an embedding that finishes after a stop is dropped.
  int _run = 0;
  bool _embedding = false;

  _Phase _phase = _Phase.idle;
  String _mode = 'pay';
  List<String> _wantHands = ['left', 'right'];
  /// Pay mode reads every hand in [_wantHands] before the flash (a tag check reads both).
  bool _allHands = false;
  int _colours = 0;
  int _colourMs = 120;
  int _deadlineMs = 0;
  bool _samples = false;
  int _claheCrops = 0;
  /// False: no palm details on the phone (no stub or model per frame); crops only.
  bool _embed = true;
  String _camera = 'front';
  /// (sharpness, stub embedding or null, raw crop) per accepted frame.
  final _good = <(double, Float32List?, Uint8List)>[];
  final _goodCrops = <(double, Uint8List)>[];
  final _geometry = <Float64List>[];
  final _palmsDone = <Map<String, Object>>[];
  final _sampleHands = <Map<String, Object?>>[];
  final _neutralCrops = <String>[];
  final _flashFrames = <Map<String, String>>[];
  final _track = <Map<String, String>>[];
  final _shown = <Map<String, Object>>[];
  int _flashStartUs = 0;
  String _lastGuide = '';
  List<(double, double)>? _lastQuad;
  String? _firstLabel;
  /// Held still, palm-side grace, spacing of kept frames (`palm_gate.dart`).
  final _pace = PalmPace();
  /// For each palm's `quality`: MediaPipe's left/right guess and the palm's size (share of the
  /// frame's short side) on the frames kept.
  String _handGuess = '';
  final _keptSize = <double>[];

  /// Frames a hand needs, and the sharpness each needs (Laplacian variance of the enlarged
  /// 224×224 crop; enlarging a ~100 px palm smooths it, so this is low).
  static const needFrames = 8;
  static const minSharpness = 8.0;

  /// Palm width |P5−P17| as a share of the frame's short side; closer palms keep more crease
  /// detail in the 224×224 crop.
  static const minPalmWidth = 0.12;

  bool get active => _phase == _Phase.neutral || _phase == _Phase.flash;

  /// Builds the stub projection (about 260k deviates). Call once before capturing.
  void prepare() => _palmMatrix ??= portableProjectionMatrix(ref.palmStubSeed, ref.palmDims);

  void start(Map<String, Object?> a) {
    prepare();
    _mode = a['mode'] as String? ?? 'pay';
    _wantHands = [for (final h in (a['hands'] as List?) ?? const ['left', 'right']) '$h'];
    _allHands = a['all_hands'] == true;
    _colours = (a['colours'] as List?)?.length ?? 0;
    _colourMs = (a['colour_ms'] as num?)?.toInt() ?? 120;
    _deadlineMs = nowMs() + ((a['timeout_ms'] as num?)?.toInt() ?? 30000);
    _samples = a['samples'] == true;
    _claheCrops = ((a['clahe_crops'] as num?)?.toInt() ?? 0).clamp(0, 8);
    _embed = a['embed'] != false;
    _camera = a['camera'] == 'back' ? 'back' : 'front';
    _run++;
    _embedding = false;
    _reset();
    _pace.resetHand();
    _palmsDone.clear();
    _firstLabel = null;
    _phase = _Phase.neutral;
  }

  void flashShown(int index, int tUs) {
    if (index == -1 && _flashStartUs == 0) _flashStartUs = tUs;
    _shown.add({'index': index, 't_us': '$tUs'});
  }

  void stop() {
    _run++;
    _embedding = false;
    _phase = _Phase.idle;
    _reset();
  }

  void _reset() {
    _good.clear();
    _goodCrops.clear();
    _geometry.clear();
    _sampleHands.clear();
    _neutralCrops.clear();
    _flashFrames.clear();
    _track.clear();
    _shown.clear();
    _flashStartUs = 0;
    _lastGuide = '';
    _lastQuad = null;
  }

  void _guide(String code) {
    if (code != _lastGuide) {
      _lastGuide = code;
      emit({'type': 'guide', 'code': code});
    }
  }

  void onFrame(EngineFrame f) {
    if (!active || _embedding) return;
    if (nowMs() > _deadlineMs) {
      _phase = _Phase.idle;
      emit({'type': 'error', 'code': 'timeout'});
      return;
    }
    final lm = f.landmarks;
    if (lm == null || lm.length != 63) {
      _pace.lost();
      if (_phase == _Phase.neutral) _guide('show_palm');
      if (_phase == _Phase.flash) _flashFrame(f, null, null);
      return;
    }
    final pts = [for (var i = 0; i < 21; i++) (lm[i * 3] * f.width, lm[i * 3 + 1] * f.height)];
    if (_phase == _Phase.neutral) {
      _neutral(f, pts);
    } else {
      _flashFrame(f, pts, lm);
    }
  }

  void _neutral(EngineFrame f, List<(double, double)> pts) {
    if (_wantHands.isEmpty) return;
    final target = _wantHands.first;
    final handed = f.handed;
    final w = f.width, h = f.height;
    if ((_mode == 'enroll' || _allHands) && handed.isNotEmpty && handed == _firstLabel) {
      _guide('other_hand');
      return;
    }
    // Always, so a hand that has just moved has to settle again.
    final steady = _pace.steady(pts, f.tUs);
    final side = math.min(w, h).toDouble();
    final widthPx = _dist(pts[5], pts[17]);
    if (widthPx < minPalmWidth * side) return _guide('move_closer');
    if (widthPx > 0.6 * side) return _guide('move_back');
    final shape = PalmGate.shape(pts, w, h);
    if (shape != null) return _guide(shape);
    // Set-up knows the hand it asked for; paying, MediaPipe's left/right guess (a short nudge).
    final enrol = _mode == 'enroll';
    if (!_pace.palmSide(pts, enrol ? target : handed, f.tUs, enrol: enrol)) return _guide('palm_side');
    if (!steady) return _guide('hold_still');
    if (!_pace.due(f.tUs)) return;
    final quad = ref.palmQuad(pts);
    final r = f.roi;
    final Uint8List? crop;
    if (r != null) {
      // Same quad, in the full-resolution region's pixels.
      final lm = f.landmarks!;
      final full = [for (var i = 0; i < 21; i++) (lm[i * 3] * r.fullWidth - r.x, lm[i * 3 + 1] * r.fullHeight - r.y)];
      crop = ref.warpGray(grayOf(r.rgba, r.width, r.height), r.width, r.height, ref.palmQuad(full), ref.roiSize);
    } else {
      crop = ref.warpGray(grayOf(f.rgba, w, h), w, h, quad, ref.roiSize);
    }
    if (crop == null) return;
    if (meanOf(crop) < 40) return _guide('too_dark');
    if (saturatedFraction(crop) > 0.08) return _guide('too_bright');
    final sharp = laplacianVariance(crop, ref.roiSize, ref.roiSize);
    if (sharp < minSharpness) return _guide('hold_still');
    _guide('ok');
    _pace.keep(f.tUs);
    _handGuess = handed;
    _keptSize.add(widthPx / side);
    _lastQuad = quad;
    // The stub is cheap enough per frame; a real model only runs on the frames kept.
    _good.add((sharp, _embed && _embedder == null ? ref.palmStubEmbedding(crop, _palmMatrix!) : null, crop));
    if (_samples || _claheCrops > 0) _goodCrops.add((sharp, crop));
    _geometry.add(ref.handGeometry(pts));
    if (_mode == 'pay' && _camera == 'front' && _neutralCrops.length < 2) {
      final c = warpRgba(f.rgba, w, h, quad, kFlashSide);
      if (c != null) _neutralCrops.add(base64.encode(c));
    }
    emit({'type': 'progress', 'hand': target, 'good': _good.length, 'need': needFrames});
    if (_good.length < needFrames) return;
    if (_firstLabel == null && handed.isNotEmpty) _firstLabel = handed;
    final ranked = ([..._good]..sort((a, b) => b.$1.compareTo(a.$1))).take(8).toList();
    _good.clear();
    final embed = _embedder;
    if (!_embed) {
      _handDone(target, const []);
      return;
    }
    if (embed == null) {
      _handDone(target, [for (final r in ranked) r.$2!]);
      return;
    }
    // Frames are ignored while the model runs (a few hundred ms in a browser).
    _embedding = true;
    final run = _run;
    () async {
      try {
        final vs = <Float32List>[];
        for (final r in ranked.take(_modelCrops)) {
          vs.add(await embed(ref.clahe(r.$3)));
          if (run != _run) return;
        }
        if (run != _run || _phase != _Phase.neutral) return;
        _embedding = false;
        _handDone(target, vs);
      } catch (_) {
        if (run != _run) return;
        _embedding = false;
        _phase = _Phase.idle;
        emit({'type': 'error', 'code': 'model_failed'});
      }
    }();
  }

  void _handDone(String target, List<Float32List> best) {
    // Labelled by the order the customer was asked for (left, then right).
    final hand = target;
    final done = <String, Object>{'hand': hand, 'embedding': best.isEmpty ? '' : F16.encodeBase64(ref.averageEmbeddings(best))};
    // How good the crops sent are (the sharpest ones): sharpness, light (mean grey, before
    // CLAHE), palm size, and the hand MediaPipe guessed. Numbers only; for the scan log.
    if (_goodCrops.isNotEmpty) {
      final top = ([..._goodCrops]..sort((a, b) => b.$1.compareTo(a.$1))).take(_claheCrops > 0 ? _claheCrops : needFrames).toList();
      final size = _keptSize.isEmpty ? 0.0 : _keptSize.reduce((a, b) => a + b) / _keptSize.length;
      done['quality'] = <String, Object>{
        'sharp': (top.map((c) => c.$1).reduce((a, b) => a + b) / top.length).round(),
        'sharp_min': top.map((c) => c.$1).reduce(math.min).round(),
        'light': (top.map((c) => meanOf(c.$2)).reduce((a, b) => a + b) / top.length).round(),
        'size': (size * 100).round(),
        'hand': _handGuess,
      };
    }
    _keptSize.clear();
    if (_claheCrops > 0) {
      final top = ([..._goodCrops]..sort((a, b) => b.$1.compareTo(a.$1))).take(_claheCrops);
      done['crops'] = [for (final c in top) base64.encode(ref.clahe(c.$2))];
    }
    _palmsDone.add(done);
    if (!_samples) _goodCrops.clear();
    if (_samples) {
      final crops = ([..._goodCrops]..sort((a, b) => b.$1.compareTo(a.$1))).take(8).map((e) => base64.encode(e.$2)).toList();
      _sampleHands.add({'hand': hand, 'crops': crops});
      _goodCrops.clear();
    }
    _wantHands.removeAt(0);
    _pace.resetHand();
    if (_mode == 'enroll') {
      emit({'type': 'hand_done', 'hand': target});
      if (_wantHands.isEmpty) {
        _finish(null);
      } else {
        _lastGuide = '';
      }
      return;
    }
    if (_allHands && _wantHands.isNotEmpty) {
      emit({'type': 'hand_done', 'hand': target});
      _lastGuide = '';
      return;
    }
    // The back camera can't see the screen: no colour flash; the enclave asks for the PIN.
    if (_camera != 'front' || _colours == 0) {
      _finish(null);
      return;
    }
    _phase = _Phase.flash;
    emit({'type': 'ready_for_flash'});
  }

  void _flashFrame(EngineFrame f, List<(double, double)>? pts, Float32List? lm) {
    final quad = pts != null ? ref.palmQuad(pts) : _lastQuad;
    if (quad == null) return;
    _lastQuad = quad;
    final t = f.tUs;
    if (_flashStartUs != 0 && t >= _flashStartUs) {
      final c = warpRgba(f.rgba, f.width, f.height, quad, kFlashSide);
      if (c != null) _flashFrames.add({'t_us': '$t', 'rgb': base64.encode(c)});
      if (lm != null) _track.add({'t_us': '$t', 'points': F16.encodeBase64(lm)});
    }
    final endUs = _flashStartUs + (_colours + 1) * _colourMs * 1000 + 250000;
    if (_flashStartUs != 0 && (t > endUs || _flashFrames.length >= 30)) {
      _finish({
        'neutral': [..._neutralCrops],
        'frames': [..._flashFrames],
        'shown': [..._shown],
        'landmarks': [..._track],
      });
    }
  }

  void _finish(Map<String, Object?>? flash) {
    _phase = _Phase.done;
    final geo = List<double>.filled(24, 0);
    for (final g in _geometry) {
      for (var i = 0; i < 24; i++) {
        geo[i] += g[i] / _geometry.length;
      }
    }
    final ev = <String, Object?>{
      'type': 'captured',
      'model_version': palmVersion,
      'palms': [..._palmsDone],
      'geometry': F16.encodeBase64(geo),
      'face': null,
      'flash': ?flash,
      'samples': ?(_samples ? {'palms': [..._sampleHands], 'face': const <String>[]} : null),
    };
    emit(ev);
    _reset();
  }
}

double _dist((double, double) a, (double, double) b) {
  final dx = a.$1 - b.$1, dy = a.$2 - b.$2;
  return math.sqrt(dx * dx + dy * dy);
}

/// Integer BT.601 luma of an RGBA frame.
Uint8List grayOf(Uint8List rgba, int w, int h) {
  final out = Uint8List(w * h);
  for (var i = 0, p = 0; i < out.length; i++, p += 4) {
    out[i] = ref.luma(rgba[p], rgba[p + 1], rgba[p + 2]);
  }
  return out;
}

/// `ImageMath.warpRgb` from an RGBA frame: the same bilinear warp per channel, RGB out.
Uint8List? warpRgba(Uint8List rgba, int w, int h, List<(double, double)> quad, int size) {
  final hm = ref.homographyToQuad(quad, size);
  if (hm == null) return null;
  final out = Uint8List(size * size * 3);
  int px(int c, int x, int y) => rgba[(y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4 + c];
  for (var v = 0; v < size; v++) {
    for (var u = 0; u < size; u++) {
      final den = hm[6] * u + hm[7] * v + 1.0;
      final x = (hm[0] * u + hm[1] * v + hm[2]) / den;
      final y = (hm[3] * u + hm[4] * v + hm[5]) / den;
      final x0 = x.floor(), y0 = y.floor();
      final fx = x - x0, fy = y - y0;
      for (var c = 0; c < 3; c++) {
        final val = (1 - fy) * ((1 - fx) * px(c, x0, y0) + fx * px(c, x0 + 1, y0)) +
            fy * ((1 - fx) * px(c, x0, y0 + 1) + fx * px(c, x0 + 1, y0 + 1));
        out[(v * size + u) * 3 + c] = (val + 0.5).floor().clamp(0, 255);
      }
    }
  }
  return out;
}

/// Variance of the 4-neighbour Laplacian (`ImageMath.laplacianVariance`).
double laplacianVariance(Uint8List g, int w, int h) {
  var sum = 0.0, sum2 = 0.0;
  var n = 0;
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final c = g[y * w + x];
      final l = g[y * w + x - 1] + g[y * w + x + 1] + g[(y - 1) * w + x] + g[(y + 1) * w + x] - 4 * c;
      sum += l;
      sum2 += l * l;
      n++;
    }
  }
  if (n == 0) return 0;
  final m = sum / n;
  return sum2 / n - m * m;
}

double meanOf(Uint8List g) {
  var s = 0;
  for (final b in g) {
    s += b;
  }
  return s / math.max(1, g.length);
}

double saturatedFraction(Uint8List g) {
  var n = 0;
  for (final b in g) {
    if (b >= 250) n++;
  }
  return n / math.max(1, g.length);
}
