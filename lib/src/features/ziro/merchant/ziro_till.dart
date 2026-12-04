/// The till (R5, design §5.3): amount → customer view → colour flash → PIN when
/// asked → Paid. The phone faces the customer from "Charge" until "Paid".
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import '../shared/ziro_service.dart';
import '../shared/ziro_study_bundle.dart';
import 'ziro_activity.dart';

enum _Step { amount, tag, starting, palm, flash, checking, pin, settling, paid, notFound, failed }

class ZiroTill extends StatefulWidget {
  const ZiroTill({super.key, required this.svc, required this.merchant, required this.device, required this.config});
  final ZiroService svc;
  final ZiroMerchant merchant;
  final ZiroDeviceRecord device;
  final ZiroConfig config;

  @override
  State<ZiroTill> createState() => _ZiroTillState();
}

class _ZiroTillState extends State<ZiroTill> {
  _Step _step = _Step.amount;
  String _amount = '';
  String _guide = ZiroCopy.holdPalm;
  String _message = '';
  Color _flash = Colors.white;
  ZiroCharge? _charge;
  ZiroChallenge? _challenge;
  ZiroPinRequired? _pinAsk;
  ZiroSettled? _settled;
  /// The customer chose to type their Zend tag (1:1 check of both palms).
  String? _tag;
  final _tagCtl = TextEditingController();
  CapturedEvent? _lastCapture;
  int _scans = 0;
  StreamSubscription<ZiroVisionEvent>? _sub;
  /// Back by default. Only the front camera can do the colour flash; with the back camera
  /// every payment needs the customer's PIN.
  CameraFacing _facing = CameraFacing.back;
  bool _switching = false;
  double _progress = 0;
  final _pinKey = GlobalKey<ZiroPinPadState>();

  String get _currency => DisplayCurrency.isNaira ? 'NGN' : 'USD';
  ZiroService get _svc => widget.svc;

  @override
  void initState() {
    super.initState();
    ZiroCameraPrefs.load(ZiroCameraUse.till).then((f) {
      if (mounted) setState(() => _facing = f);
    }).ignore();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _tagCtl.dispose();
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
      final charge = await _svc.api.createCharge(deviceId: widget.device.deviceId, currency: _currency, value: _amount, customerTag: _tag);
      final ch = await _svc.challenge(charge, widget.device, widget.merchant.payoutAddress);
      _charge = charge;
      _challenge = ch;
      _scans = 0;
      await _startCapture();
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _startCapture() async {
    final ch = _challenge!;
    // Open the chosen camera before capturing, so the capture knows which one it has.
    await _svc.vision.openPreview(facing: _facing);
    _facing = _svc.vision.facing;
    _sub?.cancel();
    _sub = _svc.vision.events.listen(_onEvent);
    setState(() {
      _step = _Step.palm;
      _guide = ZiroCopy.holdPalm;
      _progress = 0;
    });
    // A tag check reads both palms (each must match), then the flash.
    final tag = _tag != null;
    await _svc.vision.startCapture(
      mode: CaptureMode.pay,
      colours: ch.colours,
      colourMs: ch.colourMs,
      allHands: tag,
      // Crops stay on this phone unless the payer opted in to share them (core says so after
      // the payment; they're then sealed to the study and the copies here are dropped).
      samples: true,
      timeout: Duration(seconds: tag ? 40 : 25),
    );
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
        if (_step == _Step.palm) setState(() => _guide = ziroGuideCopy(rawCode));
      case ProgressEvent(:final fraction):
        if (_step == _Step.palm) {
          setState(() {
            _progress = fraction;
            _guide = 'Hold still…';
          });
        }
      case HandDoneEvent():
        if (_step == _Step.palm) {
          setState(() {
            _progress = 0;
            _guide = ZiroCopy.bothPalms;
          });
        }
      case ReadyForFlashEvent():
        _runFlash();
      case CapturedEvent():
        _scan(e);
      case ErrorEvent(:final rawCode):
        _fail(ziroCameraErrorCopy(rawCode));
      default:
        break;
    }
  }

  Future<void> _paint(Color c) async {
    setState(() => _flash = c);
    await WidgetsBinding.instance.endOfFrame;
  }

  /// White first (the neutral reference), then each colour for its slot, telling the
  /// plugin right after each paint so it can line frames up with colours.
  Future<void> _runFlash() async {
    final ch = _challenge!;
    setState(() => _step = _Step.flash);
    await _paint(Colors.white);
    await _svc.vision.flashShown(-1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    for (var i = 0; i < ch.colours.length; i++) {
      await _paint(_hex(ch.colours[i]));
      await _svc.vision.flashShown(i);
      await Future<void>.delayed(Duration(milliseconds: ch.colourMs));
    }
    await _paint(Colors.white);
    if (mounted && _step == _Step.flash) setState(() => _step = _Step.checking);
  }

  static Color _hex(String h) => Color(0xFF000000 | int.parse(h.substring(1), radix: 16));

  Future<void> _scan(CapturedEvent cap) async {
    _lastCapture = cap;
    setState(() => _step = _Step.checking);
    _scans++;
    try {
      final r = await _svc.scan(_charge!, widget.device, _challenge!, cap);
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
        if (_tag != null) {
          // Same words whatever failed (wrong palm, no palm pay, on hold): nothing about the person.
          _fail(ZiroCopy.tagNotFound);
        } else if (retryAllowed && _scans < 2) {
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
    await _svc.vision.stopCapture();
    WakelockPlus.disable().ignore();
    if (c != null && _step != _Step.paid && _step != _Step.settling) {
      _svc.api.cancelCharge(c.chargeId).ignore();
    }
    _reset();
  }

  void _reset() {
    setState(() {
      _step = _Step.amount;
      _amount = '';
      _charge = null;
      _challenge = null;
      _pinAsk = null;
      _settled = null;
      _message = '';
      _tag = null;
      _lastCapture = null; // drops the palm crops
      _tagCtl.clear();
    });
  }

  // ===================== views =====================

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    if (_step == _Step.flash) {
      return ColoredBox(color: _flash, child: const SizedBox.expand());
    }
    final customerFacing = _step != _Step.amount && _step != _Step.tag;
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
              ],
            ),
      body: SafeArea(child: customerFacing ? _customer(context) : (_step == _Step.tag ? _tagView(context) : _amountView(context))),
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
          TextButton(
            onPressed: (double.tryParse(_amount) ?? 0) > 0 ? () => setState(() => _step = _Step.tag) : null,
            child: Text(ZiroCopy.useTag, style: TextStyle(color: zt.textPrimary)),
          ),
        ],
      ),
    );
  }

  /// The customer types their Zend tag; the palm is then checked against that person only.
  Widget _tagView(BuildContext context) {
    final zt = ZendTheme.of(context);
    void go() {
      final t = _tagCtl.text.trim().replaceFirst(RegExp('^@'), '');
      if (t.isEmpty) return;
      _tag = t;
      _charge_();
    }
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Spacer(),
        Text(_amountShown, textAlign: TextAlign.center, style: TextStyle(color: zt.textPrimary, fontSize: 40, fontWeight: FontWeight.w700)),
        const SizedBox(height: 24),
        Text(ZiroCopy.tagTitle, style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(ZiroCopy.tagBody, style: TextStyle(color: zt.textSecondary)),
        const SizedBox(height: 16),
        TextField(
          controller: _tagCtl,
          autofocus: true,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => go(),
          style: TextStyle(color: zt.textPrimary, fontSize: 20),
          decoration: InputDecoration(prefixText: '@', hintText: ZiroCopy.tagHint),
        ),
        const Spacer(),
        PrimaryButton(label: 'Continue', onPressed: go),
        TextButton(
          onPressed: () => setState(() {
            _step = _Step.amount;
            _tagCtl.clear();
          }),
          child: Text('Back', style: TextStyle(color: zt.textPrimary)),
        ),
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
      case _Step.palm:
        middle = Column(mainAxisSize: MainAxisSize.min, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: SizedBox(
              width: 280,
              height: 360,
              child: Stack(fit: StackFit.expand, children: [
                ZiroPreview(
                  vision: _svc.vision,
                  facing: _facing,
                  onError: (e) => _fail(ziroCameraErrorCopy(e.code)),
                ),
                Positioned(
                  top: 10,
                  right: 10,
                  child: ZiroCameraSwitch(facing: _facing, onPressed: _switching ? null : _switchCamera),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: 280,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: _progress, minHeight: 6, backgroundColor: Colors.white24, color: Colors.white),
            ),
          ),
          const SizedBox(height: 14),
          Text(_guide, style: white.copyWith(fontSize: 22, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
          const SizedBox(height: 6),
          Text(ziroCameraNote(_facing, till: true) ?? ZiroCopy.handsLength, style: white.copyWith(color: Colors.white70)),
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
          // Not found by palm alone: a typed tag turns it into a 1:1 check of both palms.
          OutlinedButton(
            onPressed: () {
              _svc.api.cancelCharge(_charge!.chargeId).ignore();
              setState(() {
                _charge = null;
                _challenge = null;
                _step = _Step.tag;
              });
            },
            child: const Text(ZiroCopy.useTag, style: white),
          ),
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
