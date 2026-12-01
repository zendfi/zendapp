import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ziro_vision/ziro_vision.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const codec = StandardMethodCodec();
  final calls = <String>[];

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(const MethodChannel(ZiroVision.methodChannelName), (c) async {
      calls.add(c.method);
      return null;
    });
    messenger.setMockMessageHandler(ZiroVision.eventChannelName, (_) async => codec.encodeSuccessEnvelope(null));
  });

  Future<void> emit(Map<String, Object?> e) => messenger.handlePlatformMessage(
      ZiroVision.eventChannelName, codec.encodeSuccessEnvelope(e), (_) {});

  test('every ZiroVision still gets events after another one listens', () async {
    final a = ZiroVision(), b = ZiroVision();
    final gotA = <ZiroVisionEvent>[], gotB = <ZiroVisionEvent>[];
    final sa = a.events.listen(gotA.add);
    final sb = b.events.listen(gotB.add);
    await Future<void>.delayed(Duration.zero);
    await emit({'type': 'guide', 'code': 'ok'});
    await Future<void>.delayed(Duration.zero);
    expect(gotA, hasLength(1));
    expect(gotB, hasLength(1));
    await sb.cancel();
    await emit({'type': 'guide', 'code': 'hold_still'});
    await Future<void>.delayed(Duration.zero);
    expect(gotA, hasLength(2));
    await sa.cancel();
  });

  testWidgets('watchdog times out a silent capture, stops it, and is cleared by stop', (tester) async {
    final v = ZiroVision();
    final got = <ZiroVisionEvent>[];
    final s = v.events.listen(got.add);
    await v.startCapture(mode: CaptureMode.pay, timeout: const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 8));
    expect(got, hasLength(1), reason: "$got");
    expect((got.single as ErrorEvent).code, ErrorCode.timeout);
    expect(calls, containsAllInOrder(['startCapture', 'stopCapture']));

    // Late events from the timed-out capture are dropped.
    await tester.runAsync(() async { await emit({'type': 'guide', 'code': 'ok'}); await Future<void>.delayed(const Duration(milliseconds: 20)); });
    expect(got, hasLength(1));

    got.clear();
    await v.startCapture(mode: CaptureMode.pay, timeout: const Duration(seconds: 2));
    await tester.runAsync(() async { await emit({'type': 'guide', 'code': 'ok'}); await Future<void>.delayed(const Duration(milliseconds: 20)); });
    expect(got, hasLength(1), reason: 'a new capture receives events again');
    await v.stopCapture();
    await tester.pump(const Duration(seconds: 10));
    expect(got.whereType<ErrorEvent>(), isEmpty);

    got.clear();
    await v.startCapture(mode: CaptureMode.pay, timeout: const Duration(seconds: 2));
    await tester.runAsync(() async { await emit({'type': 'captured', 'model_version': 'palm-0', 'palms': [], 'geometry': '', 'face': null}); await Future<void>.delayed(const Duration(milliseconds: 20)); });
    await tester.pump(const Duration(seconds: 10));
    expect(got.whereType<ErrorEvent>(), isEmpty, reason: 'captured disarms the watchdog');
    await s.cancel();
  });

  test('malformed event becomes an error, not a stream crash', () async {
    final v = ZiroVision();
    final got = <ZiroVisionEvent>[];
    final s = v.events.listen(got.add);
    await Future<void>.delayed(Duration.zero);
    await emit({'type': 'captured', 'palms': [{'hand': 'nope'}]});
    await Future<void>.delayed(Duration.zero);
    expect((got.single as ErrorEvent).code, ErrorCode.modelFailed);
    await s.cancel();
  });
}
