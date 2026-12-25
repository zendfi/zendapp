import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'url_fragment_stub.dart'
    if (dart.library.js_interop) 'url_fragment_web.dart';

/// Launch params Zend only sets itself; a link can't fake them.
const zappReservedParams = {'interaction', 'start', 'from', 'embed'};

final _zappParamKey = RegExp(r'^[a-z][a-z0-9_]{0,31}$');

/// The params an app link may pass to its ZApp (owambe-core R4.2): up to 8,
/// keys like `room` or `ref_2`, values of at most 256 characters, nothing
/// reserved. Everything else is dropped.
Map<String, String> zappLinkParams(Map<String, String> raw) {
  final out = <String, String>{};
  for (final e in raw.entries) {
    if (out.length >= 8) break;
    if (zappReservedParams.contains(e.key)) continue;
    if (!_zappParamKey.hasMatch(e.key) || e.value.length > 256) continue;
    out[e.key] = e.value;
  }
  return out;
}

/// Handles incoming deep links for ZendApp.
///
/// Supported patterns:
///   https://zdfi.me/@{zendtag}                  → PWYW send flow
///   https://zdfi.me/@{zendtag}/{request_id}      → Fixed-amount send flow
///   zendapp://pay?zendtag=...&amount=...&request_id=...&note=...
///
/// Usage:
///   1. Call [DeepLinkHandler.init] once in main.dart
///   2. Listen to [DeepLinkHandler.stream] for incoming links
///   3. Each event is a [DeepLinkPayload] with the parsed parameters
class DeepLinkHandler {
  DeepLinkHandler._();

  static final _controller = StreamController<DeepLinkPayload>.broadcast();

  /// Stream of incoming deep link payloads.
  static Stream<DeepLinkPayload> get stream => _controller.stream;

  /// The initial link that launched the app (if any).
  static DeepLinkPayload? _initialLink;
  static DeepLinkPayload? get initialLink => _initialLink;

  static const _channel = MethodChannel('com.zendfi.zendapp/deep_links');

  static Future<void> init() async {
    // On web the "deep link" is simply the URL the page was opened at, e.g.
    // app.usezend.app/@john_o/abc123. There is no native channel; reuse the
    // zdfi.me parser by rewriting the host.
    if (kIsWeb) {
      final base = Uri.base;
      if (base.pathSegments.isNotEmpty) {
        _initialLink = _parse(base.replace(host: 'zdfi.me').toString());
        // A give link carries its key in the fragment; never leave it visible.
        if (_initialLink?.isZlink == true) stripUrlFragment();
      }
      return;
    }
    // Listen for links while app is running
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onDeepLink') {
        final url = call.arguments as String?;
        if (url != null) {
          final payload = _parse(url);
          if (payload != null) _controller.add(payload);
        }
      }
    });

    // Check for initial link (app launched from a link)
    try {
      final initialUrl = await _channel.invokeMethod<String>('getInitialLink');
      if (initialUrl != null) {
        _initialLink = _parse(initialUrl);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('DeepLinkHandler: failed to get initial link: $e');
      }
    }
  }

  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// What the store's `state` and PKCE challenge look like: URL-safe, 16 to 128 characters.
  static final _discoverShape = RegExp(r'^[A-Za-z0-9_-]{16,128}$');

  @visibleForTesting
  static DeepLinkPayload? parseForTest(String url) => _parse(url);

  static DeepLinkPayload? _parse(String url) {
    try {
      final uri = Uri.parse(url);

      // https://app.usezend.app/z/{id}#{key} — give link (claim).
      // https://app.usezend.app/a/{id}      — ask link (pay).
      // Web rewrites the host to zdfi.me before parsing, so accept both.
      const zlinkHosts = {'app.usezend.app', 'zdfi.me'};
      // https://app.usezend.app/cash#{code} — cash; the bare page asks for a code.
      if (zlinkHosts.contains(uri.host) &&
          uri.pathSegments.length == 1 &&
          uri.pathSegments[0] == 'cash') {
        return DeepLinkPayload(zendtag: '', cashCode: uri.fragment);
      }
      if (zlinkHosts.contains(uri.host) && uri.pathSegments.length == 2) {
        final id = uri.pathSegments[1];
        // app.usezend.app/connect/discover?state&challenge&return — sign in to the
        // Discover store on the web. Parked like a money link if signed out.
        if (uri.pathSegments[0] == 'connect' && id == 'discover') {
          final state = uri.queryParameters['state'] ?? '';
          final challenge = uri.queryParameters['challenge'] ?? '';
          final back = uri.queryParameters['return'] ?? '';
          if (!_discoverShape.hasMatch(state) ||
              !_discoverShape.hasMatch(challenge) ||
              back.isEmpty ||
              back.length > 300) {
            return null;
          }
          return DeepLinkPayload(
            zendtag: '',
            discoverState: state,
            discoverChallenge: challenge,
            discoverReturn: back,
          );
        }
        // app.usezend.app/z/{charge_uuid} with no key: the code on a Ziro till, opened by
        // the phone's own camera. Give link ids are never UUIDs and always carry a key.
        if (uri.pathSegments[0] == 'z' && _uuid.hasMatch(id) && uri.fragment.isEmpty) {
          return DeepLinkPayload(zendtag: '', ziroChargeId: id);
        }
        if (uri.pathSegments[0] == 'z' && id.isNotEmpty) {
          return DeepLinkPayload(
            zendtag: '',
            zlinkGiveId: id,
            zlinkKey: uri.fragment,
          );
        }
        if (uri.pathSegments[0] == 'a' && id.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', zlinkAskId: id);
        }
        // app.usezend.app/apps/{slug} — open a ZApp; /i/{id} — open an interaction.
        if (uri.pathSegments[0] == 'apps' && id.isNotEmpty) {
          // `?room=…` and the like reach the app; see [zappLinkParams].
          final params = zappLinkParams(uri.queryParameters);
          return DeepLinkPayload(
            zendtag: '',
            zappSlug: id,
            zappQuery: params.isEmpty ? null : params,
          );
        }
        if (uri.pathSegments[0] == 'i' && id.startsWith('int_')) {
          return DeepLinkPayload(zendtag: '', interactionId: id);
        }
        // app.usezend.app/n/{uuid} — "Open" in a notification email.
        if (uri.pathSegments[0] == 'n' && _uuid.hasMatch(id)) {
          return DeepLinkPayload(zendtag: '', notificationId: id);
        }
      }

      // https://zdfi.me/cli-auth/{code} — "Pay with Zend" CLI device
      // pairing approval link. Parsed here as a distinct payload type;
      // routing to the PairingApprovalSheet happens one layer up (in
      // app.dart), same pattern as the zendtag branch below.
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'cli-auth') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', cliPairingCode: code);
        }
      }

      // https://zdfi.me/bot-auth/{code} — approve a new automated account made from the CLI.
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'bot-auth') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', botPairingCode: code);
        }
      }
      // https://zdfi.me/device-checkin/{code} — check in at a device (gym door, event gate).
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'device-checkin') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', deviceCheckinCode: code);
        }
      }
      // https://zdfi.me/device-auth/{code} — add an ESP32 / Arduino / Raspberry Pi device.
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'device-auth') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', devicePairingCode: code);
        }
      }
      // https://zdfi.me/bot-settings/{code} — approve a bot settings change from the CLI.
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'bot-settings') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', botSettingsCode: code);
        }
      }
      // https://zdfi.me/pool/{short_code} — Pool discovery deep link.
      if (uri.host == 'zdfi.me' &&
          uri.pathSegments.length == 2 &&
          uri.pathSegments[0] == 'pool') {
        final code = uri.pathSegments[1];
        if (code.isNotEmpty) {
          return DeepLinkPayload(zendtag: '', poolShortCode: code);
        }
      }

      // https://zdfi.me/@john_o
      // https://zdfi.me/@john_o/abc123
      if (uri.host == 'zdfi.me' && uri.pathSegments.isNotEmpty) {
        final segments = uri.pathSegments;
        // First segment is '@john_o' directly (no /u/ prefix)
        if (segments.isNotEmpty && segments[0].startsWith('@')) {
          final zendtag = segments[0].substring(1); // strip '@'
          final requestId = segments.length >= 2 ? segments[1] : null;
          final amount = uri.queryParameters['amount'] != null
              ? double.tryParse(uri.queryParameters['amount']!)
              : null;
          return DeepLinkPayload(
            zendtag: zendtag,
            requestId: requestId,
            amountUsdc: amount,
            note: uri.queryParameters['note'],
          );
        }
      }

      // zendapp://pay?zendtag=john_o&amount=10&request_id=abc123&note=...
      if (uri.scheme == 'zendapp' && uri.host == 'pay') {
        final zendtag = uri.queryParameters['zendtag'];
        if (zendtag == null || zendtag.isEmpty) return null;
        return DeepLinkPayload(
          zendtag: zendtag,
          requestId: uri.queryParameters['request_id'],
          amountUsdc: uri.queryParameters['amount'] != null
              ? double.tryParse(uri.queryParameters['amount']!)
              : null,
          note: uri.queryParameters['note'],
        );
      }
    } catch (e) {
      if (kDebugMode) debugPrint('DeepLinkHandler: failed to parse "$url": $e');
    }
    return null;
  }

  static void dispose() {
    _controller.close();
  }
}

class DeepLinkPayload {
  final String zendtag;
  final String? requestId;
  final double? amountUsdc;
  final String? note;

  /// Non-null only for `zdfi.me/cli-auth/{code}` links ("Pay with Zend" CLI
  /// device pairing). When set, [zendtag]/[requestId]/[amountUsdc]/[note]
  /// are not meaningful — check this field first.
  final String? cliPairingCode;

  /// Non-null only for `zdfi.me/bot-auth/{code}` links (approve a new automated account).
  final String? botPairingCode;

  /// Non-null only for `zdfi.me/bot-settings/{code}` links (approve a bot settings change).
  final String? botSettingsCode;
  /// Non-null only for `zdfi.me/device-auth/{code}` links (add a device).
  final String? devicePairingCode;
  /// Non-null only for `zdfi.me/device-checkin/{code}` links (check in at a device).
  final String? deviceCheckinCode;

  /// Non-null only for `zdfi.me/pool/{code}` links — pool discovery deep link.
  final String? poolShortCode;

  /// Give link object id, and the link key from the URL fragment (base64url).
  /// The key is a bearer secret: never log or persist it outside secure storage.
  final String? zlinkGiveId;
  final String? zlinkKey;

  /// Ask link id (`zl_...`).
  final String? zlinkAskId;

  /// Cash (`app.usezend.app/cash#<code>`): the code from the fragment, or ''
  /// for the bare page, which asks for one. A bearer secret, like [zlinkKey].
  final String? cashCode;

  /// ZApp slug (`/apps/{slug}`) or interaction id (`/i/{id}`).
  final String? zappSlug;
  final String? interactionId;

  /// Launch params from an app link (`/apps/{slug}?room=…`), already
  /// filtered by [zappLinkParams].
  final Map<String, String>? zappQuery;

  /// Non-null only for `app.usezend.app/connect/discover` links: the store's
  /// check value, its PKCE challenge and where to send the person back. Zend
  /// only follows the return address if the server accepts it (design D6).
  final String? discoverState;
  final String? discoverChallenge;
  final String? discoverReturn;

  /// Inbox item id from an `app.usezend.app/n/{id}` link (notification email).
  final String? notificationId;

  /// Ziro charge id from a till's code (`app.usezend.app/z/{uuid}`, no fragment).
  final String? ziroChargeId;

  const DeepLinkPayload({
    required this.zendtag,
    this.requestId,
    this.amountUsdc,
    this.note,
    this.cliPairingCode,
    this.botPairingCode,
    this.botSettingsCode,
    this.devicePairingCode,
    this.deviceCheckinCode,
    this.poolShortCode,
    this.zlinkGiveId,
    this.zlinkKey,
    this.zlinkAskId,
    this.cashCode,
    this.zappSlug,
    this.interactionId,
    this.zappQuery,
    this.discoverState,
    this.discoverChallenge,
    this.discoverReturn,
    this.notificationId,
    this.ziroChargeId,
  });

  bool get isInboxLink => notificationId != null;

  bool get isZiroCharge => ziroChargeId != null;

  bool get isZApp => zappSlug != null || interactionId != null;

  bool get isDiscoverAuth => discoverState != null;

  bool get isZlinkGive => zlinkGiveId != null;
  bool get isZlinkAsk => zlinkAskId != null;
  bool get isCash => cashCode != null;
  bool get isZlink => isZlinkGive || isZlinkAsk || isCash;

  bool get isCliPairing => cliPairingCode != null;
  bool get isBotPairing => botPairingCode != null;
  bool get isBotSettings => botSettingsCode != null;
  bool get isDevicePairing => devicePairingCode != null;
  bool get isDeviceCheckin => deviceCheckinCode != null;
  bool get isPoolLink => poolShortCode != null;

  @override
  String toString() =>
      'DeepLinkPayload(zendtag: $zendtag, requestId: $requestId, '
      'amountUsdc: $amountUsdc, note: $note, cliPairingCode: $cliPairingCode, '
      'poolShortCode: $poolShortCode, zlinkGiveId: $zlinkGiveId, '
      'zlinkAskId: $zlinkAskId)';
}

/// A till code opened before the app was signed in or unlocked. Opened once it is.
class PendingZiroCharge {
  PendingZiroCharge._();

  static String? _id;

  static void store(String id) => _id = id;

  static String? consume() {
    final id = _id;
    _id = null;
    return id;
  }
}
