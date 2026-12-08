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

    test('enroll: both hands, hand_done between, templates match the reference', () {
      final events = <Map<String, Object?>>[];
      var clock = 0;
      final e = CaptureEngine(emit: events.add, nowMs: () => clock);
      e.start({'mode': 'enroll', 'hands': ['left', 'right'], 'samples': true, 'timeout_ms': 60000});
      for (final handed in ['left', 'right']) {
        // Pick whichever geometry faces the camera for this handedness.
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 8; i++) {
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
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 8; i++) {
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
      for (var i = 0; i < 8; i++) {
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
      for (var i = 0; i < 8; i++) {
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
        final lm = facing(hand(right: true), handed) ? hand(right: true) : hand(right: false);
        for (var i = 0; i < 8; i++) {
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
      for (var i = 0; i < 8; i++) {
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
      for (var i = 0; i < 8; i++) {
        clock += 66;
        e.onFrame(EngineFrame(rgba: frame(i), width: w, height: h, tUs: clock * 1000, landmarks: lm, handed: handed));
      }
      expect(embeds, 0);
      final cap = CapturedEvent.fromMap(events.lastWhere((m) => m['type'] == 'captured'));
      expect(cap.palms, hasLength(1));
      expect(cap.palms.single.embedding, isEmpty);
      expect(cap.palms.single.crops, hasLength(2));
      expect(e.active, isFalse);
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
