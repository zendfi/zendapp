import 'dart:typed_data';

import 'f16.dart';

/// Which hand a palm template belongs to.
enum Hand {
  left,
  right;

  static Hand? tryParse(Object? v) => switch (v) {
        'left' => Hand.left,
        'right' => Hand.right,
        _ => null,
      };
}

/// Capture mode (contracts.md §6 `startCapture.mode`).
enum CaptureMode { enroll, pay }

/// Which camera reads the palm. Templates are the same from both (frames are mirrored to the
/// selfie view either way). Only the front camera can do the colour flash and read a face,
/// so a pay scan from the back camera always needs the customer's PIN.
enum CameraFacing {
  front,
  back;

  static CameraFacing parse(Object? v) => v == 'back' ? back : front;
}

/// Guide codes (contracts.md §6). [unknown] covers codes added later.
enum GuideCode {
  showPalm('show_palm'),
  moveCloser('move_closer'),
  moveBack('move_back'),
  tooDark('too_dark'),
  tooBright('too_bright'),
  holdStill('hold_still'),
  otherHand('other_hand'),
  // The scanner's quality checks (palm_gate.dart).
  centerPalm('center_palm'),
  openHand('open_hand'),
  flatPalm('flat_palm'),
  palmSide('palm_side'),
  ok('ok'),
  unknown('');

  const GuideCode(this.wire);
  final String wire;

  static GuideCode parse(Object? v) =>
      GuideCode.values.firstWhere((c) => c.wire == v && c != unknown,
          orElse: () => GuideCode.unknown);
}

/// Error codes (contracts.md §6). [unknown] covers codes added later.
enum ErrorCode {
  cameraDenied('camera_denied'),
  cameraFailed('camera_failed'),
  modelFailed('model_failed'),
  timeout('timeout'),
  unknown('');

  const ErrorCode(this.wire);
  final String wire;

  static ErrorCode parse(Object? v) =>
      ErrorCode.values.firstWhere((c) => c.wire == v && c != unknown,
          orElse: () => ErrorCode.unknown);
}

/// One palm template: f16×256 base64, L2-normalised.
class PalmTemplate {
  const PalmTemplate({required this.hand, required this.embedding, this.crops = const [], this.quality = const {}});

  final Hand hand;

  /// f16×256 base64 from the phone's palm model; empty for a capture with `embed: false`.
  final String embedding;

  /// How good the crops are: `sharp` and `sharp_min` (sharpness, Laplacian variance), `light`
  /// (mean grey 0–255), `size` (palm width, % of the frame's short side), `hand` (MediaPipe's
  /// guess, 'left'/'right'/''). Empty from older plugins. Never part of [toJson].
  final Map<String, Object> quality;

  /// With `claheCrops: n`: up to n of this hand's sharpest crops, base64 of 224×224 bytes,
  /// CLAHE'd. Sent sealed to the enclave; never part of [toJson].
  final List<String> crops;

  Float32List decode() => F16.decodeBase64(embedding, expectedLength: 256);

  Map<String, Object?> toJson() => {'hand': hand.name, 'embedding': embedding};
}

class FlashFrame {
  const FlashFrame({required this.tUs, required this.rgb});

  /// Monotonic microseconds, decimal string (contracts.md §2.2).
  final String tUs;

  /// base64 of 96×96×3 RGB bytes, row-major.
  final String rgb;

  Map<String, Object?> toJson() => {'t_us': tUs, 'rgb': rgb};
}

class FlashShown {
  const FlashShown({required this.index, required this.tUs});

  /// Colour index; -1 = neutral white.
  final int index;
  final String tUs;

  Map<String, Object?> toJson() => {'index': index, 't_us': tUs};
}

class LandmarkFrame {
  const LandmarkFrame({required this.tUs, required this.points});

  final String tUs;

  /// base64 f16×63: 21 points × (x, y, z), MediaPipe-normalised.
  final String points;

  Map<String, Object?> toJson() => {'t_us': tUs, 'points': points};
}

/// The `flash` object of the /v1/scan payload (contracts.md §2.2).
class FlashPayload {
  const FlashPayload({
    required this.neutral,
    required this.frames,
    required this.shown,
    required this.landmarks,
  });

  final List<String> neutral;
  final List<FlashFrame> frames;
  final List<FlashShown> shown;
  final List<LandmarkFrame> landmarks;

  Map<String, Object?> toJson() => {
        'neutral': neutral,
        'frames': [for (final f in frames) f.toJson()],
        'shown': [for (final s in shown) s.toJson()],
        'landmarks': [for (final l in landmarks) l.toJson()],
      };

  static FlashPayload fromMap(Map<Object?, Object?> m) => FlashPayload(
        neutral: [for (final n in _list(m['neutral'])) n as String],
        frames: [
          for (final f in _list(m['frames']))
            FlashFrame(
                tUs: _us(_map(f)['t_us']), rgb: _map(f)['rgb'] as String),
        ],
        shown: [
          for (final s in _list(m['shown']))
            FlashShown(
                index: (_map(s)['index'] as num).toInt(),
                tUs: _us(_map(s)['t_us'])),
        ],
        landmarks: [
          for (final l in _list(m['landmarks']))
            LandmarkFrame(
                tUs: _us(_map(l)['t_us']),
                points: _map(l)['points'] as String),
        ],
      );
}

/// The raw crops behind a capture, returned only when `startCapture` was
/// called with `samples: true` (the consented palm study). Each crop is
/// base64 of 224×224 grayscale bytes, row-major, before CLAHE.
class CaptureSamples {
  const CaptureSamples({required this.palms, required this.face});

  /// Up to 8 crops per hand, sharpest first.
  final Map<Hand, List<String>> palms;
  final List<String> face;

  static CaptureSamples fromMap(Map<Object?, Object?> m) {
    final palms = <Hand, List<String>>{};
    for (final p in _list(m['palms'])) {
      final pm = _map(p);
      final hand = Hand.tryParse(pm['hand']);
      if (hand == null) continue;
      palms[hand] = [for (final c in _list(pm['crops'])) c as String];
    }
    return CaptureSamples(palms: palms, face: [for (final f in _list(m['face'])) f as String]);
  }
}

/// Events on `zend/ziro_vision/events`, discriminated by `type`.
sealed class ZiroVisionEvent {
  const ZiroVisionEvent();

  /// Parses one event map. Returns null for unknown `type` values.
  static ZiroVisionEvent? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final m = raw.cast<Object?, Object?>();
    switch (m['type']) {
      case 'guide':
        return GuideEvent(GuideCode.parse(m['code']), rawCode: '${m['code']}');
      case 'ready_for_flash':
        return const ReadyForFlashEvent();
      case 'progress':
        final hand = Hand.tryParse(m['hand']);
        final good = (m['good'] as num?)?.toInt();
        final need = (m['need'] as num?)?.toInt();
        if (hand == null || good == null || need == null || need <= 0) return null;
        return ProgressEvent(hand, good, need);
      case 'hand_done':
        final hand = Hand.tryParse(m['hand']);
        if (hand == null) return null;
        return HandDoneEvent(hand);
      case 'captured':
        return CapturedEvent.fromMap(m);
      case 'error':
        return ErrorEvent(ErrorCode.parse(m['code']), rawCode: '${m['code']}');
      default:
        return null;
    }
  }
}

class GuideEvent extends ZiroVisionEvent {
  const GuideEvent(this.code, {this.rawCode = ''});

  final GuideCode code;
  final String rawCode;

  @override
  String toString() => 'GuideEvent(${code.wire.isEmpty ? rawCode : code.wire})';
}

/// Dart paints neutral white (calls `flashShown(-1)`), then each colour for
/// `colourMs`, calling `flashShown(i)` right after each paint.
class ReadyForFlashEvent extends ZiroVisionEvent {
  const ReadyForFlashEvent();
}

/// A good frame of [hand] was taken: [good] of the [need] needed. Show it as progress.
class ProgressEvent extends ZiroVisionEvent {
  const ProgressEvent(this.hand, this.good, this.need);

  final Hand hand;
  final int good;
  final int need;

  double get fraction => (good / need).clamp(0.0, 1.0);
}

class HandDoneEvent extends ZiroVisionEvent {
  const HandDoneEvent(this.hand);

  final Hand hand;
}

class CapturedEvent extends ZiroVisionEvent {
  const CapturedEvent({
    required this.modelVersion,
    required this.palms,
    required this.geometry,
    required this.face,
    required this.flash,
    this.samples,
  });

  /// Study captures only. Never part of a scan or enroll payload.
  final CaptureSamples? samples;

  final String modelVersion;
  final List<PalmTemplate> palms;

  /// base64 f16×24, not normalised.
  final String geometry;

  /// base64 f16×512 or null.
  final String? face;

  /// Present only in pay mode.
  final FlashPayload? flash;

  static CapturedEvent fromMap(Map<Object?, Object?> m) {
    final palms = <PalmTemplate>[];
    for (final p in _list(m['palms'])) {
      final pm = _map(p);
      final hand = Hand.tryParse(pm['hand']);
      if (hand == null) {
        throw FormatException('bad hand: ${pm['hand']}');
      }
      palms.add(PalmTemplate(
        hand: hand,
        embedding: pm['embedding'] as String? ?? '',
        quality: {
          if (pm['quality'] is Map)
            for (final e in (pm['quality'] as Map).entries)
              if (e.value is num || e.value is String) '${e.key}': e.value as Object,
        },
        crops: [for (final c in _list(pm['crops'])) c as String],
      ));
    }
    final flash = m['flash'];
    final samples = m['samples'];
    return CapturedEvent(
      modelVersion: m['model_version'] as String,
      palms: palms,
      geometry: m['geometry'] as String,
      face: m['face'] as String?,
      flash: flash is Map ? FlashPayload.fromMap(flash.cast()) : null,
      samples: samples is Map ? CaptureSamples.fromMap(samples.cast()) : null,
    );
  }

  /// The template fields of the /v1/scan and /v1/enroll payloads
  /// (contracts.md §2.2): `model_version`, `palms`, `geometry`, `face`, and
  /// `flash` when present. Add `integrity` (scan) or `pin` (enroll).
  Map<String, Object?> toPayloadJson() => {
        'model_version': modelVersion,
        'palms': [for (final p in palms) p.toJson()],
        'geometry': geometry,
        'face': face,
        if (flash != null) 'flash': flash!.toJson(),
      };
}

class ErrorEvent extends ZiroVisionEvent {
  const ErrorEvent(this.code, {this.rawCode = ''});

  final ErrorCode code;
  final String rawCode;

  @override
  String toString() => 'ErrorEvent(${code.wire.isEmpty ? rawCode : code.wire})';
}

List<Object?> _list(Object? v) => v is List ? v : const [];

Map<Object?, Object?> _map(Object? v) =>
    v is Map ? v.cast<Object?, Object?>() : const {};

/// `t_us` values are decimal strings on the wire; ints are accepted too.
String _us(Object? v) => switch (v) {
      String s => s,
      int i => '$i',
      num n => '${n.toInt()}',
      _ => throw FormatException('bad t_us: $v'),
    };
