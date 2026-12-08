import 'dart:async';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:image_picker/image_picker.dart';
import '../../services/qr_image_decoder.dart';
import 'dart:math';

import 'package:flutter/material.dart';
import '../deeplink/deep_link_handler.dart' show DeepLinkPayload;
import '../links/zlink_sheets.dart' show openZlink;
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../design/zend_tokens.dart';
import '../../models/qr_payment_intent.dart';
import '../../services/qr_scanner_state.dart';
import '../pairing/bot_approval_sheet.dart';
import '../pairing/device_approval_sheet.dart';
import '../pairing/device_checkin_sheet.dart';
import '../pairing/bot_settings_sheet.dart';
import '../pairing/pairing_approval_sheet.dart';
import 'qr_payment_sheet.dart';
import '../ziro/customer/pay_with_palm_screen.dart';
import '../../navigation/zend_routes.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

/// Full-screen QR scanner that decodes `zdfi.me` payment URLs.
///
/// Pushed via `pushZendSlide(context, const QrScannerScreen())` from
/// `SendScreen._IconPill.onTap`.
///
/// The [MobileScannerController] is instantiated eagerly in [initState]
/// (not lazily) to hit the 300 ms open target.
class QrScannerScreen extends StatefulWidget {
  const QrScannerScreen({super.key});

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  late final MobileScannerController _controller;

  /// Debounce flag — prevents duplicate processing when multiple frames
  /// decode the same barcode in quick succession.
  bool _hasScanned = false;

  /// Whether the torch is currently on.
  bool _torchOn = false;

  @override
  void initState() {
    super.initState();
    QrScannerState.setActive(true);
    _controller = MobileScannerController(
      detectionSpeed: DetectionSpeed.normal,
      facing: CameraFacing.back,
      torchEnabled: false,
      // Return raw barcode values only — do not auto-open URLs.
      // Without this, mobile_scanner on Android may fire an intent for
      // URL-type barcodes, which the OS intercepts via the zdfi.me App Link
      // filter before _onDetect receives the raw string.
      returnImage: false,
      formats: const [BarcodeFormat.qrCode],
    );
  }

  @override
  void dispose() {
    QrScannerState.setActive(false);
    _controller.dispose();
    super.dispose();
  }

  // ── Barcode detection ────────────────────────────────────────────────────

  void _onDetect(BarcodeCapture capture) {
    // Debounce: ignore subsequent frames once a valid scan is in progress.
    if (_hasScanned) return;

    final rawValue = capture.barcodes.firstOrNull?.rawValue;
    if (rawValue == null) return;
    _handleRaw(rawValue);
  }

  /// Leaves the camera for the cash code sheet (an empty code asks for one).
  void _typeCashCode() {
    _hasScanned = true;
    unawaited(_controller.stop());
    final navigator = Navigator.of(context);
    final host = navigator.context;
    navigator.pop();
    unawaited(openZlink(host, const DeepLinkPayload(zendtag: '', cashCode: '')));
  }

  /// Web: decode a QR from an uploaded image (laptop webcams are awkward to
  /// point at a phone).
  Future<void> _uploadImage() async {
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null || !mounted) return;
    final text = await decodeQrFromImageUrl(picked.path);
    if (!mounted) return;
    if (text == null) {
      _showErrorSnackBar('No QR code found in that image.');
      return;
    }
    _handleRaw(text);
  }

  void _handleRaw(String rawValue) {
    Uri uri;
    try {
      uri = Uri.parse(rawValue);
    } catch (_) {
      _showErrorSnackBar('Could not read QR code data.');
      return;
    }

    // https://zdfi.me/cli-auth/{code} — "Pay with Zend" CLI device pairing
    // approval link. Must be checked before QrPaymentIntent.fromUri, since
    // that parser treats any non-empty first path segment as a zendtag and
    // would otherwise misread "cli-auth" as one, sending this down the
    // payment-intent path where it 404s as a nonexistent payment request.
    // Mirrors DeepLinkHandler._parse's cli-auth branch — this is the same
    // link, just scanned via the in-app camera instead of the OS/App Link.
    if (uri.host.toLowerCase() == 'zdfi.me' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'cli-auth' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      Navigator.of(context).pop();
      showPairingApprovalSheet(context, pairingCode: uri.pathSegments[1]);
      return;
    }

    // https://zdfi.me/bot-auth/{code}: approve a new automated account from the CLI. Same reason
    // as cli-auth above: without this branch "bot-auth" is read as a handle and the scan 404s.
    if (uri.host.toLowerCase() == 'zdfi.me' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'bot-auth' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      Navigator.of(context).pop();
      showBotApprovalSheet(context, pairingCode: uri.pathSegments[1]);
      return;
    }
    // https://zdfi.me/device-checkin/{code}: check in at a device.
    if (uri.host.toLowerCase() == 'zdfi.me' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'device-checkin' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      Navigator.of(context).pop();
      showDeviceCheckinSheet(context, code: uri.pathSegments[1]);
      return;
    }
    // https://zdfi.me/device-auth/{code}: add a device from the QR on its screen.
    if (uri.host.toLowerCase() == 'zdfi.me' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'device-auth' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      Navigator.of(context).pop();
      showDeviceApprovalSheet(context, code: uri.pathSegments[1]);
      return;
    }
    // https://zdfi.me/bot-settings/{code}: approve a bot settings change from the CLI.
    if (uri.host.toLowerCase() == 'zdfi.me' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'bot-settings' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      Navigator.of(context).pop();
      showBotSettingsSheet(context, code: uri.pathSegments[1]);
      return;
    }

    // https://app.usezend.app/cash#{code}: cash. Collects like tapping it.
    if (uri.host.toLowerCase() == 'app.usezend.app' &&
        uri.pathSegments.length == 1 &&
        uri.pathSegments[0] == 'cash' &&
        uri.fragment.isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      final navigator = Navigator.of(context);
      final host = navigator.context;
      navigator.pop();
      unawaited(
        openZlink(host, DeepLinkPayload(zendtag: '', cashCode: uri.fragment)),
      );
      return;
    }

    // https://app.usezend.app/z/{charge_id}: the code on a Ziro till. Pay it from this phone
    // with one palm (ZendID own-phone check).
    if (uri.host.toLowerCase() == 'app.usezend.app' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'z' &&
        RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(uri.pathSegments[1])) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      final navigator = Navigator.of(context);
      final host = navigator.context;
      navigator.pop();
      unawaited(pushZendSlide(host, PayWithPalmScreen(chargeId: uri.pathSegments[1])));
      return;
    }

    // https://app.usezend.app/a/{id}: a request (ask link). Opens the same
    // pay sheet as tapping the link.
    if (uri.host.toLowerCase() == 'app.usezend.app' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments[0] == 'a' &&
        uri.pathSegments[1].isNotEmpty) {
      _hasScanned = true;
      HapticFeedback.mediumImpact();
      unawaited(_controller.stop());
      if (!mounted) return;
      final navigator = Navigator.of(context);
      final host = navigator.context;
      navigator.pop();
      unawaited(
        openZlink(
          host,
          DeepLinkPayload(zendtag: '', zlinkAskId: uri.pathSegments[1]),
        ),
      );
      return;
    }

    final intent = QrPaymentIntent.fromUri(uri);

    if (intent == null) {
      // Not a Zend! payment QR — show feedback once and resume scanning.
      // Set _hasScanned temporarily to suppress duplicate frames, then
      // clear it after a short delay so the user can try another code.
      _hasScanned = true;
      _showErrorSnackBar('This QR code is not a Zend! payment code');
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (mounted) setState(() => _hasScanned = false);
      });
      return;
    }

    // Valid intent — stop scanning and hand off to the payment sheet.
    _hasScanned = true;
    HapticFeedback.mediumImpact();
    _controller.stop();

    if (!mounted) return;
    Navigator.of(context).pop();

    showQrPaymentSheet(context, intent: intent);
  }

  // ── Torch toggle ─────────────────────────────────────────────────────────

  Future<void> _toggleTorch() async {
    await _controller.toggleTorch();
    setState(() => _torchOn = !_torchOn);
  }

  // ── Helpers ──────────────────────────────────────────────────────────────

  void _showErrorSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: const TextStyle(fontFamily: 'Geist', fontSize: 14),
        ),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // ── Camera feed ──────────────────────────────────────────────────
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error, child) {
              // Handle permission denied and other camera errors.
              if (error.errorCode == MobileScannerErrorCode.permissionDenied) {
                return _PermissionDeniedOverlay(
                  onOpenSettings: () async {
                    // Attempt to restart — on permanently denied the user
                    // must go to Settings manually.
                    try {
                      await _controller.start();
                    } catch (_) {}
                  },
                );
              }
              // Generic camera error.
              return _CameraErrorOverlay(error: error);
            },
          ),

          // ── Scanner framing overlay ──────────────────────────────────────
          CustomPaint(
            painter: _ScannerOverlay(),
            child: const SizedBox.expand(),
          ),

          // ── Top bar ──────────────────────────────────────────────────────
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      // Back button
                      IconButton(
                        icon: const Icon(
                          PhosphorIconsRegular.caretLeft,
                          color: Colors.white,
                        ),
                        onPressed: () => Navigator.of(context).pop(),
                        tooltip: 'Back',
                      ),
                      const SizedBox(width: 4),
                      // Title
                      const Text(
                        'Scan QR code',
                        style: TextStyle(
                          fontFamily: 'Geist',
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
              ],
            ),
          ),

          // ── Bottom torch toggle ──────────────────────────────────────────
          Positioned(
            bottom: 48,
            left: 0,
            right: 0,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  kIsWeb
                      ? TextButton.icon(
                          onPressed: _uploadImage,
                          style: TextButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: Colors.white24,
                            minimumSize: const Size(44, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                ZendRadii.pill,
                              ),
                            ),
                          ),
                          icon: const Icon(PhosphorIconsRegular.image),
                          label: const Text(
                            'Upload a QR image',
                            style: TextStyle(fontFamily: 'Geist'),
                          ),
                        )
                      : _TorchButton(torchOn: _torchOn, onTap: _toggleTorch),
                  const SizedBox(height: 12),
                  // Cash read out or written down: type it instead.
                  TextButton(
                    onPressed: _typeCashCode,
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      minimumSize: const Size(44, 44),
                    ),
                    child: const Text(
                      'Type a cash code',
                      style: TextStyle(
                        fontFamily: 'Geist',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Scanner overlay painter ────────────────────────────────────────────────

/// Draws a semi-transparent dark scrim over the full canvas with a clear
/// centered square scan window, plus four corner brackets in off-white.
///
/// Uses [PathFillType.evenOdd] so the scan window "punches through" the scrim.
class _ScannerOverlay extends CustomPainter {
  static const double _maxWindowSize = 280.0;
  static const double _windowFraction = 0.8;
  static const double _bracketLength = 24.0;
  static const double _bracketThickness = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    final windowSize = min(
      min(size.width, size.height) * _windowFraction,
      _maxWindowSize,
    );

    final left = (size.width - windowSize) / 2;
    final top = (size.height - windowSize) / 2;
    final right = left + windowSize;
    final bottom = top + windowSize;
    final windowRect = Rect.fromLTRB(left, top, right, bottom);

    // ── Scrim with hole ────────────────────────────────────────────────────
    final scrimPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.6)
      ..style = PaintingStyle.fill;

    final scrimPath = Path()
      ..fillType = PathFillType.evenOdd
      // Outer rect covers the full canvas
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
      // Inner rect is the scan window — evenOdd makes this a "hole"
      ..addRect(windowRect);

    canvas.drawPath(scrimPath, scrimPaint);

    // ── Corner brackets ────────────────────────────────────────────────────
    final bracketPaint = Paint()
      ..color = ZendColors.accentPop
      ..style = PaintingStyle.stroke
      ..strokeWidth = _bracketThickness
      ..strokeCap = StrokeCap.square;

    const bl = _bracketLength;

    // Top-left corner
    canvas.drawPath(
      Path()
        ..moveTo(left, top + bl)
        ..lineTo(left, top)
        ..lineTo(left + bl, top),
      bracketPaint,
    );

    // Top-right corner
    canvas.drawPath(
      Path()
        ..moveTo(right - bl, top)
        ..lineTo(right, top)
        ..lineTo(right, top + bl),
      bracketPaint,
    );

    // Bottom-left corner
    canvas.drawPath(
      Path()
        ..moveTo(left, bottom - bl)
        ..lineTo(left, bottom)
        ..lineTo(left + bl, bottom),
      bracketPaint,
    );

    // Bottom-right corner
    canvas.drawPath(
      Path()
        ..moveTo(right - bl, bottom)
        ..lineTo(right, bottom)
        ..lineTo(right, bottom - bl),
      bracketPaint,
    );
  }

  @override
  bool shouldRepaint(_ScannerOverlay oldDelegate) => false;
}

// ── Permission denied overlay ──────────────────────────────────────────────

/// Shown when camera permission has been denied.
class _PermissionDeniedOverlay extends StatelessWidget {
  const _PermissionDeniedOverlay({required this.onOpenSettings});

  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              PhosphorIconsRegular.camera,
              color: Colors.white54,
              size: 64,
            ),
            const SizedBox(height: 20),
            const Text(
              'Camera access required',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              kIsWeb
                  ? 'To scan QR codes, allow camera access for this site in '
                        "your browser's settings, or upload a photo of the code."
                  : 'To scan QR codes, Zend! needs access to your camera. '
                        'Please enable camera access in your device settings.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 14,
                color: Colors.white70,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 32),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                onPressed: onOpenSettings,
                style: ElevatedButton.styleFrom(
                  backgroundColor: ZendColors.textOnDeep,
                  foregroundColor: ZendColors.textPrimary,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(ZendRadii.pill),
                  ),
                ),
                child: Text(
                  kIsWeb ? 'Try again' : 'Enable Camera in Settings',
                  style: TextStyle(
                    fontFamily: 'Geist',
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Generic camera error overlay ───────────────────────────────────────────

/// Shown for non-permission camera errors (hardware unavailable, unsupported, etc.).
class _CameraErrorOverlay extends StatelessWidget {
  const _CameraErrorOverlay({required this.error});

  final MobileScannerException error;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              PhosphorIconsRegular.videoCamera,
              color: Colors.white54,
              size: 64,
            ),
            const SizedBox(height: 20),
            const Text(
              'Camera unavailable',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              error.errorCode.message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'Geist',
                fontSize: 14,
                color: Colors.white70,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Torch toggle button ────────────────────────────────────────────────────

class _TorchButton extends StatelessWidget {
  const _TorchButton({required this.torchOn, required this.onTap});

  final bool torchOn;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: torchOn
              ? ZendColors.accentPop.withValues(alpha: 0.95)
              : Colors.white.withValues(alpha: 0.15),
          shape: BoxShape.circle,
          border: Border.all(
            color: torchOn
                ? ZendColors.accentPop
                : Colors.white.withValues(alpha: 0.3),
            width: 1.5,
          ),
        ),
        child: Icon(
          PhosphorIconsRegular.flashlight,
          color: torchOn ? ZendColors.textPrimary : Colors.white,
          size: 24,
        ),
      ),
    );
  }
}
