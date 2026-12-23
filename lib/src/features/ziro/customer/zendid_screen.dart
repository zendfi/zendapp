/// ZendID for customers (R4, R7, R10): the real-person check and paying with your palm in
/// one place. Set up, limits, PIN, pause, delete and payments with "Wasn't me". Opened from
/// the ZendID card at the top of Settings.
///
/// Setting up is two steps: the selfie check (the human badge, which core requires before
/// palms can be added) and then the palms. "Set up ZendID" runs both in a row.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ziro_vision/ziro_vision.dart';

import '../../../core/zend_features.dart';
import '../../../core/zend_format.dart' show formatMoney;
import '../../../core/zend_state.dart';
import '../../../models/api_exceptions.dart' show ApiException;
import '../../../design/zend_primitives.dart';
import '../../../design/zend_settings.dart';
import '../../../design/zend_tokens.dart';
import '../../../navigation/zend_routes.dart';
import '../../../services/sui_transaction_verifier.dart';
import '../../../services/sui_zklogin_service.dart' show PreparedZkLoginSignIn;
import '../../profile/contact_support_screen.dart';
import '../../profile/human_verification_screen.dart';
import '../shared/ziro_api.dart' show ZiroPendingSubmit, ziroRetriedOnce;
import '../shared/ziro_bytes.dart';
import '../shared/ziro_copy.dart';
import '../shared/ziro_models.dart';
import '../shared/ziro_pin_pad.dart';
import '../shared/ziro_pin_rules.dart';
import '../shared/ziro_camera.dart';
import '../shared/ziro_scanner.dart';
import '../shared/ziro_service.dart';
import '../shared/ziro_service_for_model.dart';
import 'palm_study_screen.dart';

/// Bump when counsel changes the consent text.
const kZiroConsentVersion = 'draft-2026-12b';

class ZendIdScreen extends StatefulWidget {
  const ZendIdScreen({super.key});

  @override
  State<ZendIdScreen> createState() => _ZendIdScreenState();
}

class _ZendIdScreenState extends State<ZendIdScreen> {
  ZiroService? _svc;
  ZiroConfig? _config;
  ZiroCustomerStatus? _status;
  List<ZiroCustomerPayment> _payments = const [];

  /// The real-person check: `status` is none, active, needs_recheck, expired or revoked.
  String _humanStatus = 'none';
  String? _error;
  bool _busy = false;

  bool get _human => _humanStatus == 'active';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_svc == null) {
      _svc = ziroServiceFor(ZendScope.of(context));
      _load();
    }
  }

  /// A call's answer or its failure, so calls can run side by side and be read in order.
  Future<({T? value, Object? error})> _settle<T>(Future<T> call) =>
      call.then<({T? value, Object? error})>((v) => (value: v, error: null), onError: (Object e) => (value: null, error: e));

  /// What the screen needs to show itself: the config, the person's status and the selfie check.
  /// These ask together (a weak connection used to pay for each in turn, then show nothing until
  /// the last, and one timeout lost the whole screen), and one that got no answer is asked once
  /// more. The payments list comes after, in the background: it isn't needed to see the screen.
  Future<void> _load() async {
    final svc = _svc!;
    try {
      final cfgCall = _settle(ziroRetriedOnce(() => svc.config(refresh: true)));
      final meCall = _settle(ziroRetriedOnce(() => svc.api.me()));
      final humanCall = ZendFeatures.humanBadge ? _settle(_model.walletService.apiClient.getHumanVerification()) : null;
      final cfg = await cfgCall;
      final cfgError = cfg.error;
      if (cfgError != null) throw cfgError;
      final c = cfg.value!;
      ZiroCustomerStatus? s;
      if (c.enabled) {
        final me = await meCall;
        final meError = me.error;
        if (meError != null) throw meError;
        s = me.value;
      }
      var human = _humanStatus;
      if (humanCall != null) {
        // The palm part still works without it; the row just shows what we knew.
        final h = (await humanCall).value;
        if (h != null) human = h['badge'] == true ? 'active' : (h['status'] as String? ?? 'none');
      }
      if (!mounted) return;
      setState(() {
        _config = c;
        _status = s;
        _humanStatus = human;
        _error = null;
      });
      if (s != null && s.isSetUp) {
        // Someone set up will likely pay or rescan next: load the hand finder now, so the
        // scanner opens ready. Set-up loads its own (with the palm model) from its first screen.
        svc.vision.prepare(palmModel: false).ignore();
        unawaited(_loadPayments());
      } else if (c.enabled && kIsWeb && kZiroEnrolCropsOnly) {
        // About to set up, in a browser: get the hand finder going now, so it is ready by the
        // time they have read the intro, done the selfie check and agreed. Its files are
        // usually stored already (zend_sw_register.js), so this is only starting it up. Only
        // when set-up needs nothing else: with the phone palm model too it's a 29 MB download
        // that someone just looking around shouldn't pay for.
        svc.vision.prepare(palmModel: false).ignore();
      }
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    }
  }

  Future<void> _loadPayments() async {
    try {
      final p = await ziroRetriedOnce(() => _svc!.api.myPayments());
      if (mounted) setState(() => _payments = p);
    } catch (_) {
      // The list is nice to have: it stays as it was, and the next refresh tries again.
    }
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ziroErrorText(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  ZendAppModel get _model => ZendScope.of(context);

  Future<void> _pause(bool paused) => _run(() async {
        if (!paused) await _model.zkLoginService.satisfyStepUp();
        final (_, tx) = await _svc!.api.setPaused(paused);
        if (tx != null) {
          final e = await _svc!.expectation();
          await _svc!.signAndSubmit(tx, 'pause', (b) => verifyZiroPause(b, expectation: e, paused: paused));
        }
      });

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Turn off ZendID?'),
        content: const Text(
          'Your palm details are destroyed and no shop can charge you with your palm. '
          'Your real-person check mark stays. You can set ZendID up again later.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep it')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Turn off')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      final tx = await _svc!.api.deletePrepare();
      final e = await _svc!.expectation();
      await _svc!.signAndSubmit(tx, 'delete', (b) => verifyZiroDelete(b, expectation: e));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ZendID is off and your palm details are gone.')));
      }
    });
  }

  Future<void> _wasntMe(ZiroCustomerPayment p) => _run(() async {
        final tx = await _svc!.api.dispute(p.id);
        if (tx != null) {
          final e = await _svc!.expectation();
          await _svc!.signAndSubmit(tx, 'dispute', (b) => verifyZiroPause(b, expectation: e, paused: true));
        }
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("ZendID is paused. We'll look into this payment and get back to you.")),
          );
        }
      });

  Future<void> _open(Widget screen) async {
    await pushZendSlide(context, screen);
    if (mounted) await _load();
  }

  Future<void> _checkHuman() => _open(const HumanVerificationScreen());

  Future<void> _addPalms() async {
    if (ZendFeatures.humanBadge && !_human) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Do the selfie check first. Then you can add your palms.")),
      );
      return;
    }
    await _open(PalmPayEnrollScreen(svc: _svc!));
  }

  /// "Set up ZendID": the selfie check if it's still needed, then straight on to the palms.
  Future<void> _setUp() async {
    if (ZendFeatures.humanBadge && !_human) {
      await _checkHuman();
      if (!mounted || !_human) return;
    }
    if (_config?.enabled == true) await _open(PalmPayEnrollScreen(svc: _svc!));
  }

  // ── rows ──

  Widget _humanTile() {
    final (String subtitle, String chip, bool cta) = switch (_humanStatus) {
      'active' => ('Your check mark shows next to your name', 'Done', false),
      'needs_recheck' || 'expired' || 'revoked' => ('Check again to bring back your check mark', 'Check again', true),
      _ => ('A quick selfie check. No ID needed.', 'Start', true),
    };
    return ZendSettingsTile(
      icon: PhosphorIconsRegular.sealCheck,
      label: "You're a real person",
      subtitle: subtitle,
      trailing: ZendStatusChip(chip, highlight: cta),
      onTap: _busy ? null : _checkHuman,
    );
  }

  Widget _palmsStepTile() {
    final ready = !ZendFeatures.humanBadge || _human;
    return ZendSettingsTile(
      icon: PhosphorIconsRegular.handPalm,
      label: 'Add your palms',
      subtitle: 'Scan both palms, then choose a PIN and your limits',
      trailing: ZendStatusChip(ready ? 'Start' : 'Step 2', highlight: ready),
      onTap: _busy ? null : _addPalms,
    );
  }

  /// The palm study is separate from ZendID and works while ZendID is off.
  Widget _studyTile() => ZendSettingsTile(
        icon: PhosphorIconsRegular.flask,
        label: 'Palm study',
        subtitle: 'Share images of your palms to help make ZendID better',
        onTap: () => pushZendSlide(context, const PalmStudyScreen()),
      );

  Widget _intro(String title, String body) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: TextStyle(fontFamily: 'Geist', color: zt.textPrimary, fontSize: 26, fontWeight: FontWeight.w700, letterSpacing: -0.6)),
          const SizedBox(height: 8),
          Text(body, style: TextStyle(fontFamily: 'Geist', color: zt.textSecondary, fontSize: 15, height: 1.4)),
        ],
      ),
    );
  }

  List<Widget> _notAvailable() => [
        _intro(
          'ZendID is coming',
          "Paying at shops with your palm isn't ready yet. "
              "${ZendFeatures.humanBadge ? "You can already show you're a real person, and help" : 'Meanwhile you can help'} build it.",
        ),
        ZendSettingsGroup(children: [
          if (ZendFeatures.humanBadge) _humanTile(),
          _studyTile(),
        ]),
      ];

  List<Widget> _notSetUp() {
    final steps = ZendFeatures.humanBadge;
    return [
      _intro(
        'Set up ZendID',
        'At shops that take ZendID, hold up your palm and enter your ZendID PIN to pay from your Zend. '
            'No card, no phone. You choose the limits.',
      ),
      ZendSettingsGroup(
        label: steps ? 'Two quick steps' : null,
        children: [
          if (steps) _humanTile(),
          _palmsStepTile(),
        ],
      ),
      const SizedBox(height: 24),
      PrimaryButton(
        label: steps && !_human ? 'Set up ZendID' : 'Add your palms',
        onPressed: _busy ? null : _setUp,
      ),
      ZendSettingsGroup(label: 'Help build it', children: [_studyTile()]),
    ];
  }

  List<Widget> _setUpBody(ZiroCustomerStatus s, ZiroConfig c) {
    final zt = ZendTheme.of(context);
    return [
      ZendSettingsGroup(
        gap: 0,
        children: [
          ZendSettingsToggle(
            icon: PhosphorIconsRegular.handPalm,
            label: s.isOn ? 'ZendID is on' : (s.pausedReason == 'admin' ? 'ZendID is on hold' : 'ZendID is paused'),
            subtitle: s.isOn
                ? 'Shops can take payments with your palm, within your limits.'
                : (s.pausedReason == 'admin' ? ZiroCopy.onHold : ZiroCopy.paused),
            value: s.isOn,
            // Zend staff lift a hold; the switch can't.
            onChanged: _busy || s.pausedReason == 'admin' ? null : (on) => _pause(!on),
          ),
        ],
      ),
      ZendSettingsGroup(
        label: 'Paying at shops',
        children: [
          ZendSettingsTile(
            icon: PhosphorIconsRegular.gauge,
            label: 'Limits',
            subtitle: 'No PIN up to ${s.noPinMaxLabel} · ${s.perPaymentMaxLabel} a payment · ${s.dailyMaxLabel} a day',
            onTap: _busy ? null : () => _open(PalmPayLimitsScreen(svc: _svc!, status: s, config: c)),
          ),
          ZendSettingsTile(
            icon: PhosphorIconsRegular.scan,
            label: 'Scan your palms again',
            subtitle: 'After an app update, and to pay from your phone with one palm',
            onTap: _busy ? null : () => _open(PalmPayRescanScreen(svc: _svc!)),
          ),
          ZendSettingsTile(
            icon: PhosphorIconsRegular.password,
            label: 'Change ZendID PIN',
            onTap: _busy ? null : () => _open(PalmPayPinChangeScreen(svc: _svc!)),
          ),
        ],
      ),
      ZendSettingsGroup(
        label: 'More',
        children: [
          if (ZendFeatures.humanBadge) _humanTile(),
          _studyTile(),
          ZendSettingsTile(
            icon: PhosphorIconsRegular.trash,
            label: 'Turn off and delete',
            subtitle: 'Destroys your palm details',
            destructive: true,
            onTap: _busy ? null : _delete,
          ),
        ],
      ),
      const SizedBox(height: 24),
      const ZendSettingsLabel('Paid with your palm'),
      const SizedBox(height: 8),
      if (_payments.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text('Payments you make with your palm show here.', style: ZendTextStyles.caption.copyWith(color: zt.textSecondary)),
        )
      else
        ZendSettingsGroup(
          gap: 0,
          children: [
            for (final p in _payments)
              ZendSettingsTile(
                icon: PhosphorIconsRegular.storefront,
                label: '${p.amountLabel} at ${p.merchant}',
                subtitle: '${p.createdAt?.toLocal().toString().substring(0, 16) ?? ''}${p.pinUsed ? ' · PIN used' : ''}',
                trailing: p.disputed
                    ? const ZendStatusChip('Being checked')
                    : TextButton(onPressed: _busy ? null : () => _wasntMe(p), child: const Text("Wasn't me")),
              ),
          ],
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final s = _status;
    final c = _config;
    Widget body;
    if (_error != null) {
      body = ZendErrorState(title: _error!, subtitle: '', onRetry: _load);
    } else if (c == null) {
      body = const Center(child: ZendLoader());
    } else {
      final children = !c.enabled
          ? _notAvailable()
          : (s == null || !s.isSetUp)
              ? _notSetUp()
              : _setUpBody(s, c);
      body = RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 32), children: children),
      );
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        title: Text('ZendID', style: TextStyle(fontFamily: 'Geist', fontWeight: FontWeight.w700, color: zt.textPrimary)),
        iconTheme: IconThemeData(color: zt.textPrimary),
      ),
      body: SafeArea(child: body),
    );
  }
}

// ===================== capture =====================

/// Guides the customer through both palms with the camera, returning the template.
class PalmCaptureView extends StatefulWidget {
  const PalmCaptureView({super.key, required this.svc, required this.face, required this.onCaptured});
  final ZiroService svc;
  final bool face;
  /// The palms, and whether the light was on while they were read (for the enclave's log).
  final void Function(CapturedEvent cap, bool torch) onCaptured;

  @override
  State<PalmCaptureView> createState() => _PalmCaptureViewState();
}

class _PalmCaptureViewState extends State<PalmCaptureView> {
  StreamSubscription<ZiroVisionEvent>? _sub;
  String _guide = 'Show your left palm';
  String? _error;
  CameraFacing? _facing;
  bool _switching = false;
  /// 0..1 for the hand being read; how many hands are done.
  double _progress = 0;
  int _handsDone = 0;
  /// The palm reader is loaded; the last guide code; the tick after a palm.
  bool _ready = false;
  String? _code;
  bool _tick = false;
  late final ZiroTorch _torch = ZiroTorch(widget.svc.vision);
  // The light was on for some of the reading (either hand).
  bool _litAny = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  /// The tick for a moment after each palm.
  void _flashTick() {
    setState(() => _tick = true);
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _tick = false);
    });
  }

  Future<void> _init() async {
    // A face can only be read with the front camera; otherwise the customer's last choice.
    final f = widget.face ? CameraFacing.front : await ZiroCameraPrefs.load(ZiroCameraUse.enroll);
    if (!mounted) return;
    setState(() => _facing = f);
    await _torch.reset(await widget.svc.vision.openPreview(facing: f));
    await _start();
  }

  /// "Try again" after a camera or reading error: the same camera, from the left palm.
  Future<void> _retry() async {
    if (_switching) return;
    setState(() {
      _switching = true;
      _error = null;
      _guide = 'Show your left palm';
      _progress = 0;
      _handsDone = 0;
      _code = null;
      _tick = false;
      _ready = false;
    });
    try {
      await widget.svc.vision.stopCapture();
    } catch (_) {
      // Nothing was running, or it already stopped.
    }
    _litAny = false;
    try {
      await _init();
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  /// Switching starts the capture again from the left palm.
  Future<void> _switch() async {
    final to = ziroOtherCamera(_facing ?? CameraFacing.back);
    setState(() => _switching = true);
    try {
      await widget.svc.vision.stopCapture();
      await _torch.reset(await widget.svc.vision.openPreview(facing: to));
      _litAny = false;
      if (!widget.face) await ZiroCameraPrefs.save(ZiroCameraUse.enroll, to);
      if (!mounted) return;
      setState(() {
        _facing = widget.svc.vision.facing;
        _guide = 'Show your left palm';
        _error = null;
        _progress = 0;
        _handsDone = 0;
        _code = null;
        _tick = false;
      });
      await _start();
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  Future<void> _start() async {
    try {
      // Usually loaded already (started when set-up opened). Meanwhile the camera is on and the
      // scanner says "Getting ready", so the customer can line up their hand.
      await widget.svc.vision.prepare(palmModel: ziroEnrolEmbedsOnPhone);
      if (!mounted) return;
      setState(() => _ready = true);
      _sub?.cancel();
      _sub = widget.svc.vision.events.listen((e) {
        switch (e) {
          case GuideEvent(:final rawCode):
            _torch.guide(rawCode);
            setState(() {
              _code = rawCode;
              // Set-up asks for one hand at a time, so say which palm.
              _guide = rawCode == 'palm_side'
                  ? (_handsDone == 0 ? 'Show the palm of your left hand' : 'Show the palm of your right hand')
                  : ziroGuideCopy(rawCode);
            });
          case ProgressEvent(:final fraction):
            if (_torch.on) _litAny = true;
            setState(() {
              _progress = fraction;
              _code = 'ok';
              _guide = 'Hold still, reading your palm…';
            });
          case HandDoneEvent(:final hand):
            setState(() {
              _handsDone++;
              _progress = 0;
              _code = null;
              _guide = hand == Hand.left ? 'Left palm done. Now show your right palm' : 'Both palms done';
            });
            _flashTick();
          case CapturedEvent():
            setState(() => _tick = true);
            _torch.off().ignore();
            widget.onCaptured(e, _litAny);
          case ErrorEvent(:final rawCode):
            setState(() => _error = ziroCameraErrorCopy(rawCode));
          default:
            break;
        }
      });
      // The 6 sharpest crops of each hand go, sealed, to the enclave, which reads them into this
      // person's palm details ([kZiroEnrolCrops]) and keeps no pictures.
      await widget.svc.vision.startCapture(
        mode: CaptureMode.enroll,
        face: widget.face,
        claheCrops: kZiroEnrolCrops,
        embed: ziroEnrolEmbedsOnPhone,
        timeout: const Duration(seconds: 60),
      );
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _torch.off().ignore();
    widget.svc.vision.stopCapture().ignore();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final facing = _facing;
    final note = facing == null ? null : ziroCameraNote(facing, face: widget.face);
    return Column(children: [
      Expanded(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: facing == null
              ? const ColoredBox(color: Colors.black, child: SizedBox.expand())
              : ZiroScanner(
                  preview: ZiroPreview(
                    vision: widget.svc.vision,
                    facing: facing,
                    onError: (e) => setState(() => _error = ziroCameraErrorCopy(e.code)),
                  ),
                  phase: ziroScanPhase(ready: _ready, rawCode: _code, progress: _progress, done: _tick),
                  progress: _progress,
                  topRight: ZiroCameraSwitch(facing: facing, onPressed: _switching ? null : _switch),
                  topLeft: ZiroTorchButton(torch: _torch),
                ),
        ),
      ),
      const SizedBox(height: 12),
      ZiroCaptureProgress(handsDone: _handsDone, hands: 2, progress: _progress),
      const SizedBox(height: 12),
      Text(_error ?? _guide, style: TextStyle(color: _error != null ? zt.destructive : zt.textPrimary, fontSize: 20), textAlign: TextAlign.center),
      const SizedBox(height: 4),
      Text(note ?? ZiroCopy.handsLength, style: TextStyle(color: zt.textSecondary)),
      if (_error != null) TextButton(onPressed: _switching ? null : _retry, child: const Text(ZiroCopy.tryAgain)),
    ]);
  }
}

// ===================== enrollment =====================

/// The order is deliberate: the PIN comes before the scan, and the scan is sent as soon as it's
/// taken ([_E.checking]). A palm that is already set up on another account, or a scan that isn't
/// clear, is found right then, not after the limits screen, and neither costs a second PIN.
enum _E { consent, pin, confirmPin, capture, checking, limits, saving, duplicate, restart }

/// A scan receipt is good for 30 minutes at the enclave; asking again before that avoids
/// sending the palms twice.
const _kReceiptFresh = Duration(minutes: 25);

class PalmPayEnrollScreen extends StatefulWidget {
  const PalmPayEnrollScreen({super.key, required this.svc});
  final ZiroService svc;

  @override
  State<PalmPayEnrollScreen> createState() => _PalmPayEnrollScreenState();
}

class _PalmPayEnrollScreenState extends State<PalmPayEnrollScreen> {
  _E _step = _E.consent;

  @override
  void initState() {
    super.initState();
    // Load the palm reader while they read the consent screen.
    widget.svc.vision.prepare(palmModel: ziroEnrolEmbedsOnPhone).ignore();
    // And get "Confirm it's you" ready, for the browser's sake (see [_begin]).
    if (kIsWeb) unawaited(_warmStepUp());
  }

  @override
  void dispose() {
    // Holds a live key, so it is never just dropped.
    _stepUp?.dispose();
    _stepUp = null;
    super.dispose();
  }

  bool _agree = false;
  bool _face = false;
  bool _needsBadge = false;

  /// Set when the last try sent the transaction and it hadn't finished (see [ZiroPendingSubmit]).
  Future<(String, ZiroCustomerStatus?)> Function()? _finish;
  ZiroEnrollStart? _start;
  CapturedEvent? _cap;
  bool _capLit = false;
  /// Kept until ZendID is on (or the person starts over): a retry after a failed finish needs it,
  /// and without it the enclave refuses the scan with NEED_PIN and the person goes round again.
  String? _pin;
  String? _error;
  ZiroLimits? _limits;

  /// The enclave's receipt for the scan, and when it came. With it the finish can be tried again
  /// without sending the palms again.
  ZiroReceipt? _receipt;
  DateTime? _receiptAt;

  /// Taps on "Confirm it's you" are ignored while one is running. Without this a second tap
  /// opened a second Google window over the first, and the two answers got mixed up.
  bool _busy = false;
  bool _warming = false;
  PreparedZkLoginSignIn? _stepUp;

  /// Web only: gets the session that "Confirm it's you" uses ready before the tap. A browser only
  /// opens Google's window while the tap that asked for it is fresh, and getting a session takes a
  /// network round trip, so it can't happen after the tap (the window is blocked, and on Safari it
  /// never answers). Same reason sign-in does this (`WelcomeScreen`).
  Future<void> _warmStepUp() async {
    if (_warming) return;
    if (mounted) setState(() => _warming = true);
    try {
      final prepared = await ZendScope.read(context).zkLoginService.prepareStepUp();
      if (!mounted) {
        prepared.dispose();
        return;
      }
      _stepUp?.dispose();
      _stepUp = prepared;
    } catch (error) {
      // The button says "getting ready" and the next tap tries again. It never falls back to
      // starting one inside the tap, which is what failed.
      debugPrint('ZendID confirm-it\'s-you pre-warm failed: $error');
    } finally {
      if (mounted) setState(() => _warming = false);
    }
  }

  Future<void> _begin() async {
    if (_busy) return;
    final zk = ZendScope.of(context).zkLoginService;

    PreparedZkLoginSignIn? prepared;
    if (kIsWeb) {
      prepared = _stepUp;
      _stepUp = null;
      if (prepared == null || !prepared.isUsable) {
        prepared?.dispose();
        unawaited(_warmStepUp());
        setState(() => _error = 'Almost ready. Tap again in a second.');
        return;
      }
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await zk.satisfyStepUp(prepared: prepared);
      final s = await widget.svc.api.enrollStart(consentVersion: kZiroConsentVersion, faceOptIn: _face);
      final cfg = await widget.svc.config();
      if (!mounted) return;
      setState(() {
        _start = s;
        _limits = cfg.defaults;
        _step = _E.pin;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = ziroErrorText(e);
          // The real-person check is missing or ran out: the message alone is a dead end.
          _needsBadge = e is ApiException && e.errorCode == 'HUMAN_BADGE_REQUIRED';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        // The session was used up, so a retry needs a new one.
        if (kIsWeb && _step == _E.consent) unawaited(_warmStepUp());
      }
    }
  }

  void _firstPin(String pin) {
    final problem = ziroPinProblem(pin);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _pin = pin;
      _error = null;
      _step = _E.confirmPin;
    });
  }

  void _secondPin(String pin) {
    if (pin != _pin) {
      setState(() {
        _pin = null;
        _error = "Those PINs didn't match. Start again.";
        _step = _E.pin;
      });
      return;
    }
    setState(() {
      _error = null;
      _step = _E.capture;
    });
  }

  /// Everything back to the first screen: a new "Confirm it's you", a new scan, a new PIN.
  void _startOver() {
    _stepUp?.dispose();
    _stepUp = null;
    setState(() {
      _start = null;
      _cap = null;
      _pin = null;
      _receipt = null;
      _receiptAt = null;
      _finish = null;
      _error = null;
      _step = _E.consent;
    });
    if (kIsWeb) unawaited(_warmStepUp());
  }

  /// Sends the scan, sealed, to the enclave and keeps its receipt.
  Future<ZiroReceipt> _sendScan() async {
    final cap = _cap!, start = _start!;
    final palms = ziroPalmsPayload(cap);
    final receipt = await widget.svc.sendRecord(start, {
      'model_version': cap.modelVersion,
      'palms': ?palms,
      'crops': [for (final p in cap.palms) if (p.crops.isNotEmpty) {'hand': p.hand.name, 'crops': p.crops}],
      'geometry': cap.geometry,
      'face': cap.face,
      'pin': _pin,
      'diag': ziroEnrolDiag(cap, torch: _capLit),
    });
    _receipt = receipt;
    _receiptAt = DateTime.now();
    return receipt;
  }

  /// Where an error from sending the scan leads. Null: stay and show it with "Try again".
  /// Returns true when it moved the person somewhere else.
  bool _routeScanError(Object e) {
    final code = e is ZiroException ? e.code : null;
    if (code == 'DUPLICATE_PALM') {
      setState(() => _step = _E.duplicate);
      return true;
    }
    if (code == 'EXPIRED') {
      setState(() => _step = _E.restart);
      return true;
    }
    if (code == 'WEAK_PIN') {
      setState(() {
        _pin = null;
        _error = (e as ZiroException).message;
        _step = _E.pin;
      });
      return true;
    }
    if (code == 'SCAN_UNCLEAR') {
      // Nothing was saved and the same scan would be refused again, so scan again. The PIN and the
      // confirmation from Google still stand.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text((e as ZiroException).message)));
      setState(() {
        _cap = null;
        _error = null;
        _step = _E.capture;
      });
      return true;
    }
    return false;
  }

  /// Right after the scan: sends it and checks it's clear and not already someone else's.
  Future<void> _check() async {
    setState(() {
      _step = _E.checking;
      _error = null;
    });
    try {
      await _sendScan();
      if (!mounted) return;
      setState(() => _step = _E.limits);
    } catch (e) {
      if (!mounted) return;
      if (_routeScanError(e)) return;
      setState(() => _error = ziroErrorText(e));
    }
  }

  Future<void> _save() async {
    final limits = _limits!;
    // The transaction was sent but hadn't finished the last time: send the same one again. Going
    // through the set-up again from here could open a second account.
    final finish = _finish;
    _finish = null;
    setState(() {
      _step = _E.saving;
      _error = null;
    });
    try {
      if (finish != null) {
        await finish();
      } else {
        final kept = _receipt, at = _receiptAt;
        final fresh = kept != null && at != null && DateTime.now().difference(at) <= _kReceiptFresh;
        // Normally the receipt from the scan check. After a long pause on the limits screen, the
        // scan goes again (the PIN and palms were kept for this).
        final receipt = fresh ? kept : await _sendScan();
        final tx = await widget.svc.api.enrollPrepare(receipt: receipt, limits: limits);
        final e = await widget.svc.expectation();
        await widget.svc.signAndSubmit(
          tx,
          'enroll',
          (b) => verifyZiroEnroll(
            b,
            expectation: e,
            perPaymentMax: limits.perPaymentMax,
            noPinMax: limits.noPinMax,
            dailyMax: limits.dailyMax,
            commitment: zUnhex(receipt.commitmentHex),
          ),
        );
      }
      _pin = null;
      _receipt = null;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('ZendID is on')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      if (e is ZiroPendingSubmit) _finish = e.retry;
      // A receipt core or the enclave no longer accepts: the next try sends the scan again.
      if (e is ApiException && e.errorCode == 'BAD_RECEIPT') _receipt = null;
      if (_routeScanError(e)) return;
      setState(() {
        _error = ziroErrorText(e);
        _step = _E.limits;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget body;
    switch (_step) {
      case _E.consent:
        body = ListView(children: [
          Text('Before you start', style: TextStyle(color: zt.textPrimary, fontSize: 26, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          // DRAFT for counsel review (R13.3). Replace with approved text and bump kZiroConsentVersion.
          Text(
            '• We read the lines of both palms with your camera and turn them into numbers. A few pictures of each palm go, locked, to Zend\'s secure matching system, which reads them once and deletes them. Pictures are never kept.\n'
            '• Those numbers are locked so only Zend\'s secure matching system can read them, and kept until you turn ZendID off.\n'
            '• Turning ZendID off destroys them for good.\n'
            '• You set the limits. Shops can never take more than you allow.\n'
            '• You can also add your face to make matching more accurate. This is optional.',
            style: TextStyle(color: zt.textPrimary, fontSize: 15, height: 1.5),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('I agree to Zend reading my palms for ZendID'),
            value: _agree,
            onChanged: (v) => setState(() => _agree = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Also use my face (optional)'),
            value: _face,
            onChanged: (v) => setState(() => _face = v),
          ),
          if (_error != null) Text(_error!, style: TextStyle(color: zt.destructive)),
          if (_needsBadge)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => pushZendSlide(context, const HumanVerificationScreen()),
                child: const Text('Do the selfie check'),
              ),
            ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: 'Confirm it\'s you and continue',
            // Also busy while getting ready, so the usual case is a short wait, not an error.
            isLoading: _busy || _warming,
            onPressed: _agree ? _begin : null,
          ),
        ]);
      case _E.pin:
      case _E.confirmPin:
        body = Column(children: [
          Text(_step == _E.pin ? 'Choose a 4-digit ZendID PIN' : 'Enter it again',
              style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text('This is only for paying with your palm. Don\'t use your Zend PIN.', style: TextStyle(color: zt.textSecondary)),
          if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: TextStyle(color: zt.destructive))],
          const Spacer(),
          ZiroPinPad(key: ValueKey(_step), shuffle: false, onComplete: _step == _E.pin ? _firstPin : _secondPin),
        ]);
      case _E.capture:
        body = PalmCaptureView(
          svc: widget.svc,
          face: _face,
          onCaptured: (c, lit) {
            _cap = c;
            _capLit = lit;
            unawaited(_check());
          },
        );
      case _E.checking:
        body = Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_error == null) ...[
            const Center(child: ZendLoader()),
            const SizedBox(height: 20),
            Text('Checking your palms…',
                textAlign: TextAlign.center, style: TextStyle(color: zt.textPrimary, fontSize: 20, fontWeight: FontWeight.w600)),
          ] else ...[
            Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: zt.destructive, fontSize: 16)),
            const SizedBox(height: 20),
            // The scan and the PIN are kept, so this doesn't ask for either again.
            PrimaryButton(label: ZiroCopy.tryAgain, onPressed: _check),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => setState(() {
                _cap = null;
                _error = null;
                _step = _E.capture;
              }),
              child: const Text('Scan again'),
            ),
          ],
        ]);
      case _E.duplicate:
        body = Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(ZiroCopy.duplicatePalmTitle,
              textAlign: TextAlign.center, style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          Text(ZiroCopy.duplicatePalmHelp,
              textAlign: TextAlign.center, style: TextStyle(color: zt.textSecondary, fontSize: 15, height: 1.5)),
          const SizedBox(height: 24),
          PrimaryButton(
            label: 'Contact support',
            onPressed: () => pushZendSlide(context, const ContactSupportScreen()),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        ]);
      case _E.restart:
        body = Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('That took too long',
              textAlign: TextAlign.center, style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          Text('For your safety, set-up has to finish within 15 minutes. Nothing was saved. Start again and it will be quick.',
              textAlign: TextAlign.center, style: TextStyle(color: zt.textSecondary, fontSize: 15, height: 1.5)),
          const SizedBox(height: 24),
          PrimaryButton(label: 'Start again', onPressed: _startOver),
        ]);
      case _E.limits:
      case _E.saving:
        body = _LimitsEditor(
          config: widget.svc,
          limits: _limits!,
          error: _error,
          busy: _step == _E.saving,
          onChanged: (l) => setState(() => _limits = l),
          onSave: _save,
          saveLabel: 'Turn on ZendID',
        );
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(backgroundColor: zt.bgPrimary, elevation: 0, iconTheme: IconThemeData(color: zt.textPrimary)),
      body: SafeArea(child: Padding(padding: const EdgeInsets.all(24), child: body)),
    );
  }
}

// ===================== limits =====================

class _LimitsEditor extends StatelessWidget {
  const _LimitsEditor({
    required this.config,
    required this.limits,
    required this.onChanged,
    required this.onSave,
    required this.saveLabel,
    this.error,
    this.busy = false,
  });
  final ZiroService config;
  final ZiroLimits limits;
  final ValueChanged<ZiroLimits> onChanged;
  final VoidCallback onSave;
  final String saveLabel;
  final String? error;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final ceiling = config.cachedConfig?.noPinCeiling ?? limits.perPaymentMax;
    double usd(BigInt b) => b.toDouble() / 1000000;
    BigInt base(double v) => BigInt.from((v * 100).round()) * BigInt.from(10000);
    Widget slider(String label, BigInt value, double max, ValueChanged<double> set) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$label: ${formatMoney(usd(value))}', style: TextStyle(color: zt.textPrimary)),
            Slider(value: usd(value).clamp(0, max), max: max, divisions: (max * 4).round().clamp(1, 400), onChanged: busy ? null : set),
          ],
        );
    final perMax = usd(limits.dailyMax);
    return ListView(children: [
      Text('Your limits', style: TextStyle(color: zt.textPrimary, fontSize: 26, fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      Text('Shops can never take more than these.', style: TextStyle(color: zt.textSecondary)),
      const SizedBox(height: 16),
      slider('Pay without PIN up to', limits.noPinMax, usd(ceiling < limits.perPaymentMax ? ceiling : limits.perPaymentMax),
          (v) => onChanged(limits.copyWith(noPinMax: base(v)))),
      slider('Most for one payment', limits.perPaymentMax, perMax, (v) {
        final p = base(v);
        onChanged(limits.copyWith(perPaymentMax: p, noPinMax: limits.noPinMax > p ? p : limits.noPinMax));
      }),
      slider('Most in a day', limits.dailyMax, (usd(config.cachedConfig?.defaults.dailyMax ?? limits.dailyMax) * 4).clamp(1, 10000), (v) {
        final d = base(v);
        final p = limits.perPaymentMax > d ? d : limits.perPaymentMax;
        onChanged(limits.copyWith(dailyMax: d, perPaymentMax: p, noPinMax: limits.noPinMax > p ? p : limits.noPinMax));
      }),
      if (error != null) Text(error!, style: TextStyle(color: zt.destructive)),
      const SizedBox(height: 16),
      PrimaryButton(label: saveLabel, isLoading: busy, onPressed: busy ? null : onSave),
    ]);
  }
}

class PalmPayLimitsScreen extends StatefulWidget {
  const PalmPayLimitsScreen({super.key, required this.svc, required this.status, required this.config});
  final ZiroService svc;
  final ZiroCustomerStatus status;
  final ZiroConfig config;

  @override
  State<PalmPayLimitsScreen> createState() => _PalmPayLimitsScreenState();
}

class _PalmPayLimitsScreenState extends State<PalmPayLimitsScreen> {
  late ZiroLimits _limits = widget.status.limits;
  bool _busy = false;
  String? _error;

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final tx = await widget.svc.api.limitsPrepare(_limits);
      final e = await widget.svc.expectation();
      await widget.svc.signAndSubmit(
        tx,
        'limits',
        (b) => verifyZiroLimits(
          b,
          expectation: e,
          perPaymentMax: _limits.perPaymentMax,
          noPinMax: _limits.noPinMax,
          dailyMax: _limits.dailyMax,
          currentDailyMax: widget.status.limits.dailyMax,
        ),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(backgroundColor: zt.bgPrimary, elevation: 0, iconTheme: IconThemeData(color: zt.textPrimary)),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: _LimitsEditor(
            config: widget.svc,
            limits: _limits,
            error: _error,
            busy: _busy,
            onChanged: (l) => setState(() => _limits = l),
            onSave: _save,
            saveLabel: 'Save limits',
          ),
        ),
      ),
    );
  }
}

// ===================== PIN change =====================

/// Replaces the palm scan (e.g. after a new palm model) and keeps the PIN and limits: the
/// same record update as a PIN change, with palms instead of a PIN.
class PalmPayRescanScreen extends StatefulWidget {
  const PalmPayRescanScreen({super.key, required this.svc});
  final ZiroService svc;

  @override
  State<PalmPayRescanScreen> createState() => _PalmPayRescanScreenState();
}

class _PalmPayRescanScreenState extends State<PalmPayRescanScreen> {
  ZiroEnrollStart? _start;
  String? _error;
  bool _saving = false;

  /// Set when the last try sent the transaction and it hadn't finished (see [ZiroPendingSubmit]).
  Future<(String, ZiroCustomerStatus?)> Function()? _finish;

  /// Sends the same transaction again, rather than scanning and setting everything up once more.
  Future<void> _finishPending() async {
    final finish = _finish;
    if (finish == null) return;
    _finish = null;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await finish();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Your palms are updated')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      if (e is ZiroPendingSubmit) _finish = e.retry;
      setState(() {
        _error = ziroErrorText(e);
        _saving = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    // Load the palm reader while they confirm it's them.
    widget.svc.vision.prepare(palmModel: ziroEnrolEmbedsOnPhone).ignore();
    _begin();
  }

  Future<void> _begin() async {
    try {
      await ZendScope.of(context).zkLoginService.satisfyStepUp();
      final s = await widget.svc.api.pinStart();
      if (mounted) setState(() => _start = s);
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    }
  }

  Future<void> _save(CapturedEvent cap, bool lit) async {
    final start = _start!;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final palms = ziroPalmsPayload(cap);
      final receipt = await widget.svc.sendRecord(start, {
        'model_version': cap.modelVersion,
        'palms': ?palms,
        'crops': [for (final p in cap.palms) if (p.crops.isNotEmpty) {'hand': p.hand.name, 'crops': p.crops}],
        'geometry': cap.geometry,
        'face': null,
        'diag': ziroEnrolDiag(cap, torch: lit),
      }, update: true);
      final tx = await widget.svc.api.commitmentPrepare(receipt);
      final e = await widget.svc.expectation();
      await widget.svc.signAndSubmit(tx, 'commitment', (b) => verifyZiroCommitment(b, expectation: e, commitment: zUnhex(receipt.commitmentHex)));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Your palms are updated')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      if (e is ZiroException && e.code == 'SCAN_UNCLEAR') {
        // Nothing was saved and the current palms stay as they were. Scan again with the same
        // confirmation: it is still good.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
        setState(() => _saving = false);
        return;
      }
      if (e is ZiroPendingSubmit) {
        // Keep the confirmation: the retry sends what was already sent.
        _finish = e.retry;
        setState(() {
          _error = ziroErrorText(e);
          _saving = false;
        });
        return;
      }
      setState(() {
        _error = ziroErrorText(e);
        _saving = false;
        _start = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget body;
    if (_error != null) {
      body = ZendErrorState(title: _error!, subtitle: '', onRetry: () {
        if (_finish != null) {
          _finishPending();
          return;
        }
        setState(() => _error = null);
        _begin();
      });
    } else if (_start == null || _saving) {
      body = const Center(child: ZendLoader());
    } else {
      body = Padding(
        padding: const EdgeInsets.all(16),
        child: PalmCaptureView(svc: widget.svc, face: false, onCaptured: _save),
      );
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        title: Text('Scan your palms again', style: TextStyle(color: zt.textPrimary)),
        iconTheme: IconThemeData(color: zt.textPrimary),
      ),
      body: SafeArea(child: body),
    );
  }
}

class PalmPayPinChangeScreen extends StatefulWidget {
  const PalmPayPinChangeScreen({super.key, required this.svc});
  final ZiroService svc;

  @override
  State<PalmPayPinChangeScreen> createState() => _PalmPayPinChangeScreenState();
}

class _PalmPayPinChangeScreenState extends State<PalmPayPinChangeScreen> {
  String? _first;
  String? _error;
  bool _busy = false;

  Future<void> _entered(String pin) async {
    if (_first == null) {
      final p = ziroPinProblem(pin);
      setState(() {
        _error = p;
        if (p == null) _first = pin;
      });
      return;
    }
    if (pin != _first) {
      setState(() {
        _first = null;
        _error = "Those PINs didn't match. Start again.";
      });
      return;
    }
    setState(() => _busy = true);
    try {
      await ZendScope.of(context).zkLoginService.satisfyStepUp();
      final start = await widget.svc.api.pinStart();
      final receipt = await widget.svc.sendRecord(start, {'model_version': 'unchanged', 'pin': pin}, update: true);
      final tx = await widget.svc.api.commitmentPrepare(receipt);
      final e = await widget.svc.expectation();
      await widget.svc.signAndSubmit(tx, 'commitment', (b) => verifyZiroCommitment(b, expectation: e, commitment: zUnhex(receipt.commitmentHex)));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Your ZendID PIN is changed')));
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = ziroErrorText(e);
          _first = null;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(backgroundColor: zt.bgPrimary, elevation: 0, iconTheme: IconThemeData(color: zt.textPrimary)),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(children: [
            Text(_first == null ? 'New ZendID PIN' : 'Enter it again',
                style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
            if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: TextStyle(color: zt.destructive))],
            const Spacer(),
            if (_busy) const ZendLoader() else ZiroPinPad(key: ValueKey(_first == null), shuffle: false, onComplete: _entered),
          ]),
        ),
      ),
    );
  }
}
