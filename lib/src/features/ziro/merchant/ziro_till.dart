/// The till (R5, design §5.3): amount → the customer holds up either palm → ZendID PIN →
/// Paid. Any camera: the cashier can point the back camera, or turn the screen to the
/// customer. A shop scan always asks for the PIN, so there's no colour flash and no typed
/// @name (an @name is public, so it would let anyone aim palm checks at one person).
library;

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:ziro_vision/ziro_vision.dart';

import '../../../core/zend_format.dart' show DisplayCurrency;
import '../../../design/zend_primitives.dart';
import '../../../design/zend_tokens.dart';
import '../shared/ziro_bytes.dart';
import '../shared/ziro_camera.dart';
import '../shared/ziro_copy.dart';
import '../shared/ziro_models.dart';
import '../shared/ziro_pin_pad.dart';
import '../shared/ziro_hpke.dart';
import '../shared/ziro_scanner.dart';
import '../shared/ziro_service.dart';
import '../shared/ziro_study_bundle.dart';
import 'ziro_activity.dart';
import 'ziro_sign_out_menu.dart';

enum _Step { amount, starting, palm, checking, pin, settling, paid, notFound, failed }

/// How the customer pays this charge: palm at the till, or the code on their own phone.
enum _Tab { palm, phone }

class ZiroTill extends StatefulWidget {
  const ZiroTill({super.key, required this.svc, required this.merchant, required this.device, required this.config, this.onSignOut});
  final ZiroService svc;
  final ZiroMerchant merchant;
  final ZiroDeviceRecord device;
  final ZiroConfig config;

  /// Set in the Ziro merchant app: adds "Sign out" to the menu.
  final VoidCallback? onSignOut;

  @override
  State<ZiroTill> createState() => _ZiroTillState();
}

class _ZiroTillState extends State<ZiroTill> {
  _Step _step = _Step.amount;
  String _amount = '';
  String _guide = ZiroCopy.holdPalm;
  String _message = '';
  ZiroCharge? _charge;
  ZiroChallenge? _challenge;
  ZiroPinRequired? _pinAsk;
  ZiroSettled? _settled;
  CapturedEvent? _lastCapture;
  int _scans = 0;
  StreamSubscription<ZiroVisionEvent>? _sub;
  /// Back by default (the cashier points it at the palm); the front camera works the same.
  CameraFacing _facing = CameraFacing.back;
  bool _switching = false;
  double _progress = 0;
  /// The hand finder is loaded; the last guide code; the palm was read.
  bool _ready = false;
  String? _code;
  bool _done = false;
  // For the scan log: what loading the hand finder cost, how long this screen waited for it, and
  // how long the palm took to read.
  PrepareResult? _prep;
  int? _waitMs;
  final _captureClock = Stopwatch();
  final _pinKey = GlobalKey<ZiroPinPadState>();
  /// Polls the charge while it's open: the customer may pay from their own phone instead.
  Timer? _poll;
  bool _customerPaying = false;

  String get _currency => DisplayCurrency.isNaira ? 'NGN' : 'USD';
  ZiroService get _svc => widget.svc;
  late final ZiroTorch _torch = ZiroTorch(_svc.vision);
  _Tab _tab = _Tab.palm;
  bool _tabSwitching = false;
  /// When the scan challenge was issued; the enclave keeps one for 60 s.
  DateTime? _challengeAt;

  @override
  void initState() {
    super.initState();
    ZiroCameraPrefs.load(ZiroCameraUse.till).then((f) {
      if (mounted) setState(() => _facing = f);
    }).ignore();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _sub?.cancel();
    _torch.off().ignore();
    _svc.vision.stopCapture().ignore();
    WakelockPlus.disable().ignore();
    super.dispose();
  }

  // ===================== amount =====================

  void _key(String k) {
    setState(() {
      if (k == '<') {
        if (_amount.isNotEmpty) _amount = _amount.substring(0, _amount.length - 1);
      } else if (k == '.') {
        if (_currency == 'USD' && !_amount.contains('.')) _amount = _amount.isEmpty ? '0.' : '$_amount.';
      } else {
        final dot = _amount.indexOf('.');
        if (dot >= 0 && _amount.length - dot > 2) return;
        if (_amount.length >= 9) return;
        _amount = _amount == '0' ? k : '$_amount$k';
      }
    });
  }

  String get _amountShown {
    final symbol = _currency == 'NGN' ? '₦' : r'$';
    return '$symbol${_amount.isEmpty ? '0' : _amount}';
  }

  // ===================== charge =====================

  Future<void> _charge_() async {
    setState(() => _step = _Step.starting);
    try {
      await WakelockPlus.enable();
      final charge = await _svc.api.createCharge(deviceId: widget.device.deviceId, currency: _currency, value: _amount);
      final ch = await _svc.challenge(charge, widget.device, widget.merchant.payoutAddress);
      _charge = charge;
      _challenge = ch;
      _challengeAt = DateTime.now();
      _scans = 0;
      _tab = _Tab.palm;
      _watchPhonePayment(charge.chargeId);
      await _startCapture();
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  /// The customer can scan the code on screen and pay with one palm on their own phone.
  void _watchPhonePayment(String chargeId) {
    _poll?.cancel();
    _customerPaying = false;
    _poll = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_charge?.chargeId != chargeId || _step == _Step.paid || _step == _Step.settling) {
        _poll?.cancel();
        return;
      }
      try {
        final r = await _svc.api.chargeStatus(chargeId);
        if (!mounted || _charge?.chargeId != chargeId) return;
        if (r['status'] == 'paid') {
          _poll?.cancel();
          _sub?.cancel();
          _svc.vision.stopCapture().ignore();
          WakelockPlus.disable().ignore();
          if (widget.merchant.haptics) HapticFeedback.mediumImpact();
          if (widget.merchant.sound) SystemSound.play(SystemSoundType.click);
          setState(() {
            _settled = ZiroSettled(r);
            _step = _Step.paid;
          });
        } else if (r['customer_paying'] == true && !_customerPaying) {
          setState(() => _customerPaying = true);
        }
      } catch (_) {
        // A missed poll is fine; the next one tries again.
      }
    });
  }

  Future<void> _startCapture() async {
    final ch = _challenge!;
    // Open the chosen camera before capturing, so the capture knows which one it has.
    await _torch.reset(await _svc.vision.openPreview(facing: _facing));
    _facing = _svc.vision.facing;
    _sub?.cancel();
    _sub = _svc.vision.events.listen(_onEvent);
    setState(() {
      _step = _Step.palm;
      _guide = ZiroCopy.holdPalm;
      _progress = 0;
      _code = null;
      _done = false;
    });
    // Only the hand finder: the enclave reads the crops with its own model. Usually loaded
    // already (Ziro's home screen starts it); without it the camera would see no hands.
    final wait = Stopwatch()..start();
    _prep = await _svc.vision.prepare(palmModel: false);
    _waitMs ??= wait.elapsedMilliseconds;
    if (!mounted) return;
    setState(() => _ready = true);
    _captureClock
      ..reset()
      ..start();
    // One palm, either hand. No colours: the PIN is the check at a shop, so the screen doesn't
    // flash and the till can face either way.
    await _svc.vision.startCapture(
      mode: CaptureMode.pay,
      colourMs: ch.colourMs,
      embed: false,
      // The palm's sharpest crops, sealed to the enclave, which reads them and keeps nothing.
      claheCrops: kZiroCheckCrops,
      // Raw crops stay on this phone unless the payer opted in to share them (core says so
      // after the payment; they're then sealed to the study and the copies here are dropped).
      samples: true,
      timeout: const Duration(seconds: 25),
    );
  }

  /// The palm tab reads palms; the phone tab shows the code and turns the camera off. Back on
  /// the palm tab, a challenge close to its 60 s is replaced so the next scan isn't refused.
  Future<void> _switchTab(_Tab t) async {
    if (t == _tab || _step != _Step.palm || _tabSwitching) return;
    setState(() {
      _tab = t;
      _tabSwitching = true;
    });
    try {
      if (t == _Tab.phone) {
        await _torch.off();
        await _svc.vision.stopCapture();
      } else {
        final at = _challengeAt;
        if (at == null || DateTime.now().difference(at) > const Duration(seconds: 40)) {
          _challenge = await _svc.challenge(_charge!, widget.device, widget.merchant.payoutAddress);
          _challengeAt = DateTime.now();
          _scans = 0;
        }
        await _startCapture();
      }
    } catch (e) {
      _fail(ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _tabSwitching = false);
    }
  }

  /// Restarts the palm step on the other camera (same charge, same challenge).
  Future<void> _switchCamera() async {
    if (_step != _Step.palm) return;
    setState(() => _switching = true);
    try {
      await _svc.vision.stopCapture();
      _facing = ziroOtherCamera(_facing);
      await ZiroCameraPrefs.save(ZiroCameraUse.till, _facing);
      await _startCapture();
    } catch (e) {
      _fail(ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _onEvent(ZiroVisionEvent e) {
    switch (e) {
      case GuideEvent(:final rawCode):
        if (_step == _Step.palm) {
          _torch.guide(rawCode);
          setState(() {
            _code = rawCode;
            _guide = ziroGuideCopy(rawCode);
          });
        }
      case ProgressEvent(:final fraction):
        if (_step == _Step.palm) {
          setState(() {
            _progress = fraction;
            _code = 'ok';
            _guide = 'Hold still…';
          });
        }
      case HandDoneEvent():
      case ReadyForFlashEvent():
        break; // one palm and no flash at a shop
      case CapturedEvent():
        _scan(e);
      case ErrorEvent(:final rawCode):
        _fail(ziroCameraErrorCopy(rawCode));
    }
  }

  Future<void> _scan(CapturedEvent cap) async {
    _lastCapture = cap;
    _scans++;
    // The tick shows for a moment while the scan is already on its way.
    setState(() => _done = true);
    final diag = ziroScanDiag(prep: _prep, waitMs: _waitMs, captureMs: _captureClock.elapsedMilliseconds, palm: cap.palms.firstOrNull, torch: _torch.on);
    _torch.off().ignore();
    final scan = _svc.scan(_charge!, widget.device, _challenge!, cap, diag: diag);
    scan.ignore();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted) return;
    setState(() => _step = _Step.checking);
    try {
      final r = await scan;
      await _handle(r);
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _handle(ZiroScanResult r) async {
    switch (r) {
      case ZiroApproved(:final approval):
        await _settle(approval);
      case ZiroPinRequired():
        setState(() {
          _pinAsk = r;
          _message = '';
          _step = _Step.pin;
        });
      case ZiroNotFound(:final retryAllowed):
        if (retryAllowed && _scans < 2) {
          await _startCapture();
        } else {
          setState(() => _step = _Step.notFound);
        }
      case ZiroPinWrong(:final attemptsLeft):
        HapticFeedback.heavyImpact();
        _pinKey.currentState?.reshuffle();
        setState(() => _message = ZiroCopy.pinWrong(attemptsLeft));
      case ZiroRefused(:final code, :final message):
        _fail(ziroRefusedCopy(code, message));
    }
  }

  Future<void> _pin(String pin) async {
    final ask = _pinAsk;
    if (ask == null) return;
    setState(() => _step = _Step.checking);
    try {
      final r = await _svc.pin(_charge!, widget.device, _challenge!, ask.scanId, pin);
      if (r is ZiroPinWrong) setState(() => _step = _Step.pin);
      await _handle(r);
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _settle(ZiroApproval a) async {
    setState(() => _step = _Step.settling);
    try {
      final s = await _svc.api.settle(_charge!.chargeId, a);
      if (widget.merchant.haptics) HapticFeedback.mediumImpact();
      if (widget.merchant.sound) SystemSound.play(SystemSoundType.click);
      setState(() {
        _settled = s;
        _step = _Step.paid;
      });
      final cap = _lastCapture;
      if (s.contribute && cap != null) _contribute(_charge!.chargeId, cap).ignore();
    } catch (e) {
      _fail(ziroErrorText(e));
    } finally {
      WakelockPlus.disable().ignore();
    }
  }

  /// "Help improve palm pay": the customer opted in, so this payment's palm images go to their
  /// palm study slot, sealed so only the study can read them. Best effort, after the sale.
  Future<void> _contribute(String chargeId, CapturedEvent cap) async {
    final samples = cap.samples;
    if (samples == null || samples.palms.isEmpty) return;
    try {
      final platform = kIsWeb ? 'web' : (defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android');
      final device = await _svc.vision.deviceModel();
      final probe = buildStudyBundle(
        participantId: '-', consentVersion: '-', allowFace: false, allowFlash: false, capturedAt: DateTime.now(),
        platform: platform, device: device, lighting: 'office', skinTone: null, modelVersion: cap.modelVersion, samples: samples,
        source: 'payment',
      );
      final s = await _svc.api.contributeStart(chargeId, platform: platform, deviceModel: device, sizeBytes: studySealedSize(probe.length) + 128);
      var plain = buildStudyBundle(
        participantId: s['participant_id'] as String, consentVersion: s['consent_version'] as String,
        allowFace: false, allowFlash: false, capturedAt: DateTime.now(), platform: platform, device: device,
        lighting: 'office', skinTone: null, modelVersion: cap.modelVersion, samples: samples, source: 'payment',
        padTo: studySealedSize(probe.length) + 128,
      );
      final sealed = await Hpke().seal(
        recipientPublicKey: zB64(s['public_key'] as String),
        info: zUtf8(s['info'] as String),
        aad: zUtf8(s['aad'] as String),
        plaintext: plain,
      );
      zWipe(plain);
      plain = Uint8List(0);
      final body = zCat([sealed.enc, sealed.ciphertext]);
      final r = await Dio().put<void>(
        s['upload_url'] as String,
        data: body,
        options: Options(
          headers: {if (!kIsWeb) Headers.contentLengthHeader: body.length, Headers.contentTypeHeader: 'application/octet-stream'},
          sendTimeout: const Duration(minutes: 2),
          validateStatus: (_) => true,
        ),
      );
      if ((r.statusCode ?? 0) ~/ 100 == 2) await _svc.api.contributeDone(chargeId);
    } catch (_) {
      // Never affects the sale; the slot expires.
    }
  }

  void _fail(String msg) {
    _torch.off().ignore();
    _svc.vision.stopCapture().ignore();
    WakelockPlus.disable().ignore();
    if (!mounted) return;
    setState(() {
      _message = msg;
      _step = _Step.failed;
    });
  }

  Future<void> _cancel() async {
    final c = _charge;
    _sub?.cancel();
    await _torch.off();
    await _svc.vision.stopCapture();
    WakelockPlus.disable().ignore();
    if (c != null && _step != _Step.paid && _step != _Step.settling) {
      _svc.api.cancelCharge(c.chargeId).ignore();
    }
    _reset();
  }

  void _reset() {
    _poll?.cancel();
    _customerPaying = false;
    setState(() {
      _step = _Step.amount;
      _amount = '';
      _charge = null;
      _challenge = null;
      _pinAsk = null;
      _settled = null;
      _message = '';
      _lastCapture = null; // drops the palm crops
    });
  }

  // ===================== views =====================

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final customerFacing = _step != _Step.amount;
    return Scaffold(
      backgroundColor: customerFacing ? Colors.black : zt.bgPrimary,
      appBar: customerFacing
          ? null
          : AppBar(
              backgroundColor: zt.bgPrimary,
              elevation: 0,
              title: Text(widget.merchant.businessName, style: TextStyle(color: zt.textPrimary)),
              iconTheme: IconThemeData(color: zt.textPrimary),
              actions: [
                IconButton(
                  icon: const Icon(Icons.receipt_long),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => ZiroActivityScreen(svc: _svc, merchant: widget.merchant)),
                  ),
                ),
                if (widget.onSignOut != null) ZiroSignOutMenu(onSignOut: widget.onSignOut!),
              ],
            ),
      body: SafeArea(child: customerFacing ? _customer(context) : _amountView(context)),
    );
  }

  Widget _amountView(BuildContext context) {
    final zt = ZendTheme.of(context);
    final keys = ['1', '2', '3', '4', '5', '6', '7', '8', '9', _currency == 'USD' ? '.' : '', '0', '<'];
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          const Spacer(),
          Text(_amountShown, style: TextStyle(color: zt.textPrimary, fontSize: 56, fontWeight: FontWeight.w700)),
          const Spacer(),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            childAspectRatio: 1.8,
            physics: const NeverScrollableScrollPhysics(),
            children: [
              for (final k in keys)
                k.isEmpty
                    ? const SizedBox()
                    : TextButton(
                        onPressed: () => _key(k),
                        child: k == '<'
                            ? Icon(Icons.backspace_outlined, color: zt.textPrimary)
                            : Text(k, style: TextStyle(color: zt.textPrimary, fontSize: 28)),
                      ),
            ],
          ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: ZiroCopy.charge(_amountShown),
            onPressed: (double.tryParse(_amount) ?? 0) > 0 ? _charge_ : null,
          ),
        ],
      ),
    );
  }

  /// "Your palm" / "Your phone": two ways to pay this charge, one at a time.
  Widget _tabs() {
    Widget tab(_Tab t, IconData icon, String label) {
      final on = _tab == t;
      return Expanded(
        child: Semantics(
          button: true,
          selected: on,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _tabSwitching ? null : () => _switchTab(t),
            child: AnimatedContainer(
              duration: ZendMotion.quick,
              curve: ZendMotion.ease,
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(color: on ? Colors.white : Colors.transparent, borderRadius: BorderRadius.circular(999)),
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icon, size: 18, color: on ? Colors.black : Colors.white70),
                const SizedBox(width: 6),
                Text(label, style: TextStyle(color: on ? Colors.black : Colors.white70, fontWeight: FontWeight.w600, fontSize: 15)),
              ]),
            ),
          ),
        ),
      );
    }

    return Container(
      width: 280,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: Colors.white12, borderRadius: BorderRadius.circular(999)),
      child: Row(children: [
        tab(_Tab.palm, Icons.back_hand_outlined, ZiroCopy.tabPalm),
        tab(_Tab.phone, Icons.qr_code_2, ZiroCopy.tabPhone),
      ]),
    );
  }

  Widget _customer(BuildContext context) {
    const white = TextStyle(color: Colors.white);
    final amount = _charge?.amountLabel ?? _amountShown;
    Widget middle;
    switch (_step) {
      case _Step.starting:
      case _Step.checking:
      case _Step.settling:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          const ZendLoader(),
          const SizedBox(height: 16),
          Text(_step == _Step.settling ? 'Paying…' : ZiroCopy.checking, style: white.copyWith(fontSize: 20)),
        ]);
      case _Step.palm when _tab == _Tab.phone:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          _tabs(),
          const SizedBox(height: 20),
          if (_customerPaying) ...[
            const SizedBox(height: 60),
            const ZendLoader(),
            const SizedBox(height: 16),
            Text(ZiroCopy.payingOnPhone, style: white.copyWith(fontSize: 20, fontWeight: FontWeight.w600)),
            const SizedBox(height: 60),
          ] else ...[
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
              child: QrImageView(data: 'https://app.usezend.app/z/${_charge!.chargeId}', size: 232, padding: EdgeInsets.zero),
            ),
            const SizedBox(height: 16),
            Text(ZiroCopy.scanWithZend, style: white.copyWith(fontSize: 18, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
          ],
        ]);
      case _Step.palm:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          if (_charge != null) ...[_tabs(), const SizedBox(height: 16)],
          SizedBox(
            width: 280,
            height: 360,
            child: ZiroScanner(
              preview: ZiroPreview(
                vision: _svc.vision,
                facing: _facing,
                onError: (e) => _fail(ziroCameraErrorCopy(e.code)),
              ),
              phase: ziroScanPhase(ready: _ready, rawCode: _code, progress: _progress, done: _done),
              progress: _progress,
              topRight: ZiroCameraSwitch(facing: _facing, onPressed: _switching ? null : _switchCamera),
              topLeft: ZiroTorchButton(torch: _torch),
            ),
          ),
          const SizedBox(height: 16),
          Text(_guide, style: white.copyWith(fontSize: 22, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
          const SizedBox(height: 6),
          Text(ZiroCopy.handsLength, style: white.copyWith(color: Colors.white70)),
          if (_customerPaying) ...[
            const SizedBox(height: 14),
            Text(ZiroCopy.payingOnPhone, style: white.copyWith(fontSize: 16, fontWeight: FontWeight.w600)),
          ],
        ]);
      case _Step.pin:
        final d = _pinAsk?.display;
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          if (d != null) ...[
            CircleAvatar(
              radius: 32,
              backgroundImage: d.avatarUrl != null ? NetworkImage(d.avatarUrl!) : null,
              child: d.avatarUrl == null ? Text(d.firstName.characters.first) : null,
            ),
            const SizedBox(height: 10),
            Text(ZiroCopy.hi(d.firstName), style: white.copyWith(fontSize: 22, fontWeight: FontWeight.w600)),
          ],
          const SizedBox(height: 8),
          Text(ZiroCopy.enterPin(amount, widget.merchant.businessName), style: white, textAlign: TextAlign.center),
          if (_message.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_message, style: white.copyWith(color: Colors.orangeAccent)),
          ],
          const SizedBox(height: 16),
          ZiroPinPad(key: _pinKey, onComplete: _pin, dark: true),
        ]);
      case _Step.paid:
        final s = _settled!;
        // Who paid: from the settled payment, else what the PIN screen showed.
        final name = (s.customerFirstName?.isNotEmpty ?? false) ? s.customerFirstName! : _pinAsk?.display?.firstName;
        final avatar = s.customerAvatarUrl ?? _pinAsk?.display?.avatarUrl;
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          if (name != null && name.isNotEmpty)
            Stack(alignment: Alignment.bottomRight, children: [
              CircleAvatar(
                radius: 40,
                backgroundImage: avatar != null ? NetworkImage(avatar) : null,
                child: avatar == null ? Text(name.characters.first, style: const TextStyle(fontSize: 28)) : null,
              ),
              const CircleAvatar(radius: 14, backgroundColor: Colors.black, child: Icon(Icons.check_circle, color: Colors.greenAccent, size: 26)),
            ])
          else
            const Icon(Icons.check_circle, color: Colors.greenAccent, size: 72),
          const SizedBox(height: 12),
          Text(ZiroCopy.paid, style: white.copyWith(fontSize: 32, fontWeight: FontWeight.w700)),
          if (name != null && name.isNotEmpty) Text(ZiroCopy.thanks(name), style: white.copyWith(fontSize: 20)),
          Text('${s.amountLabel} · ${widget.merchant.businessName}', style: white.copyWith(fontSize: 18)),
          const SizedBox(height: 6),
          Text(ZiroCopy.zirofee(s.feeLabel), style: white.copyWith(color: Colors.white60)),
          const SizedBox(height: 28),
          PrimaryButton(label: ZiroCopy.nextCustomer, onPressed: _reset),
        ]);
      case _Step.notFound:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          Text(ZiroCopy.notFound, style: white.copyWith(fontSize: 24, fontWeight: FontWeight.w600)),
          const SizedBox(height: 24),
          PrimaryButton(label: ZiroCopy.tryAgain, onPressed: _charge_),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () {
              _cancel();
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Ask them to pay with their Zend QR code.')),
              );
            },
            child: const Text(ZiroCopy.payAnotherWay, style: white),
          ),
        ]);
      case _Step.failed:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_message.isEmpty ? ZiroCopy.failed : _message, style: white.copyWith(fontSize: 20), textAlign: TextAlign.center),
          const SizedBox(height: 24),
          PrimaryButton(label: ZiroCopy.tryAgain, onPressed: _reset),
        ]);
      default:
        middle = const SizedBox();
    }
    final cancellable = _step != _Step.paid && _step != _Step.settling;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(children: [
        Text(widget.merchant.businessName, style: white.copyWith(color: Colors.white70)),
        Text(amount, style: white.copyWith(fontSize: 36, fontWeight: FontWeight.w700)),
        Expanded(child: Center(child: SingleChildScrollView(child: middle))),
        if (cancellable)
          TextButton(
            onPressed: _cancel,
            child: Text(_step == _Step.pin && _pinAsk?.display != null ? ZiroCopy.notYou : 'Cancel', style: white),
          ),
      ]),
    );
  }
}
