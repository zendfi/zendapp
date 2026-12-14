/// The palm study (self-serve): people choose to share images of their palms
/// to help train palm pay. Separate from palm pay itself; joining doesn't turn
/// palm pay on. Images are locked on the phone so only the research team can
/// open them, then sent straight to storage (Zend's servers never see them).
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:ziro_vision/ziro_vision.dart';

import '../../../core/zend_state.dart';
import '../../../design/zend_primitives.dart';
import '../../../design/zend_tokens.dart';
import '../shared/ziro_bytes.dart';
import '../shared/ziro_camera.dart';
import '../shared/ziro_copy.dart';
import '../shared/ziro_hpke.dart';
import '../shared/ziro_service.dart';
import '../shared/ziro_service_for_model.dart';
import '../shared/ziro_study_bundle.dart';

/// DRAFT for counsel and ethics review. Must match `ZIRO_STUDY_CONSENT_VERSION`
/// on the server; change both together when the text changes.
const kZiroStudyConsentVersion = 'study-draft-2026-11';

const _consentText = [
  'What this is. Zend is building palm pay: paying at a shop by holding up your palm. '
      'To make it accurate and fair for everyone, we need images of real palms from many people.',
  'What we collect. Close-up images of both palms (the inside of your hand), taken with your phone camera. '
      'If you agree below, also a close-up of your face, and a short clip of your palm while the screen flashes colours. '
      'We also record your phone model and the lighting you choose, and, only if you tell us, your skin tone.',
  'What we don\'t collect. Your name, phone number or account details never go with the images. '
      'They are labelled with a random code. Only Zend\'s records can link that code to you, and the research team never sees that link.',
  'How it\'s protected. Images are locked on your phone before they are sent, so only the Zend research team can open them. '
      'Zend\'s servers store them but can\'t look at them.',
  'How it\'s used. Only to build and test palm pay\'s palm and face matching and its check that a real hand is there. '
      'Never sold, never used for advertising, never used to find out who you are.',
  'How long. We keep the images for up to 2 years, then delete them.',
  'Leaving. You can leave at any time here, and we delete your images. '
      'A model already trained can\'t forget what it learned, but your images won\'t be used again. '
      'Deleting your Zend account also deletes your images.',
  'It\'s up to you. Joining is optional and doesn\'t change anything else in Zend. You need to be 18 or older.',
];

class PalmStudyScreen extends StatefulWidget {
  const PalmStudyScreen({super.key});

  @override
  State<PalmStudyScreen> createState() => _PalmStudyScreenState();
}

class _PalmStudyScreenState extends State<PalmStudyScreen> {
  ZiroService? _svc;
  Map<String, dynamic>? _status;
  String? _error;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_svc == null) {
      _svc = ziroServiceFor(ZendScope.of(context));
      _load();
    }
  }

  Future<void> _load() async {
    try {
      final s = await _svc!.api.studyStatus();
      if (mounted) {
        setState(() {
          _status = s;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    }
  }

  Map<String, dynamic>? get _me => _status?['me'] is Map ? Map<String, dynamic>.from(_status!['me'] as Map) : null;

  Future<void> _leave() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Leave the palm study?'),
        content: const Text('We delete every image you sent. You can join again later.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Stay')),
          TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Leave and delete')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final r = await _svc!.api.studyLeave();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(r['still_deleting'] == true
            ? "You've left the study. Your images are being deleted."
            : "You've left the study and your images are deleted."),
      ));
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(ziroErrorText(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startSession() async {
    final me = _me!;
    final done = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => _StudySession(
        svc: _svc!,
        participantId: me['participant_id'] as String,
        allowFace: me['face'] == true,
        allowFlash: me['flash'] == true,
        publicKeyB64: _status!['public_key'] as String,
        maxBytes: (_status!['max_bytes'] as num?)?.toInt() ?? 16 << 20,
      ),
    ));
    if (done == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Thank you. Your session is sent.')));
    }
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget body;
    final s = _status;
    if (_error != null) {
      body = ZendErrorState(title: _error!, subtitle: '', onRetry: _load);
    } else if (s == null) {
      body = const Center(child: ZendLoader());
    } else if (s['enabled'] != true) {
      body = const ZendErrorState(title: "The palm study isn't open right now", subtitle: 'Check back soon.');
    } else if (_me == null) {
      body = _Join(svc: _svc!, consentVersion: s['consent_version'] as String? ?? '', onJoined: _load);
    } else {
      final me = _me!;
      final doneCount = (me['sessions_done'] as num?)?.toInt() ?? 0;
      final wanted = (s['sessions_wanted'] as num?)?.toInt() ?? 2;
      body = ListView(padding: const EdgeInsets.all(24), children: [
        Text("You're in the palm study", style: TextStyle(color: zt.textPrimary, fontSize: 26, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text(
          doneCount >= wanted
              ? 'You\'ve done $doneCount sessions. Thank you. More sessions on other days still help.'
              : 'Session ${doneCount + 1} of $wanted. Each session takes about 2 minutes, on a different day.',
          style: TextStyle(color: zt.textSecondary, fontSize: 15),
        ),
        const SizedBox(height: 32),
        if (me['can_start'] == true)
          PrimaryButton(label: "Start today's session", onPressed: _busy ? null : _startSession)
        else
          Text(
            me['done_today'] == true ? 'Thanks for today. Come back tomorrow for your next session.' : "You've done every session. Thank you.",
            style: TextStyle(color: zt.textPrimary, fontSize: 15),
          ),
        const SizedBox(height: 24),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Help improve ZendID'),
          subtitle: const Text(
            'Also share the palm images from payments you confirm with your PIN or @name, '
            'at most once a day. They go to the study the same way, and leaving the study deletes them too.',
          ),
          value: me['share_payment_scans'] == true,
          onChanged: _busy
              ? null
              : (on) async {
                  setState(() => _busy = true);
                  try {
                    await _svc!.api.studySetPaymentScans(on);
                    await _load();
                  } catch (e) {
                    if (mounted) setState(() => _error = ziroErrorText(e));
                  } finally {
                    if (mounted) setState(() => _busy = false);
                  }
                },
        ),
        const SizedBox(height: 16),
        TextButton(
          onPressed: _busy ? null : _leave,
          child: Text('Leave the study and delete my images', style: TextStyle(color: zt.destructive)),
        ),
      ]);
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        title: Text('Palm study', style: TextStyle(color: zt.textPrimary)),
        iconTheme: IconThemeData(color: zt.textPrimary),
      ),
      body: SafeArea(child: body),
    );
  }
}

// ===================== join =====================

class _Join extends StatefulWidget {
  const _Join({required this.svc, required this.consentVersion, required this.onJoined});
  final ZiroService svc;
  final String consentVersion;
  final VoidCallback onJoined;

  @override
  State<_Join> createState() => _JoinState();
}

class _JoinState extends State<_Join> {
  bool _adult = false;
  bool _agree = false;
  bool _face = false;
  bool _flash = false;
  bool _busy = false;
  String? _error;

  Future<void> _join() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.svc.api.studyJoin(consentVersion: widget.consentVersion, adult: _adult, face: _face, flash: _flash);
      widget.onJoined();
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    // The app's text must be the text the server expects people to have read.
    final mismatch = widget.consentVersion != kZiroStudyConsentVersion;
    return ListView(padding: const EdgeInsets.all(24), children: [
      Text('Help build ZendID', style: TextStyle(color: zt.textPrimary, fontSize: 26, fontWeight: FontWeight.w700)),
      const SizedBox(height: 16),
      for (final p in _consentText) ...[
        Text(p, style: TextStyle(color: zt.textPrimary, fontSize: 15, height: 1.4)),
        const SizedBox(height: 12),
      ],
      const Divider(),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Also share a close-up of my face'),
        subtitle: const Text('Helps ZendID tell people apart when palms look alike'),
        value: _face,
        onChanged: (v) => setState(() => _face = v),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Also share a flash clip of my palm'),
        subtitle: const Text('Helps ZendID check a real hand is there'),
        value: _flash,
        onChanged: (v) => setState(() => _flash = v),
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text("I'm 18 or older"),
        value: _adult,
        onChanged: (v) => setState(() => _adult = v ?? false),
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text("I've read this and agree to share images of my palms"),
        value: _agree,
        onChanged: (v) => setState(() => _agree = v ?? false),
      ),
      if (mismatch)
        Text('Update the Zend app to join the palm study.', style: TextStyle(color: zt.destructive)),
      if (_error != null) Text(_error!, style: TextStyle(color: zt.destructive)),
      const SizedBox(height: 16),
      PrimaryButton(
        label: 'Join the palm study',
        isLoading: _busy,
        onPressed: _adult && _agree && !_busy && !mismatch ? _join : null,
      ),
    ]);
  }
}

// ===================== session =====================

enum _S { about, palms, flashIntro, flash, sending, failed }

class _StudySession extends StatefulWidget {
  const _StudySession({
    required this.svc,
    required this.participantId,
    required this.allowFace,
    required this.allowFlash,
    required this.publicKeyB64,
    required this.maxBytes,
  });
  final ZiroService svc;
  final String participantId;
  final bool allowFace;
  final bool allowFlash;
  final String publicKeyB64;
  final int maxBytes;

  @override
  State<_StudySession> createState() => _StudySessionState();
}

class _StudySessionState extends State<_StudySession> {
  _S _step = _S.about;
  String _lighting = 'office';
  String? _skin;
  String _guide = 'Show your left palm';
  String? _error;
  Color? _flashColour;
  StreamSubscription<ZiroVisionEvent>? _sub;
  CapturedEvent? _palms;
  List<String> _colours = const [];
  static const _colourMs = 120;
  static const _noSkin = 'none';
  /// Palms: the saved choice (back by default). The face and the flash clip need the front
  /// camera, so those steps switch to it.
  CameraFacing _facing = CameraFacing.back;
  bool _switching = false;
  double _progress = 0;
  int _handsDone = 0;

  ZiroVision get _vision => widget.svc.vision;

  @override
  void dispose() {
    _sub?.cancel();
    _vision.stopCapture().ignore();
    super.dispose();
  }

  Future<void> _startPalms() async {
    _facing = widget.allowFace ? CameraFacing.front : await ZiroCameraPrefs.load(ZiroCameraUse.study);
    if (!mounted) return;
    setState(() {
      _step = _S.palms;
      _guide = 'Show your left palm';
      _error = null;
      _progress = 0;
      _handsDone = 0;
    });
    try {
      await _vision.prepare();
      await _vision.openPreview(facing: _facing);
      _facing = _vision.facing;
      _sub?.cancel();
      _sub = _vision.events.listen((e) {
        switch (e) {
          case GuideEvent(:final rawCode):
            if (_step == _S.palms) setState(() => _guide = ziroGuideCopy(rawCode));
          case ProgressEvent(:final fraction):
            setState(() {
              _progress = fraction;
              _guide = 'Hold still, reading your palm…';
            });
          case HandDoneEvent(:final hand):
            setState(() {
              _handsDone++;
              _progress = 0;
              _guide = hand == Hand.left ? 'Left palm done. Now show your right palm' : 'Both palms done';
            });
          case CapturedEvent():
            _palmsDone(e);
          case ErrorEvent(:final rawCode):
            _fail(ziroCameraErrorCopy(rawCode));
          default:
            break;
        }
      });
      await _vision.startCapture(
        mode: CaptureMode.enroll,
        face: widget.allowFace && _facing == CameraFacing.front,
        samples: true,
        timeout: const Duration(seconds: 90),
      );
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  void _palmsDone(CapturedEvent e) {
    if (e.samples == null || e.samples!.palms.isEmpty) {
      _fail(ZiroCopy.failed);
      return;
    }
    _palms = e;
    if (widget.allowFlash) {
      setState(() => _step = _S.flashIntro);
    } else {
      _send(null);
    }
  }

  Future<void> _switchCamera() async {
    if (_step != _S.palms) return;
    setState(() => _switching = true);
    try {
      await _vision.stopCapture();
      final to = ziroOtherCamera(_facing);
      await ZiroCameraPrefs.save(ZiroCameraUse.study, to);
      await _vision.openPreview(facing: to);
      _facing = _vision.facing;
      if (!mounted) return;
      setState(() {
        _guide = 'Show your left palm';
        _error = null;
        _progress = 0;
        _handsDone = 0;
      });
      await _vision.startCapture(
        mode: CaptureMode.enroll,
        face: widget.allowFace && _facing == CameraFacing.front,
        samples: true,
        timeout: const Duration(seconds: 90),
      );
    } catch (e) {
      _fail(ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  Future<void> _startFlash() async {
    // The flash clip is the screen's light on the palm: front camera only.
    await _vision.openPreview(facing: CameraFacing.front);
    _facing = _vision.facing;
    if (_facing != CameraFacing.front) {
      _send(null);
      return;
    }
    final r = Random.secure();
    _colours = [for (var i = 0; i < 6; i++) '#${(r.nextInt(0xFFFFFF) | 0x404040).toRadixString(16).padLeft(6, '0').toUpperCase()}'];
    setState(() {
      _step = _S.flash;
      _guide = 'Hold your palm up to the screen';
    });
    _sub?.cancel();
    _sub = _vision.events.listen((e) {
      switch (e) {
        case GuideEvent(:final rawCode):
          if (_flashColour == null) setState(() => _guide = ziroGuideCopy(rawCode));
        case ReadyForFlashEvent():
          _runFlash();
        case CapturedEvent(:final flash):
          if (flash == null) {
            _fail(ZiroCopy.failed);
          } else {
            _send(StudyFlashClip(payload: flash, colours: _colours, colourMs: _colourMs));
          }
        case ErrorEvent(:final rawCode):
          _fail(ziroCameraErrorCopy(rawCode));
        default:
          break;
      }
    });
    try {
      await _vision.startCapture(mode: CaptureMode.pay, colours: _colours, colourMs: _colourMs, timeout: const Duration(seconds: 30));
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  Future<void> _paint(Color c) async {
    setState(() => _flashColour = c);
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _runFlash() async {
    await _paint(Colors.white);
    await _vision.flashShown(-1);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    for (var i = 0; i < _colours.length; i++) {
      await _paint(Color(0xFF000000 | int.parse(_colours[i].substring(1), radix: 16)));
      await _vision.flashShown(i);
      await Future<void>.delayed(const Duration(milliseconds: _colourMs));
    }
    await _paint(Colors.white);
  }

  Future<void> _send(StudyFlashClip? flash) async {
    _sub?.cancel();
    _vision.stopCapture().ignore();
    setState(() {
      _step = _S.sending;
      _flashColour = null;
    });
    try {
      final cap = _palms!;
      final platform = kIsWeb ? 'web' : (defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android');
      final device = await _vision.deviceModel();
      var plain = buildStudyBundle(
        participantId: widget.participantId,
        consentVersion: kZiroStudyConsentVersion,
        allowFace: widget.allowFace,
        allowFlash: widget.allowFlash,
        capturedAt: DateTime.now(),
        platform: platform,
        device: device,
        lighting: _lighting,
        skinTone: _skin,
        modelVersion: cap.modelVersion,
        samples: cap.samples!,
        flash: flash,
      );
      final size = studySealedSize(plain.length);
      if (size > widget.maxBytes) throw const ZiroException(ZiroCopy.failed);
      final s = await widget.svc.api.studyStartSession(platform: platform, deviceModel: device, lighting: _lighting, sizeBytes: size);
      final sealed = await Hpke().seal(
        recipientPublicKey: zB64(widget.publicKeyB64),
        info: zUtf8(s['info'] as String),
        aad: zUtf8(s['aad'] as String),
        plaintext: plain,
      );
      zWipe(plain);
      plain = Uint8List(0);
      final body = zCat([sealed.enc, sealed.ciphertext]);
      if (body.length != size) throw const ZiroException(ZiroCopy.failed);
      final r = await Dio().put<void>(
        s['upload_url'] as String,
        // Plain bytes: browsers can't upload a Dart stream, and they set Content-Length
        // themselves (setting it by hand is refused there).
        data: body,
        options: Options(
          headers: {
            if (!kIsWeb) Headers.contentLengthHeader: body.length,
            Headers.contentTypeHeader: 'application/octet-stream',
          },
          sendTimeout: const Duration(minutes: 2),
          validateStatus: (_) => true,
        ),
      );
      if ((r.statusCode ?? 0) ~/ 100 != 2) throw const ZiroException(ZiroCopy.failed);
      await widget.svc.api.studyFinishSession(s['session_id'] as String);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      _fail(ziroErrorText(e));
    }
  }

  void _fail(String msg) {
    _sub?.cancel();
    _vision.stopCapture().ignore();
    if (mounted) {
      setState(() {
        _error = msg;
        _flashColour = null;
        _step = _S.failed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    if (_flashColour != null) {
      return ColoredBox(color: _flashColour!, child: const SizedBox.expand());
    }
    Widget body;
    switch (_step) {
      case _S.about:
        body = ListView(padding: const EdgeInsets.all(24), children: [
          Text('Where are you?', style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
          RadioGroup<String>(
            groupValue: _lighting,
            onChanged: (v) => setState(() => _lighting = v ?? _lighting),
            child: Column(children: [
              for (final e in kStudyLighting.entries)
                RadioListTile<String>(contentPadding: EdgeInsets.zero, title: Text(e.value), value: e.key),
            ]),
          ),
          const SizedBox(height: 16),
          Text('Which is closest to your skin? (optional)', style: TextStyle(color: zt.textPrimary, fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text('Only used to check ZendID works equally well for everyone.', style: TextStyle(color: zt.textSecondary)),
          RadioGroup<String>(
            groupValue: _skin ?? _noSkin,
            onChanged: (v) => setState(() => _skin = v == null || v == _noSkin ? null : v),
            child: Column(children: [
              const RadioListTile<String>(contentPadding: EdgeInsets.zero, title: Text('Prefer not to say'), value: _noSkin),
              for (final e in kStudySkinTones.entries)
                RadioListTile<String>(contentPadding: EdgeInsets.zero, title: Text(e.value), value: e.key),
            ]),
          ),
          const SizedBox(height: 24),
          PrimaryButton(label: 'Next', onPressed: _startPalms),
        ]);
      case _S.palms:
      case _S.flash:
        body = Padding(
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: Stack(fit: StackFit.expand, children: [
                  ZiroPreview(vision: _vision, facing: _facing, onError: (e) => _fail(ziroCameraErrorCopy(e.code))),
                  if (_step == _S.palms)
                    Positioned(
                      top: 12,
                      right: 12,
                      child: ZiroCameraSwitch(facing: _facing, onPressed: _switching ? null : _switchCamera),
                    ),
                ]),
              ),
            ),
            const SizedBox(height: 12),
            if (_step == _S.palms) ZiroCaptureProgress(handsDone: _handsDone, hands: 2, progress: _progress),
            const SizedBox(height: 12),
            Text(_guide, style: TextStyle(color: zt.textPrimary, fontSize: 20), textAlign: TextAlign.center),
            if (ziroCameraNote(_facing, face: widget.allowFace) != null) ...[
              const SizedBox(height: 4),
              Text(ziroCameraNote(_facing, face: widget.allowFace)!, style: TextStyle(color: zt.textSecondary)),
            ],
            const SizedBox(height: 8),
          ]),
        );
      case _S.flashIntro:
        body = ListView(padding: const EdgeInsets.all(24), children: [
          Text('One more thing', style: TextStyle(color: zt.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Text(
            'Hold one palm up to the screen. The screen flashes a few colours for about a second. '
            'Skip this if flashing lights bother you.',
            style: TextStyle(color: zt.textSecondary, fontSize: 15),
          ),
          const SizedBox(height: 24),
          PrimaryButton(label: 'Start', onPressed: _startFlash),
          TextButton(onPressed: () => _send(null), child: const Text('Skip')),
        ]);
      case _S.sending:
        body = const Center(child: ZendLoader());
      case _S.failed:
        body = ZendErrorState(title: _error ?? ZiroCopy.failed, subtitle: '', onRetry: () => setState(() => _step = _S.about));
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(backgroundColor: zt.bgPrimary, elevation: 0, iconTheme: IconThemeData(color: zt.textPrimary)),
      body: SafeArea(child: body),
    );
  }
}
