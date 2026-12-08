import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ziro_vision/src/capture_engine.dart';
import 'package:ziro_vision/src/portable_rng.dart';
import 'package:ziro_vision/src/stub_reference.dart' as ref;
import 'package:ziro_vision/src/stub_rng_vm.dart' as vm;
import 'package:ziro_vision/ziro_vision.dart';

void main() {
  group('portable SplitMix64 (web) matches the VM reference', () {
    test('raw outputs', () {
      for (final seed in [0, 1, ref.palmStubSeed, ref.faceStubSeed, 0xFFFFFFFF]) {
        final a = vm.SplitMix64(seed);
        final b = PortableSplitMix64(seed);
        for (var i = 0; i < 5000; i++) {
          final x = a.next();
          final y = b.nextBits();
          expect(y.hi, (x >>> 32) & 0xFFFFFFFF, reason: 'seed $seed step $i (hi)');
          expect(y.lo, x & 0xFFFFFFFF, reason: 'seed $seed step $i (lo)');
        }
      }
    });

    test('whole palm-0 projection matrix, bit for bit', () {
      final a = vm.projectionMatrix(ref.palmStubSeed, ref.palmDims);
      final b = portableProjectionMatrix(ref.palmStubSeed, ref.palmDims);
      expect(b.length, a.length);
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) fail('entry $i: ${a[i]} != ${b[i]}');
      }
    });
  });

  group('capture engine (web)', () {
    // A synthetic, textured, well-lit frame and a fake right hand facing the camera.
    const w = 480, h = 640;
    Uint8List frame(int salt) {
      final rgba = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final p = (y * w + x) * 4;
          final v = 60 + ((x * 7 + y * 13 + (x * y) % 29) % 140);
          rgba[p] = v;
          rgba[p + 1] = (v + salt) % 256;
          rgba[p + 2] = v ~/ 2;
          rgba[p + 3] = 255;
        }
      }
      return rgba;
    }

    Float32List hand({required bool right}) {
      // Wrist low in the frame, fingers up; palm width about 0.25 of the short side.
      final pts = List<(double, double)>.filled(21, (0.5, 0.75));
      final s = right ? 1.0 : -1.0;
      pts[0] = (0.5, 0.75);
      for (var f = 0; f < 5; f++) {
        final base = 1 + f * 4;
        final x = 0.5 + s * (-0.12 + f * 0.06);
        for (var j = 0; j < 4; j++) {
          pts[base + j] = (x, 0.55 - j * 0.05);
        }
      }
      final out = Float32List(63);
      for (var i = 0; i < 21; i++) {
        out[i * 3] = pts[i].$1;
        out[i * 3 + 1] = pts[i].$2;
      }
      return out;
    }

    bool facing(Float32List lm, String handed) {
      final p = [for (var i = 0; i < 21; i++) (lm[i * 3] * w, lm[i * 3 + 1] * h)];
      final cross = (p[5].$1 - p[0].$1) * (p[17].$2 - p[0].$2) - (p[5].$2 - p[0].$2) * (p[17].$1 - p[0].$1);
      return handed == 'left' ? cross < 0 : cross > 0;
    }

    // Palms read so far (a hand is read when its 8th frame is kept).
    int full(List<Map<String, Object?>> ev) => ev.where((m) => m['type'] == 'progress' && m['good'] == 8).length;

    test('enroll: both hands, hand_done between, templates match the reference', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'enroll', 'hands': ['left', 'right'], 'samples': true, 'timeout_ms': 60000});
      for (final handed in ['left', 'right']) {
        final need = handed == 'left' ? 1 : 2;
        // Pick whichever geometry faces the camera for this handedness.
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 80 && full(events) < need; i++) {
          clock += 66;
          e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
        }
      }
      final types = events.map((m) => m['type']).toList();
      expect(types.where((t) => t == 'hand_done').length, 2, reason: '$events');
      final cap = events.lastWhere((m) => m['type'] == 'captured');
      final parsed = CapturedEvent.fromMap(cap);
      expect(parsed.modelVersion, 'palm-0');
      expect(parsed.palms.map((p) => p.hand), [Hand.left, Hand.right]);
      expect(parsed.samples!.palms[Hand.left]!.length, 8);
      final v = parsed.palms.first.decode();
      var n = 0.0;
      for (final x in v) {
        n += x * x;
      }
      expect(math.sqrt(n), closeTo(1.0, 1e-2));
      expect(base64.decode(parsed.geometry).length, 48);
    });

    test('enroll with a real model: embeds the kept crops after each hand, reports its version', () async {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      var calls = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.useModel((crop) async {
        calls++;
        expect(crop.length, 224 * 224);
        await Future<void>.delayed(const Duration(milliseconds: 1));
        final v = Float32List(256);
        v[calls % 256] = 1;
        return v;
      }, 'palm-1');
      e.start({'mode': 'enroll', 'hands': ['left', 'right'], 'timeout_ms': 60000});
      for (final handed in ['left', 'right']) {
        final need = handed == 'left' ? 1 : 2;
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 80 && full(events) < need; i++) {
          clock += 66;
          e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
        }
        // Frames arriving while the model runs are ignored.
        e.onFrame(EngineFrame(rgba: frame(99), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
        final want = handed == 'left' ? 1 : 2;
        for (var k = 0; k < 500 && events.where((m) => m['type'] == 'hand_done').length < want; k++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      expect(calls, 16);
      final parsed = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(parsed.modelVersion, 'palm-1');
      expect(parsed.palms.map((p) => p.hand), [Hand.left, Hand.right]);
    });

    test('a capture stopped while the model runs reports nothing', () async {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.useModel((crop) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return Float32List(256)..[0] = 1;
      }, 'palm-1');
      e.start({'mode': 'enroll', 'hands': ['left'], 'timeout_ms': 60000});
      final lm = facing(hand(right: true), 'left') ? hand(right: true) : hand(right: false);
      for (var i = 0; i < 80 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: 'left'));
      }
      e.stop();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(events.where((m) => m['type'] == 'captured' || m['type'] == 'hand_done'), isEmpty);
    });

    test('pay: ready_for_flash, then a flash payload with frames after the neutral', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'hands': ['left', 'right'], 'colours': List.filled(6, '#FF0000'), 'colour_ms': 120, 'timeout_ms': 30000});
      final lm = hand(right: true);
      final handed = facing(lm, 'right') ? 'right' : 'left';
      for (var i = 0; i < 80 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
      }
      expect(events.any((m) => m['type'] == 'ready_for_flash'), isTrue);
      e.flashShown(-1, clock * 1000);
      for (var i = 0; i < 6; i++) {
        e.flashShown(i, (clock + 150 + i * 120) * 1000);
      }
      for (var i = 0; i < 40 && !events.any((m) => m['type'] == 'captured'); i++) {
        clock += 33;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
      }
      final cap = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(cap.flash, isNotNull);
      expect(cap.flash!.neutral.length, 2);
      expect(cap.flash!.frames, isNotEmpty);
      expect(base64.decode(cap.flash!.frames.first.rgb).length, 96 * 96 * 3);
      expect(cap.flash!.shown.length, 7);
      expect(cap.samples, isNull);
    });

    test('pay with all_hands: both palms, hand_done between, then captured', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'hands': ['left', 'right'], 'all_hands': true, 'camera': 'back', 'timeout_ms': 60000});
      for (final handed in ['left', 'right']) {
        final need = handed == 'left' ? 1 : 2;
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 80 && full(events) < need; i++) {
          clock += 66;
          e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
        }
      }
      expect(events.where((m) => m['type'] == 'hand_done').length, 1);
      final parsed = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(parsed.palms.map((p) => p.hand), [Hand.left, Hand.right]);
    });

    test('pay from the back camera: no flash, captured straight away', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'colours': List.filled(6, '#FF0000'), 'timeout_ms': 30000});
      final lm = hand(right: true);
      final handed = facing(lm, 'right') ? 'right' : 'left';
      for (var i = 0; i < 80 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
      }
      expect(events.any((m) => m['type'] == 'ready_for_flash'), isFalse);
      final cap = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(cap.flash, isNull);
      expect(cap.palms, hasLength(1));
      expect(e.active, isFalse);
    });

    test('pay without palm details: no model runs, crops only, an empty embedding', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      var embeds = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      // A real model is loaded, but a capture with embed false must not use it.
      e.useModel((c) async {
        embeds++;
        return Float32List(256);
      }, 'palm-1');
      e.start({'mode': 'pay', 'camera': 'back', 'clahe_crops': 2, 'embed': false, 'timeout_ms': 30000});
      final lm = hand(right: true);
      final handed = facing(lm, 'right') ? 'right' : 'left';
      for (var i = 0; i < 80 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
      }
      expect(embeds, 0);
      final cap = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(cap.palms, hasLength(1));
      expect(cap.palms.single.embedding, isEmpty);
      expect(cap.palms.single.crops, hasLength(2));
      expect(e.active, isFalse);
      // The numbers the scan log gets: sharpness, light, size and the hand guessed.
      final q = cap.palms.single.quality;
      expect(q['sharp'], isA<int>());
      expect(q['sharp_min'] as int, lessThanOrEqualTo(q['sharp'] as int));
      expect(q['light'] as int, inInclusiveRange(40, 255));
      expect(q['size'] as int, inInclusiveRange(12, 60));
      expect(q['hand'], 'right');
    });

    // A copy of a hand's landmarks with each point changed by [move] (x, y in 0..1).
    Float32List edit(Float32List lm, (double, double) Function(int i, double x, double y) move) {
      final out = Float32List.fromList(lm);
      for (var i = 0; i < 21; i++) {
        final (x, y) = move(i, lm[i * 3], lm[i * 3 + 1]);
        out[i * 3] = x;
        out[i * 3 + 1] = y;
      }
      return out;
    }

    List<String> guides(List<Map<String, Object?>> ev) => [for (final m in ev) if (m['type'] == 'guide') m['code'] as String];

    test('reading takes a deliberate moment: held still first, kept frames spread out', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'timeout_ms': 30000});
      final lm = hand(right: true);
      const start = 1000;
      clock = start;
      for (var i = 0; i < 200 && !events.any((m) => m['type'] == 'captured'); i++) {
        clock += 33; // 30 frames a second
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: 'right'));
      }
      expect(events.any((m) => m['type'] == 'captured'), isTrue);
      // 0.3 s to settle, then 8 frames at least 0.15 s apart.
      expect(clock - start, greaterThanOrEqualTo(1300));
      expect(guides(events).first, 'hold_still');
    });

    test('a closed hand is asked to open, and never read', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'timeout_ms': 30000});
      // Fingertips curled back towards the wrist.
      final fist = edit(hand(right: true), (i, x, y) => (i >= 5 && i % 4 == 0) ? (x, 0.6) : (x, y));
      for (var i = 0; i < 80; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: fist, handed: 'right'));
      }
      expect(full(events), 0);
      expect(guides(events), contains('open_hand'));
    });

    test('a palm outside the window is asked to move into it', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'timeout_ms': 30000});
      final aside = edit(hand(right: true), (i, x, y) => (x + 0.3, y));
      for (var i = 0; i < 80; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: aside, handed: 'right'));
      }
      expect(full(events), 0);
      expect(guides(events), contains('center_palm'));
    });

    test('a hand moving through the view is never read', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'timeout_ms': 30000});
      final a = edit(hand(right: true), (i, x, y) => (x - 0.03, y));
      final b = edit(hand(right: true), (i, x, y) => (x + 0.03, y));
      for (var i = 0; i < 80; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: i.isEven ? a : b, handed: 'right'));
      }
      expect(full(events), 0);
      expect(guides(events), ['hold_still']);
    });

    test('set-up: the back of the asked hand is refused, then the check gives way after 6 s', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'enroll', 'hands': ['left'], 'timeout_ms': 60000});
      // Asked for the left palm; this geometry is the left hand's back (no left/right guess).
      final back = facing(hand(right: true), 'left') ? hand(right: false) : hand(right: true);
      for (var i = 0; i < 70; i++) {
        clock += 66; // 4.6 s
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: back, handed: ''));
      }
      expect(full(events), 0);
      expect(guides(events).last, 'palm_side');
      for (var i = 0; i < 120 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: back, handed: ''));
      }
      expect(full(events), 1);
    });

    test('set-up: the palm of the asked hand is read', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'enroll', 'hands': ['left'], 'timeout_ms': 60000});
      final palm = facing(hand(right: true), 'left') ? hand(right: true) : hand(right: false);
      for (var i = 0; i < 80 && full(events) < 1; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: palm, handed: ''));
      }
      expect(full(events), 1);
      expect(guides(events), isNot(contains('palm_side')));
      // About 0.3 s to settle and 7 gaps of at least 0.15 s.
      expect(clock, lessThan(2500));
    });

    test('paying: a hand guessed to show its back gets a short nudge, then is read', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'camera': 'back', 'timeout_ms': 30000});
      final lm = hand(right: true);
      final wrong = facing(lm, 'right') ? 'left' : 'right';
      for (var i = 0; i < 120 && !events.any((m) => m['type'] == 'captured'); i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: wrong));
      }
      expect(guides(events), contains('palm_side'));
      expect(events.any((m) => m['type'] == 'captured'), isTrue);
    });

    test('times out', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'pay', 'timeout_ms': 1000});
      clock = 2000;
      e.onFrame(EngineFrame(rgba: frame(0), width: w, height: h, tUs: 0));
      expect(events.last, {'type': 'error', 'code': 'timeout'});
      expect(e.active, isFalse);
    });

    test('warpRgba matches warpGray on a gray frame', () {
      final rgba = frame(0);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i + 1] = rgba[i];
        rgba[i + 2] = rgba[i];
      }
      final quad = [(100.0, 100.0), (300.0, 110.0), (310.0, 330.0), (90.0, 320.0)];
      final rgb = warpRgba(rgba, w, h, quad, 96)!;
      final gray = Uint8List(w * h);
      for (var i = 0; i < gray.length; i++) {
        gray[i] = rgba[i * 4];
      }
      final g = ref.warpGray(gray, w, h, quad, 96)!;
      for (var i = 0; i < g.length; i++) {
        expect(rgb[i * 3], g[i]);
      }
    });
  });

  test('web device registration and integrity payloads', () {
    expect(const DeviceKeyResult(publicKey: 'pk', web: true).toRegisterJson(), {'device_pk': 'pk', 'platform': 'web'});
    expect(const IntegrityResult().toScanJson(), {'platform': 'web'});
  });
}
