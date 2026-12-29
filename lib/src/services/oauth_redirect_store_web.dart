import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'web_embed_web.dart';

import 'oauth_redirect_store.dart';

// Keys shared with web/auth.js. Change them together.
const _pendingKey = 'zend-oauth-pending';
const _callbackKey = 'zend-oauth-callback';
// Written here only; web/auth.js never touches it.
const _returnKey = 'zend-oauth-return';
const _returnTtlMs = 15 * 60 * 1000;
const _requestParam = 'zsignin';
const _returnParam = 'zreturn';
final _returnHost = RegExp(r'^[a-z0-9][a-z0-9-]{0,29}[a-z0-9]\.z\.usezend\.app$');

class OAuthRedirectStore {
  const OAuthRedirectStore._();

  /// True when running from the home screen rather than a browser tab.
  ///
  /// `display-mode: standalone` covers Android and current iOS; the
  /// non-standard `navigator.standalone` covers older iOS.
  static bool get isInstalledWebApp {
    // Inside a ZApp's own address Zend is in a frame, which has its own path (below).
    if (runningInZendFrame()) return false;
    if (web.window.matchMedia('(display-mode: standalone)').matches) {
      return true;
    }
    final legacy = (web.window.navigator as JSObject).getProperty<JSAny?>(
      'standalone'.toJS,
    );
    return legacy.isA<JSBoolean>() && (legacy as JSBoolean).toDart;
  }

  /// True in a ZApp's own address on a phone, where the popup can't be used: the browser opens it
  /// as another tab and pauses the page behind it.
  static bool get sendsWindowToSignIn => runningInZendFrame() && touchFirstDevice();

  /// True when auth.html has handed back a Google callback for us.
  static bool get hasReturn => _get(_callbackKey) != null;

  static void park(String pending) {
    web.window.localStorage.removeItem(_callbackKey);
    web.window.localStorage.setItem(_pendingKey, pending);
  }

  /// Leaves the app for [url]. Same window, so no user activation is needed.
  static void navigate(String url) => web.window.location.assign(url);

  // ── A ZApp's own address on a phone ──────────────────────────────────────
  //
  // Google won't load in a frame, so the whole window has to go there. The frame must not do any
  // of the work itself: browsers only let a framed page move the window around it while the tap
  // is still fresh (Safari, in particular, refuses after any wait), and what a frame saves may
  // not be what the page Google returns to can read. So the tap does one thing, sync, with
  // nothing awaited: send the window to Zend's own page with a request in the address. That page
  // is not framed. It saves the sign-in and goes to Google exactly like the installed app does.

  /// Sends the whole window to `app.usezend.app/?zsignin=google&zreturn=<where to come back>`.
  /// Call straight from the tap, with nothing awaited before it.
  static void sendWindowToSignIn() {
    final back = zendFrameReturnUrl();
    final query = Uri(
      queryParameters: {_requestParam: 'google', _returnParam: ?back},
    ).query;
    navigateZendFrameWindow('${Uri.base.origin}/?$query');
  }

  /// True on Zend's own page when it was opened to start a sign-in for a ZApp's own address.
  static bool get frameSignInRequested =>
      !runningInZendFrame() && Uri.base.queryParameters[_requestParam] == 'google';

  /// The ZApp address the request asked to come back to, if it names a real one.
  static String? get frameSignInReturn => _validReturn(Uri.base.queryParameters[_returnParam]);

  /// Takes the request in the address, once: remembers where to come back to. False if there was
  /// no request.
  static bool acceptFrameSignIn() {
    if (!frameSignInRequested) return false;
    final back = frameSignInReturn;
    try {
      if (back == null) {
        web.window.localStorage.removeItem(_returnKey);
      } else {
        web.window.localStorage.setItem(
          _returnKey,
          '${DateTime.now().millisecondsSinceEpoch}|$back',
        );
      }
    } catch (_) {}
    return true;
  }

  /// Goes back to [url] without leaving this page in the history.
  static void goBackTo(String url) => web.window.location.replace(url);

  /// The ZApp address a redirect sign-in began on, once, or null. Only a recent
  /// `https://<slug>.z.usezend.app/` address counts, so a stale or edited value can't send anyone
  /// elsewhere.
  static String? takeReturnTo() {
    // Only Zend's own page returns anyone; a frame never sends its own window anywhere.
    if (runningInZendFrame()) return null;
    final raw = _get(_returnKey);
    try {
      web.window.localStorage.removeItem(_returnKey);
    } catch (_) {}
    if (raw == null) return null;
    final bar = raw.indexOf('|');
    if (bar < 1) return null;
    final at = int.tryParse(raw.substring(0, bar));
    if (at == null || DateTime.now().millisecondsSinceEpoch - at > _returnTtlMs) {
      return null;
    }
    return _validReturn(raw.substring(bar + 1));
  }

  /// `https://<slug>.z.usezend.app/` with optional launch parameters; anything else is dropped, so
  /// a link can't use this to send someone to another site.
  static String? _validReturn(String? raw) {
    if (raw == null || raw.length > 600) return null;
    final url = Uri.tryParse(raw);
    if (url == null ||
        url.scheme != 'https' ||
        url.hasPort ||
        url.userInfo.isNotEmpty ||
        url.hasFragment ||
        url.path != '/' ||
        !_returnHost.hasMatch(url.host)) {
      return null;
    }
    return url.toString();
  }

  /// Reads and deletes the parked sign-in and its callback, in one step.
  /// Null unless both are present; either way nothing is left behind.
  static OAuthRedirectReturn? take() {
    final pending = _get(_pendingKey);
    final callback = _get(_callbackKey);
    discard();
    if (pending == null || callback == null) return null;
    return OAuthRedirectReturn(pending: pending, callback: callback);
  }

  static void discard() {
    try {
      web.window.localStorage.removeItem(_pendingKey);
      web.window.localStorage.removeItem(_callbackKey);
    } catch (_) {
      // Storage disabled: nothing could have been parked either.
    }
  }

  static String? _get(String key) {
    try {
      return web.window.localStorage.getItem(key);
    } catch (_) {
      return null;
    }
  }
}
