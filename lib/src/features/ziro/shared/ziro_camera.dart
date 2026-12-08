/// Which camera reads palms, per screen, remembered on this device. Palms default to the back
/// camera; a face (palm pay set-up with face, the till's colour flash) needs the front one.
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ziro_vision/ziro_vision.dart';

/// Where the camera is used. Each remembers its own choice.
enum ZiroCameraUse { enroll, till, study, own }

abstract final class ZiroCameraPrefs {
  static String _key(ZiroCameraUse u) => 'ziro.camera.${u.name}';

  /// The saved choice, or [fallback] (the back camera unless said otherwise).
  static Future<CameraFacing> load(ZiroCameraUse use, {CameraFacing fallback = CameraFacing.back}) async {
    final p = await SharedPreferences.getInstance();
    return CameraFacing.parse(p.getString(_key(use)) ?? fallback.name);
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
String? ziroCameraNote(CameraFacing facing, {bool face = false}) {
  if (facing == CameraFacing.front) return null;
  if (face) return "Your face is only read with the front camera.";
  return null;
}

/// Two segments, one per palm: done, filling, or waiting.
class ZiroCaptureProgress extends StatelessWidget {
  const ZiroCaptureProgress({super.key, required this.handsDone, required this.hands, required this.progress});
  final int handsDone;
  final int hands;
  final double progress;

  @override
  Widget build(BuildContext context) {
    final on = Theme.of(context).colorScheme.primary;
    final off = on.withValues(alpha: 0.18);
    return Row(children: [
      for (var i = 0; i < hands; i++) ...[
        if (i > 0) const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: i < handsDone ? 1 : (i == handsDone ? progress : 0),
                minHeight: 6,
                backgroundColor: off,
                color: on,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${i == 0 ? 'Left' : 'Right'} palm${i < handsDone ? ' ✓' : ''}',
              style: TextStyle(fontSize: 12, color: i <= handsDone ? on : off.withValues(alpha: 0.6)),
            ),
          ]),
        ),
      ],
    ]);
  }
}

/// The camera's light during a palm step: a button, and on by itself once if the camera says
/// it's too dark (unless the person already chose). Off again when light floods the palm and it
/// went on by itself, and whenever [off] is called (palm read, screen left, camera switched).
/// Set-up and payments use the same rule, so stored palms and scans are lit alike.
class ZiroTorch extends ChangeNotifier {
  ZiroTorch(this.vision);
  final ZiroVision vision;

  /// The open camera has a light.
  bool available = false;
  bool on = false;
  bool _chose = false;
  bool _auto = false;

  /// After a camera opens: the light starts off.
  Future<void> reset(PreviewInfo? p) async {
    if (on) await vision.setTorch(false);
    on = false;
    _auto = false;
    available = p?.torch ?? false;
    notifyListeners();
  }

  Future<void> toggle() async {
    _chose = true;
    await _set(!on);
  }

  /// A guide code from the camera.
  void guide(String code) {
    if (_chose || !available) return;
    if (code == 'too_dark' && !on && !_auto) {
      _auto = true;
      _set(true).ignore();
    } else if (code == 'too_bright' && on && _auto) {
      _set(false).ignore();
    }
  }

  Future<void> off() => on ? _set(false) : Future.value();

  Future<void> _set(bool v) async {
    if (!available) return;
    if (await vision.setTorch(v)) {
      on = v;
      notifyListeners();
    }
  }
}

/// Round button over the preview for [ZiroTorch]; hidden when the camera has no light.
class ZiroTorchButton extends StatelessWidget {
  const ZiroTorchButton({super.key, required this.torch});
  final ZiroTorch torch;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: torch,
        builder: (context, _) => !torch.available
            ? const SizedBox.shrink()
            : Material(
                color: torch.on ? Colors.white : Colors.black54,
                shape: const CircleBorder(),
                child: IconButton(
                  icon: Icon(torch.on ? Icons.flashlight_on : Icons.flashlight_off, color: torch.on ? Colors.black : Colors.white),
                  tooltip: torch.on ? 'Turn the light off' : 'Turn the light on',
                  onPressed: torch.toggle,
                ),
              ),
      );
}
