/// The web side of `ziro_vision` (app.usezend.app). Camera, hand landmarks and the browser
/// device key come from `web/ziro/ziro_vision_web.mjs`; the palm math runs in
/// [CaptureEngine]. Web tills can't prove their camera is genuine, so the enclave asks for
/// the PIN on every payment they take.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'capture_engine.dart';

const _module = 'ziro/ziro_vision_web.mjs';
const _viewType = 'zend-ziro-preview';

extension type _Shim(JSObject _) implements JSObject {
  external JSPromise<JSBoolean> prepare();
  external JSPromise<JSString?> prepareEmbedder();
  external JSPromise<JSFloat32Array> embed(JSUint8Array crop);
  external web.HTMLVideoElement videoElement();
  external JSPromise<_Size> openCamera(JSString facing);
  external void closeCamera();
  external JSPromise<JSBoolean> setTorch(JSBoolean on);
  external JSNumber nowUs();
  external _Grab? grab();
  external JSPromise<JSUint8Array> deviceKeyCreate(JSString alias);
  external JSPromise<JSUint8Array> deviceKeySign(JSString alias, JSUint8Array data);
  external JSString deviceModel();
  external JSPromise<JSString?> deviceRecordGet(JSString alias);
  external JSPromise<JSAny?> deviceRecordPut(JSString alias, JSString value);
  external JSPromise<JSAny?> deviceRecordDelete(JSString alias);
}

extension type _Size(JSObject _) implements JSObject {
  external JSNumber get width;
  external JSNumber get height;
  external JSString get facing;
  external JSBoolean? get torch;
}

extension type _Grab(JSObject _) implements JSObject {
  external JSUint8ClampedArray get rgba;
  external JSNumber get w;
  external JSNumber get h;
  external JSNumber get tUs;
  external JSFloat32Array? get landmarks;
  external JSString get handed;
  external _Roi? get roi;
}

extension type _Roi(JSObject _) implements JSObject {
  external JSUint8ClampedArray get rgba;
  external JSNumber get x;
  external JSNumber get y;
  external JSNumber get w;
  external JSNumber get h;
  external JSNumber get fullW;
  external JSNumber get fullH;
}

class ZiroWebBackend {
  ZiroWebBackend() {
    _engine = CaptureEngine(emit: _events.add, nowMs: () => DateTime.now().millisecondsSinceEpoch);
  }

  final _events = StreamController<Map<String, Object?>>.broadcast();
  late final CaptureEngine _engine;
  _Shim? _shim;
  Timer? _loop;
  bool _busy = false;
  static bool _viewRegistered = false;

  Stream<Map<String, Object?>> get events => _events.stream;

  Future<_Shim> _load() async {
    final s = _shim;
    if (s != null) return s;
    final base = Uri.base.resolve(_module).toString();
    final m = await importModule(base.toJS).toDart;
    return _shim = _Shim(m);
  }

  PlatformException _err(Object e, String fallback) {
    final msg = '$e';
    final code = msg.contains('camera_denied') ? 'camera_denied' : (msg.contains('camera_failed') ? 'camera_failed' : fallback);
    return PlatformException(code: code, message: msg);
  }

  /// [palmModel] false: only the hand finder (about 23 MB less to fetch than with the palm
  /// model), for captures with `embed: false`.
  Future<Map<String, Object?>> prepare({bool palmModel = true}) async {
    try {
      // First-load step times (ms); later calls find everything loaded and add nothing.
      var sw = Stopwatch()..start();
      final s = await _load();
      _timings.putIfAbsent('module_ms', () => sw.elapsedMilliseconds);
      sw = Stopwatch()..start();
      await s.prepare().toDart;
      _timings.putIfAbsent('hands_ms', () => sw.elapsedMilliseconds);
      _engine.prepare();
      if (!palmModel) return {'model_version': _engine.palmVersion, 'face_model_version': null, 'timings_ms': {..._timings}};
      // The real palm model if it's deployed; otherwise the stub. A model that fails its
      // hash check throws (model_failed) rather than quietly falling back.
      sw = Stopwatch()..start();
      final version = (await s.prepareEmbedder().toDart)?.toDart;
      _timings.putIfAbsent('palm_ms', () => sw.elapsedMilliseconds);
      if (version != null) {
        // About 0.5–2 s a crop in a browser, so the 3 sharpest per hand (phones use 8).
        _engine.useModel((crop) async => (await s.embed(crop.toJS).toDart).toDart, version, crops: 3);
      }
      return {'model_version': _engine.palmVersion, 'face_model_version': null, 'timings_ms': {..._timings}};
    } catch (e) {
      throw _err(e, 'model_failed');
    }
  }

  String _facing = 'front';
  final _timings = <String, int>{};

  Future<Map<String, Object?>> openPreview(String facing) async {
    try {
      final s = await _load();
      final size = await s.openCamera(facing.toJS).toDart;
      _facing = size.facing.toDart;
      if (!_viewRegistered) {
        ui_web.platformViewRegistry.registerViewFactory(_viewType, (int _) => s.videoElement());
        _viewRegistered = true;
      }
      return {
        'texture_id': -1,
        'width': size.width.toDartInt,
        'height': size.height.toDartInt,
        'quarter_turns': 0,
        'mirror': false,
        'facing': _facing,
        'torch': size.torch?.toDart ?? false,
      };
    } catch (e) {
      throw _err(e, 'camera_failed');
    }
  }

  Future<bool> setTorch(bool on) async {
    try {
      return (await (await _load()).setTorch(on.toJS).toDart).toDart;
    } catch (_) {
      return false;
    }
  }

  Future<void> closePreview() async {
    if (_engine.active) return; // a running capture keeps the camera on
    _shim?.closeCamera();
  }

  Future<void> startCapture(Map<String, Object?> args) async {
    final _Shim s;
    final _Size size;
    try {
      s = await _load();
      await prepare(palmModel: args['embed'] != false);
      size = await s.openCamera(((args['camera'] as String?) ?? _facing).toJS).toDart;
    } catch (e) {
      throw _err(e, 'camera_failed');
    }
    _facing = size.facing.toDart;
    // The engine must know the camera really open (no flash or face from the back camera).
    _engine.start({...args, 'camera': _facing});
    _loop?.cancel();
    // About 15 analysed frames a second; frames that arrive while one is in flight are skipped.
    _loop = Timer.periodic(const Duration(milliseconds: 66), (_) => _tick());
  }

  void _tick() {
    if (!_engine.active) {
      _loop?.cancel();
      _loop = null;
      return;
    }
    if (_busy) return;
    _busy = true;
    try {
      final g = _shim?.grab();
      if (g == null) return;
      final rgba = g.rgba.toDart;
      final r = g.roi;
      final roiBytes = r?.rgba.toDart;
      _engine.onFrame(EngineFrame(
        rgba: Uint8List.view(rgba.buffer, rgba.offsetInBytes, rgba.lengthInBytes),
        width: g.w.toDartInt,
        height: g.h.toDartInt,
        tUs: g.tUs.toDartInt,
        landmarks: g.landmarks?.toDart,
        handed: g.handed.toDart,
        roi: (r == null || roiBytes == null)
            ? null
            : PalmRegion(
                rgba: Uint8List.view(roiBytes.buffer, roiBytes.offsetInBytes, roiBytes.lengthInBytes),
                x: r.x.toDartInt,
                y: r.y.toDartInt,
                width: r.w.toDartInt,
                height: r.h.toDartInt,
                fullWidth: r.fullW.toDartInt,
                fullHeight: r.fullH.toDartInt,
              ),
      ));
    } catch (_) {
      _engine.stop();
      _events.add({'type': 'error', 'code': 'model_failed'});
    } finally {
      _busy = false;
    }
  }

  void flashShown(int index) {
    final t = _shim?.nowUs().toDartInt ?? 0;
    _engine.flashShown(index, t);
  }

  Future<void> stopCapture() async {
    _engine.stop();
    _loop?.cancel();
    _loop = null;
  }

  Future<Uint8List> deviceKeyCreate(String alias) async {
    try {
      return (await (await _load()).deviceKeyCreate(alias.toJS).toDart).toDart;
    } catch (e) {
      throw PlatformException(code: 'key_failed', message: '$e');
    }
  }

  Future<Uint8List> deviceKeySign(String alias, Uint8List data) async {
    try {
      return (await (await _load()).deviceKeySign(alias.toJS, data.toJS).toDart).toDart;
    } catch (e) {
      throw PlatformException(code: 'key_failed', message: '$e');
    }
  }

  Future<String> deviceModel() async => (await _load()).deviceModel().toDart;

  Future<String?> deviceRecordRead(String alias) async =>
      (await (await _load()).deviceRecordGet(alias.toJS).toDart)?.toDart;

  Future<void> deviceRecordWrite(String alias, String value) async {
    await (await _load()).deviceRecordPut(alias.toJS, value.toJS).toDart;
  }

  Future<void> deviceRecordDelete(String alias) async {
    await (await _load()).deviceRecordDelete(alias.toJS).toDart;
  }

  Widget preview() => const HtmlElementView(viewType: _viewType);
}
