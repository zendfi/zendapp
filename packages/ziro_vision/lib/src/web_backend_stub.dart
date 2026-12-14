/// Non-web builds use the native plugin; this stands in for `web_backend.dart` so the
/// conditional import compiles. Nothing here is ever called.
library;

import 'dart:typed_data';

import 'package:flutter/widgets.dart';

class ZiroWebBackend {
  Never _no() => throw UnsupportedError('ziro_vision web backend on a non-web platform');

  Stream<Map<String, Object?>> get events => _no();
  Future<Map<String, Object?>> prepare({bool palmModel = true, void Function(double)? onProgress}) => _no();
  Future<bool> setTorch(bool on) => _no();
  Future<Map<String, Object?>> openPreview(String facing) => _no();
  Future<void> closePreview() => _no();
  Future<void> startCapture(Map<String, Object?> args) => _no();
  void flashShown(int index) => _no();
  Future<void> stopCapture() => _no();
  Future<Uint8List> deviceKeyCreate(String alias) => _no();
  Future<Uint8List> deviceKeySign(String alias, Uint8List data) => _no();
  Future<String> deviceModel() => _no();
  Future<String?> deviceRecordRead(String alias) => _no();
  Future<void> deviceRecordWrite(String alias, String value) => _no();
  Future<void> deviceRecordDelete(String alias) => _no();
  Widget preview() => _no();
}
