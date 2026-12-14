import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueNotifier, kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Widget;

import 'events.dart';
import 'web_backend_stub.dart' if (dart.library.js_interop) 'web_backend.dart';

/// Result of [ZiroVision.prepare].
class PrepareResult {
  const PrepareResult({required this.modelVersion, this.faceModelVersion, this.timingsMs = const {}});

  /// How long each loading step took the first time it ran, in ms (`hands_gpu_ms`,
  /// `palm_load_ms`, …). Sent with scans, so slow loading shows in the enclave's scan log.
  final Map<String, int> timingsMs;

  /// Palm model version, for example `palm-0` (stub) or `palm-1`.
  final String modelVersion;

  /// Face model version when a face detector is bundled, else null.
  final String? faceModelVersion;
}

/// Result of [ZiroVision.deviceKeyCreate]. Exactly one of [android] / [ios]
/// is set, matching the platform.
class DeviceKeyResult {
  const DeviceKeyResult({required this.publicKey, this.android, this.ios, this.web = false});

  /// A browser key (app.usezend.app): no attestation, and every payment needs the PIN.
  final bool web;

  /// SEC1 uncompressed P-256 public key (65 bytes), base64.
  final String publicKey;

  /// `{"key_attestation_chain": [b64 DER, …]}`.
  final Map<String, Object?>? android;

  /// `{"key_id", "attestation_object", "client_data_hash"}` (all base64).
  final Map<String, Object?>? ios;

  /// `{"device_pk", "platform", "android"?, "ios"?}` for `POST /devices`.
  Map<String, Object?> toRegisterJson() => {
        'device_pk': publicKey,
        'platform': web ? 'web' : (android != null ? 'android' : 'ios'),
        if (android != null) 'android': android,
        if (ios != null) 'ios': ios,
      };
}

/// Result of [ZiroVision.integrityToken].
class IntegrityResult {
  const IntegrityResult({this.token, this.assertion, this.clientDataHash});

  /// Android Play Integrity standard token.
  final String? token;

  /// iOS App Attest assertion (base64) and the client data hash it covers.
  final String? assertion;
  final String? clientDataHash;

  /// The `integrity` object of the /v1/scan payload (contracts.md §2.2).
  Map<String, Object?> toScanJson() => token != null
      ? {'platform': 'android', 'token': token}
      : assertion == null
      ? {'platform': 'web'}
      : {
          'platform': 'ios',
          'assertion': assertion,
          'client_data_hash': clientDataHash,
        };
}

/// Camera preview texture description (plugin extension, not in §6).
class PreviewInfo {
  const PreviewInfo({
    required this.textureId,
    required this.width,
    required this.height,
    required this.quarterTurns,
    required this.mirror,
    this.facing = CameraFacing.front,
    this.torch = false,
  });

  /// The open camera has a light that [ZiroVision.setTorch] can turn on (most phones' back
  /// cameras; in a browser only Chrome on Android).
  final bool torch;

  /// The camera actually open. A device with one camera (a laptop) may give front when back
  /// was asked for.
  final CameraFacing facing;

  final int textureId;

  /// Size of the texture buffer before [quarterTurns].
  final int width;
  final int height;

  /// Clockwise quarter turns Dart must apply.
  final int quarterTurns;

  /// Whether Dart must mirror horizontally (after rotating).
  final bool mirror;

  /// Aspect ratio of the displayed (rotated) preview.
  double get displayAspectRatio =>
      quarterTurns.isOdd ? height / width : width / height;
}

/// One subscription to the platform event channel, shared by every [ZiroVision] on it, plus
/// the capture watchdog.
///
/// A Flutter event channel delivers to one listener only: each `receiveBroadcastStream()`
/// that starts listening replaces the previous one's handler, and the earlier stream goes
/// silent without an error. With a stream per [ZiroVision], opening a second Ziro screen
/// left the first one's capture waiting forever.
class _EventHub {
  _EventHub(this._source);

  final Stream<dynamic> Function() _source;
  final _out = StreamController<ZiroVisionEvent>.broadcast();
  StreamSubscription<dynamic>? _in;
  Timer? _watchdog;

  /// Bumped by every start and stop, so a start that finishes after a stop doesn't arm.
  int run = 0;

  /// Set when the watchdog gave up on a capture: its late events are dropped until the next
  /// capture starts, so a screen that already showed the timeout doesn't jump back into it.
  bool expired = false;

  Stream<ZiroVisionEvent> get stream {
    _in ??= _source().listen(_onRaw, onError: _onError);
    return _out.stream;
  }

  void _onRaw(dynamic raw) {
    final ZiroVisionEvent? e;
    try {
      e = ZiroVisionEvent.fromMap(raw);
    } on Object {
      // A malformed event used to surface as an unhandled stream error and the screen
      // never left the palm step.
      add(const ErrorEvent(ErrorCode.modelFailed, rawCode: 'model_failed'));
      return;
    }
    if (e != null) add(e);
  }

  void _onError(Object error, StackTrace _) {
    final code = error is PlatformException ? error.code : '';
    add(ErrorEvent(ErrorCode.parse(code), rawCode: code));
  }

  void add(ZiroVisionEvent e) {
    if (expired) return;
    if (e is CapturedEvent || e is ErrorEvent) disarm();
    _out.add(e);
  }

  /// Native code only checks the capture deadline when a frame arrives, so a camera that
  /// stops delivering frames (or a stuck analysis thread) never times out there. This timer
  /// doesn't depend on frames.
  void arm(Duration limit, Future<void> Function() stop) {
    _watchdog?.cancel();
    _watchdog = Timer(limit, () {
      _watchdog = null;
      add(const ErrorEvent(ErrorCode.timeout, rawCode: 'timeout'));
      expired = true;
      stop().catchError((Object _) {});
    });
  }

  void disarm() {
    _watchdog?.cancel();
    _watchdog = null;
  }
}

/// Dart side of the `ziro_vision` plugin (contracts.md §6).
///
/// Raw camera frames never cross this channel; only templates, small flash
/// crops and guide events do.
class ZiroVision {
  ZiroVision({MethodChannel? methodChannel, EventChannel? eventChannel})
      : _method = methodChannel ?? const MethodChannel(methodChannelName),
        _hub = eventChannel == null ? _defaultHub : _EventHub(eventChannel.receiveBroadcastStream);

  static const String methodChannelName = 'zend/ziro_vision';
  static const String eventChannelName = 'zend/ziro_vision/events';

  /// Native capture timeout when [startCapture] isn't given one (CaptureSession.kt, iOS).
  static const Duration defaultCaptureTimeout = Duration(seconds: 30);

  /// How long past the capture timeout the Dart watchdog waits for native code to report.
  static const Duration watchdogGrace = Duration(seconds: 5);

  /// How long [integrityToken] waits for Play Integrity or App Attest.
  static const Duration integrityTimeout = Duration(seconds: 20);

  static final _EventHub _defaultHub = _EventHub(
    () => kIsWeb ? _webBackend!.events : const EventChannel(eventChannelName).receiveBroadcastStream(),
  );

  final MethodChannel _method;
  final _EventHub _hub;

  CameraFacing _facing = CameraFacing.front;

  /// The camera the last [openPreview] opened. [startCapture] uses it.
  CameraFacing get facing => _facing;

  PreviewInfo? _lastPreview;

  /// What the last [openPreview] returned; [ZiroPreview] reuses it after a switch.
  PreviewInfo? get lastPreview => _lastPreview;

  /// Browser implementation; only used when [kIsWeb].
  static final ZiroWebBackend? _webBackend = kIsWeb ? ZiroWebBackend() : null;
  ZiroWebBackend get _web => _webBackend!;

  /// The web backend's preview widget (an HTML <video>); used by [ZiroPreview].
  Widget webPreview() => _web.preview();

  /// Typed events, shared by every [ZiroVision] on the default channel. Unknown event types
  /// are dropped. Platform stream errors are delivered as [ErrorEvent] with
  /// [ErrorCode.unknown] or the code given; a malformed event as [ErrorCode.modelFailed].
  /// A capture that reports nothing by its timeout (plus [watchdogGrace]) gets an
  /// [ErrorCode.timeout] event and is stopped.
  Stream<ZiroVisionEvent> get events => _hub.stream;

  /// Loads and warms models, once per app run: later calls share the first one (call it early,
  /// e.g. when a screen that will capture opens, and the capture starts without a wait).
  /// [palmModel] false loads only the hand finder: enough for a capture with `embed: false`
  /// (payments, where the palm's crops are read elsewhere). Throws [PlatformException] with
  /// code `model_failed` when a required model is missing or invalid.
  Future<PrepareResult> prepare({bool palmModel = true}) {
    if (palmModel) return _prepFull ??= _forget(_prepareNow(true), () => _prepFull = null);
    return _prepFull ?? (_prepLight ??= _forget(_prepareNow(false), () => _prepLight = null));
  }

  static Future<PrepareResult>? _prepFull;
  static Future<PrepareResult>? _prepLight;

  /// A failed load is forgotten, so the next call tries again.
  static Future<PrepareResult> _forget(Future<PrepareResult> f, void Function() clear) => f.catchError((Object e) {
        clear();
        throw e;
      });

  /// How far the current model load has got, 0..1, for a "Getting ready" bar. 1 once loaded.
  /// On the web the palm model's download is measured and the other steps estimated; phones
  /// report no steps, so there it's an estimate from the time taken. Shared by every screen.
  static final ValueNotifier<double> loadProgress = ValueNotifier<double>(0);
  static int _loadToken = 0;

  Future<PrepareResult> _prepareNow(bool palmModel) async {
    // Only the newest load moves the bar (a full load can start while a light one runs).
    final token = ++_loadToken;
    void report(double v) {
      if (token == _loadToken && v > loadProgress.value) loadProgress.value = v.clamp(0.0, 1.0);
    }

    loadProgress.value = 0;
    Timer? clock;
    if (!kIsWeb) {
      final started = DateTime.now();
      clock = Timer.periodic(const Duration(milliseconds: 150), (_) {
        final ms = DateTime.now().difference(started).inMilliseconds;
        report(math.min(0.95, 1 - math.exp(-ms / 1500)));
      });
    }
    final Map<String, Object?>? r;
    try {
      r = kIsWeb
          ? await _web.prepare(palmModel: palmModel, onProgress: report)
          : await _method.invokeMapMethod<String, Object?>('prepare', {'palm_model': palmModel});
    } finally {
      clock?.cancel();
    }
    report(1);
    final t = r?['timings_ms'];
    return PrepareResult(
      modelVersion: r?['model_version'] as String? ?? 'palm-0',
      faceModelVersion: r?['face_model_version'] as String?,
      timingsMs: {
        if (t is Map)
          for (final e in t.entries)
            if (e.value is num) '${e.key}': (e.value as num).toInt(),
      },
    );
  }

  /// Starts a capture session. In `pay` mode the first acceptable hand from
  /// [hands] is captured and the flash sequence follows; in `enroll` mode
  /// every hand in [hands] is captured in order, with `hand_done` between.
  Future<void> startCapture({
    required CaptureMode mode,
    List<Hand> hands = const [Hand.left, Hand.right],
    bool face = false,
    List<String> colours = const [],
    int colourMs = 120,
    Duration? timeout,
    bool samples = false,
    bool allHands = false,
    int claheCrops = 0,
    bool embed = true,
  }) async {
    for (final c in colours) {
      if (!RegExp(r'^#[0-9A-Fa-f]{6}$').hasMatch(c)) {
        throw ArgumentError.value(c, 'colours', 'must be #RRGGBB');
      }
    }
    final args = <String, Object?>{
      'camera': _facing.name,
      'mode': mode.name,
      'hands': [for (final h in hands) h.name],
      'face': face,
      'colours': colours,
      'colour_ms': colourMs,
      if (timeout != null) 'timeout_ms': timeout.inMilliseconds,
      // Only the consented palm study asks for the raw crops ([CapturedEvent.samples]).
      if (samples) 'samples': true,
      // Pay mode, every hand in [hands] before the flash (a tag check compares both palms).
      if (allHands) 'all_hands': true,
      // The sharpest crops of each hand, CLAHE'd, for the enclave's own palm model (sealed in
      // the enrolment or own-phone check; never stored on the phone).
      if (claheCrops > 0) 'clahe_crops': claheCrops.clamp(1, 8),
      // No on-phone palm details: frames aren't run through the palm model, so the capture is
      // faster and needs only `prepare(palmModel: false)`. [PalmTemplate.embedding] is then
      // empty; send [PalmTemplate.crops].
      if (!embed) 'embed': false,
    };
    // Subscribe before native code can emit, so no early event is lost.
    _hub.stream;
    _hub.disarm();
    _hub.expired = false;
    final run = ++_hub.run;
    if (kIsWeb) {
      await _web.startCapture(args);
    } else {
      await _method.invokeMethod<void>('startCapture', args);
    }
    // Armed once the capture has started: the web backend loads its models first, and the
    // native deadline starts when the capture does. Not if it was stopped meanwhile.
    if (run == _hub.run) _hub.arm((timeout ?? defaultCaptureTimeout) + watchdogGrace, stopCapture);
  }

  /// Call right after painting colour [index] (`-1` = neutral white).
  Future<void> flashShown(int index) async {
    if (kIsWeb) return _web.flashShown(index);
    await _method.invokeMethod<void>('flashShown', {'index': index});
  }

  Future<void> stopCapture() {
    _hub.run++;
    _hub.disarm();
    return kIsWeb ? _web.stopCapture() : _method.invokeMethod<void>('stopCapture');
  }

  /// Maker and model, e.g. "TECNO KJ5" or "Apple iPhone14,7". Used by the
  /// palm study to record which phone took a session.
  Future<String> deviceModel() async =>
      kIsWeb ? await _web.deviceModel() : await _method.invokeMethod<String>('deviceModel') ?? 'unknown';

  /// Creates (or replaces) the hardware P-256 device key under [alias].
  /// [challenge] (the 32-byte registration challenge from core) goes into the
  /// Android key attestation, or is used as the iOS App Attest client data
  /// hash as-is. Use alias `ziro_device`: iOS integrity assertions use it.
  Future<DeviceKeyResult> deviceKeyCreate({
    required String alias,
    required Uint8List challenge,
  }) async {
    if (kIsWeb) {
      // No attestation on the web; the registration challenge is still checked by the enclave.
      return DeviceKeyResult(publicKey: base64.encode(await _web.deviceKeyCreate(alias)), web: true);
    }
    final r = await _method.invokeMapMethod<String, Object?>('deviceKeyCreate', {
      'alias': alias,
      'challenge': base64.encode(challenge),
    });
    if (r == null) {
      throw PlatformException(code: 'key_failed', message: 'no result');
    }
    Map<String, Object?>? sub(Object? v) =>
        v is Map ? v.cast<String, Object?>() : null;
    return DeviceKeyResult(
      publicKey: r['public_key'] as String,
      android: sub(r['android']),
      ios: sub(r['ios']),
    );
  }

  /// Web only: the till registration kept next to the browser device key (IndexedDB), which,
  /// unlike the app's session storage, survives closing the tab. Null / no-op elsewhere.
  Future<String?> webDeviceRecordRead(String alias) async => kIsWeb ? _web.deviceRecordRead(alias) : null;

  Future<void> webDeviceRecordWrite(String alias, String value) async {
    if (kIsWeb) await _web.deviceRecordWrite(alias, value);
  }

  Future<void> webDeviceRecordDelete(String alias) async {
    if (kIsWeb) await _web.deviceRecordDelete(alias);
  }

  /// ECDSA P-256 over SHA-256([data]), ASN.1 DER.
  Future<Uint8List> deviceKeySign({
    required String alias,
    required Uint8List data,
  }) async {
    if (kIsWeb) return _web.deviceKeySign(alias, data);
    final r = await _method.invokeMapMethod<String, Object?>('deviceKeySign', {
      'alias': alias,
      'data': base64.encode(data),
    });
    final sig = r?['signature'] as String?;
    if (sig == null) {
      throw PlatformException(code: 'key_failed', message: 'no signature');
    }
    return base64.decode(sig);
  }

  /// Per-charge integrity over [requestHash] = sha256(challenge_id ‖ nonce).
  /// Throws [PlatformException] `integrity_failed` if no token comes within
  /// [integrityTimeout] (Play Integrity and App Attest have no timeout of their own).
  /// [alias]: whose App Attest key asserts on iOS (default the till's `ziro_device`).
  Future<IntegrityResult> integrityToken({required Uint8List requestHash, String? alias}) async {
    // A browser has no integrity service; the enclave asks for the PIN instead.
    if (kIsWeb) return const IntegrityResult();
    final r = await _method.invokeMapMethod<String, Object?>('integrityToken', {
      'request_hash': base64.encode(requestHash),
      'alias': ?alias,
    }).timeout(
      integrityTimeout,
      onTimeout: () => throw PlatformException(code: 'integrity_failed', message: 'timeout'),
    );
    return IntegrityResult(
      token: r?['token'] as String?,
      assertion: r?['assertion'] as String?,
      clientDataHash: r?['client_data_hash'] as String?,
    );
  }

  /// Opens the [facing] camera (switching if the other one is open) and returns the preview.
  /// Switching cameras during a capture: stop the capture first, then start it again.
  Future<PreviewInfo> openPreview({CameraFacing facing = CameraFacing.front}) async {
    final r = kIsWeb
        ? await _web.openPreview(facing.name)
        : await _method.invokeMapMethod<String, Object?>('openPreview', {'facing': facing.name});
    if (r == null) {
      throw PlatformException(code: 'camera_failed', message: 'no preview');
    }
    return _lastPreview = PreviewInfo(
      textureId: (r['texture_id'] as num).toInt(),
      width: (r['width'] as num).toInt(),
      height: (r['height'] as num).toInt(),
      quarterTurns: (r['quarter_turns'] as num? ?? 0).toInt(),
      mirror: r['mirror'] as bool? ?? false,
      facing: _facing = CameraFacing.parse(r['facing'] ?? facing.name),
      torch: r['torch'] == true,
    );
  }

  /// Turns the open camera's light on or off, steadily (not a flash). True when the light is now
  /// in the state asked for; false when this camera has none or the platform refused. Opening
  /// or switching the camera turns it off.
  Future<bool> setTorch(bool on) async {
    try {
      return kIsWeb ? await _web.setTorch(on) : await _method.invokeMethod<bool>('setTorch', {'on': on}) ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Releases the preview texture. The camera stays on while a capture runs.
  Future<void> closePreview() => kIsWeb ? _web.closePreview() : _method.invokeMethod<void>('closePreview');
}
