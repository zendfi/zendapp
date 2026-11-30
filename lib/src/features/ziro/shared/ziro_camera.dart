/// Which camera reads palms, per screen, remembered on this device. Palms default to the back
/// camera; a face (palm pay set-up with face, the till's colour flash) needs the front one.
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ziro_vision/ziro_vision.dart';

/// Where the camera is used. Each remembers its own choice.
enum ZiroCameraUse { enroll, till, study }

abstract final class ZiroCameraPrefs {
  static String _key(ZiroCameraUse u) => 'ziro.camera.${u.name}';

  /// The saved choice, or the back camera.
  static Future<CameraFacing> load(ZiroCameraUse use) async {
    final p = await SharedPreferences.getInstance();
    return CameraFacing.parse(p.getString(_key(use)) ?? CameraFacing.back.name);
  }

  static Future<void> save(ZiroCameraUse use, CameraFacing f) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_key(use), f.name);
  }
}

CameraFacing ziroOtherCamera(CameraFacing f) => f == CameraFacing.front ? CameraFacing.back : CameraFacing.front;

/// Round button over the camera preview that flips front/back.
class ZiroCameraSwitch extends StatelessWidget {
  const ZiroCameraSwitch({super.key, required this.facing, required this.onPressed});
  final CameraFacing facing;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.black54,
        shape: const CircleBorder(),
        child: IconButton(
          icon: const Icon(Icons.cameraswitch_outlined, color: Colors.white),
          tooltip: facing == CameraFacing.front ? 'Use the back camera' : 'Use the front camera',
          onPressed: onPressed,
        ),
      );
}

/// A note under the preview when the chosen camera can't do everything.
String? ziroCameraNote(CameraFacing facing, {bool face = false, bool till = false}) {
  if (facing == CameraFacing.front) return null;
  if (face) return "Your face is only read with the front camera.";
  if (till) return 'With the back camera, customers always enter their Ziro PIN.';
  return null;
}
