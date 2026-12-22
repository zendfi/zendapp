/// Paying a shop from your own phone (ZendID own-phone check): scan the code on the till, see
/// the shop and the amount, hold up one palm. The enclave checks it against you only; on a
/// phone that can prove it's genuine, small amounts need no PIN. Otherwise, or for bigger or
/// unusual amounts, you enter your ZendID PIN here.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ziro_vision/ziro_vision.dart';

import '../../../core/zend_state.dart';
import '../../../models/api_exceptions.dart' show ApiException;
import '../../../design/zend_primitives.dart';
import '../../../design/zend_tokens.dart';
import '../../../navigation/zend_routes.dart';
import '../shared/ziro_camera.dart';
import '../shared/ziro_copy.dart';
import '../shared/ziro_models.dart';
import '../shared/ziro_pin_pad.dart';
import '../shared/ziro_scanner.dart';
import '../shared/ziro_service.dart';
import '../shared/ziro_service_for_model.dart';
import 'zendid_screen.dart';

enum _S { loading, ready, palm, checking, pin, paying, paid, failed }

class PayWithPalmScreen extends StatefulWidget {
  const PayWithPalmScreen({super.key, required this.chargeId});
  final String chargeId;

  @override
  State<PayWithPalmScreen> createState() => _PayWithPalmScreenState();
}

class _PayWithPalmScreenState extends State<PayWithPalmScreen> {
  ZiroService? _svc;
  _S _step = _S.loading;
  String _business = '';
  String _amount = '';
  String _guide = ZiroCopy.onePalm;
  String _message = '';
  bool _rescan = false;
  /// The person hasn't set up ZendID yet: the failed screen offers to do it, then come back here.
  bool _needsSetUp = false;
  double _progress = 0;
  /// The hand finder is loaded; the last guide code; the palm was read.
  bool _ready = false;
  String? _code;
  bool _done = false;
  // For the scan log (ziroScanDiag).
  PrepareResult? _prep;
  int? _waitMs;
  final _captureClock = Stopwatch();
  CameraFacing _facing = CameraFacing.front;
  bool _switching = false;
  ZiroSelfStart? _start;
  ZiroDeviceRecord? _device;
  ZiroPinRequired? _pinAsk;
  ZiroSettled? _paid;
  StreamSubscription<ZiroVisionEvent>? _sub;
  final _pinKey = GlobalKey<ZiroPinPadState>();

  ZiroService get _s => _svc!;
  late final ZiroTorch _torch = ZiroTorch(_s.vision);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_svc == null) {
      _svc = ziroServiceFor(ZendScope.of(context));
      _load();
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    if (_svc != null) _torch.off().ignore();
    _svc?.vision.stopCapture().ignore();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final v = await _s.api.chargeView(widget.chargeId);
      if (!mounted) return;
      if (v['status'] != 'open') {
        _fail('This payment is already done or was cancelled.');
        return;
      }
      setState(() {
        _business = v['business_name'] as String? ?? '';
        _amount = v['amount_label'] as String? ?? '';
        _step = _S.ready;
      });
      _facing = await ZiroCameraPrefs.load(ZiroCameraUse.own, fallback: CameraFacing.front);
      // Load the hand finder while they check the shop and the amount.
      _s.vision.prepare(palmModel: false).ignore();
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  /// Core says `NOT_ENROLLED` for someone with no ZendID (or one still being set up).
  static bool _notSetUp(Object e) =>
      (e is ApiException && e.errorCode == 'NOT_ENROLLED') || (e is ZiroException && e.code == 'NOT_ENROLLED');

  void _fail(String msg, {bool rescan = false, bool setUp = false}) {
    _torch.off().ignore();
    _s.vision.stopCapture().ignore();
    if (!mounted) return;
    setState(() {
      _message = msg;
      _rescan = rescan;
      _needsSetUp = setUp;
      _step = _S.failed;
    });
  }

  /// A fresh single-use ticket for each try, then the camera.
  Future<void> _go() async {
    setState(() {
      _step = _S.checking;
      _message = '';
    });
    try {
      _device = await _s.selfPhone();
      _start = ZiroSelfStart(await _s.api.selfStart(widget.chargeId, _device!.deviceId));
      await _openCamera();
    } catch (e) {
      _notSetUp(e) ? _fail("You haven't set up ZendID yet. It takes a few minutes, then you can pay this.", setUp: true) : _fail(ziroErrorText(e));
    }
  }

  /// Set up, then back to this payment, ready to pay.
  Future<void> _setUp() async {
    await pushZendSlide(context, const ZendIdScreen());
    if (mounted) setState(() => _step = _S.ready);
  }

  Future<void> _openCamera() async {
    await _torch.reset(await _s.vision.openPreview(facing: _facing));
    _facing = _s.vision.facing;
    _sub?.cancel();
    _sub = _s.vision.events.listen(_onEvent);
    setState(() {
      _step = _S.palm;
      _guide = ZiroCopy.onePalm;
      _progress = 0;
      _code = null;
      _done = false;
    });
    // Usually already loaded (started when the screen opened).
    final wait = Stopwatch()..start();
    _prep = await _s.vision.prepare(palmModel: false);
    _waitMs ??= wait.elapsedMilliseconds;
    if (!mounted) return;
    setState(() => _ready = true);
    _captureClock
      ..reset()
      ..start();
    // One palm, either hand; 2 crops go sealed to the enclave, which reads them with its own
    // model, so the phone's palm model doesn't run. No colour flash: the phone's own hardware
    // proof (or the PIN) is the check here.
    await _s.vision.startCapture(mode: CaptureMode.pay, claheCrops: kZiroCheckCrops, embed: false, timeout: const Duration(seconds: 30));
  }

  Future<void> _switchCamera() async {
    if (_step != _S.palm) return;
    setState(() => _switching = true);
    try {
      await _s.vision.stopCapture();
      _facing = ziroOtherCamera(_facing);
      await ZiroCameraPrefs.save(ZiroCameraUse.own, _facing);
      await _openCamera();
    } catch (e) {
      _fail(ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _onEvent(ZiroVisionEvent e) {
    switch (e) {
      case GuideEvent(:final rawCode):
        if (_step == _S.palm) {
          _torch.guide(rawCode);
          setState(() {
            _code = rawCode;
            _guide = rawCode == 'show_palm' ? ZiroCopy.onePalm : ziroGuideCopy(rawCode);
          });
        }
      case ProgressEvent(:final fraction):
        if (_step == _S.palm) {
          setState(() {
            _progress = fraction;
            _code = 'ok';
            _guide = ZiroCopy.holdStill;
          });
        }
      case CapturedEvent():
        _check(e);
      case ErrorEvent(:final rawCode):
        _fail(ziroCameraErrorCopy(rawCode));
      default:
        break;
    }
  }

  Future<void> _check(CapturedEvent cap) async {
    // The tick shows for a moment while the check is already on its way.
    setState(() => _done = true);
    final diag = ziroScanDiag(prep: _prep, waitMs: _waitMs, captureMs: _captureClock.elapsedMilliseconds, palm: cap.palms.firstOrNull, torch: _torch.on);
    _torch.off().ignore();
    final check = _s.selfCheck(_start!, _device!, cap, diag: diag);
    check.ignore();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted) return;
    setState(() => _step = _S.checking);
    try {
      await _handle(await check);
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _handle(ZiroScanResult r) async {
    switch (r) {
      case ZiroApproved(:final approval):
        await _pay(approval);
      case ZiroPinRequired():
        setState(() {
          _pinAsk = r;
          _message = '';
          _step = _S.pin;
        });
      case ZiroNotFound():
        _fail(ZiroCopy.ownNoMatch);
      case ZiroPinWrong(:final attemptsLeft):
        HapticFeedback.heavyImpact();
        _pinKey.currentState?.reshuffle();
        setState(() {
          _step = _S.pin;
          _message = ZiroCopy.pinWrong(attemptsLeft);
        });
      case ZiroRefused(:final code, :final message):
        if (code == 'RESCAN') {
          _fail(ZiroCopy.rescanFirst, rescan: true);
        } else {
          _fail(ziroRefusedCopy(code, message));
        }
    }
  }

  Future<void> _pin(String pin) async {
    final ask = _pinAsk;
    if (ask == null) return;
    setState(() => _step = _S.checking);
    try {
      await _handle(await _s.selfPin(_start!, _device!, ask.scanId, pin));
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _pay(ZiroApproval a) async {
    setState(() => _step = _S.paying);
    try {
      final p = await _s.api.selfPay(widget.chargeId, a);
      HapticFeedback.mediumImpact();
      if (mounted) {
        setState(() {
          _paid = p;
          _step = _S.paid;
        });
      }
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    TextStyle t(double size, {FontWeight w = FontWeight.w500, Color? c}) =>
        TextStyle(fontFamily: 'Geist', fontSize: size, fontWeight: w, color: c ?? zt.textPrimary);
    Widget body;
    switch (_step) {
      case _S.loading:
      case _S.checking:
      case _S.paying:
        body = Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const ZendLoader(),
            const SizedBox(height: 16),
            Text(_step == _S.paying ? 'Paying…' : (_step == _S.loading ? '' : ZiroCopy.checking), style: t(18)),
          ]),
        );
      case _S.ready:
        body = Column(children: [
          const Spacer(),
          Text(_business, style: t(16, c: zt.textSecondary)),
          const SizedBox(height: 6),
          Text(_amount, style: t(44, w: FontWeight.w700)),
          const Spacer(),
          PrimaryButton(label: ZiroCopy.payWithPalm, onPressed: _go),
        ]);
      case _S.palm:
        body = Column(children: [
          Text('$_amount · $_business', style: t(16, c: zt.textSecondary)),
          const SizedBox(height: 12),
          Expanded(
            child: ZiroScanner(
              preview: ZiroPreview(vision: _s.vision, facing: _facing, onError: (e) => _fail(ziroCameraErrorCopy(e.code))),
              phase: ziroScanPhase(ready: _ready, rawCode: _code, progress: _progress, done: _done),
              progress: _progress,
              topRight: ZiroCameraSwitch(facing: _facing, onPressed: _switching ? null : _switchCamera),
              topLeft: ZiroTorchButton(torch: _torch),
            ),
          ),
          const SizedBox(height: 16),
          Text(_guide, style: t(20, w: FontWeight.w600), textAlign: TextAlign.center),
          const SizedBox(height: 4),
          Text(ZiroCopy.handsLength, style: t(14, c: zt.textSecondary)),
        ]);
      case _S.pin:
        body = Column(children: [
          Text(ZiroCopy.enterPin(_amount, _business), style: t(18), textAlign: TextAlign.center),
          if (_message.isNotEmpty) ...[const SizedBox(height: 8), Text(_message, style: t(14, c: zt.destructive))],
          const Spacer(),
          ZiroPinPad(key: _pinKey, onComplete: _pin),
        ]);
      case _S.paid:
        body = Column(children: [
          const Spacer(),
          Icon(Icons.check_circle, color: zt.accent, size: 72),
          const SizedBox(height: 12),
          Text(ZiroCopy.youPaid, style: t(28, w: FontWeight.w700)),
          Text('${_paid?.amountLabel.isNotEmpty == true ? _paid!.amountLabel : _amount} at $_business', style: t(18)),
          const Spacer(),
          PrimaryButton(label: 'Done', onPressed: () => Navigator.of(context).pop()),
        ]);
      case _S.failed:
        body = Column(children: [
          const Spacer(),
          Text(_message.isEmpty ? ZiroCopy.failed : _message, style: t(20), textAlign: TextAlign.center),
          const Spacer(),
          if (_needsSetUp)
            PrimaryButton(label: 'Set up ZendID', onPressed: _setUp)
          else if (_rescan)
            PrimaryButton(
              label: 'Scan your palms again',
              onPressed: () => pushZendSlide(context, const ZendIdScreen()),
            )
          else if (_business.isNotEmpty)
            PrimaryButton(label: ZiroCopy.tryAgain, onPressed: _go),
          TextButton(onPressed: () => Navigator.of(context).pop(), child: Text('Close', style: t(15))),
        ]);
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        iconTheme: IconThemeData(color: zt.textPrimary),
        title: Text(ZiroCopy.payWithPalm, style: t(17, w: FontWeight.w700)),
      ),
      body: SafeArea(child: Padding(padding: const EdgeInsets.all(24), child: body)),
    );
  }
}
