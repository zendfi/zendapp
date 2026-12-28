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
final _returnHost = RegExp(r'^[a-z0-9][a-z0-9-]{0,29}[a-z0-9]\.z\.usezend\.app$');

class OAuthRedirectStore {
  const OAuthRedirectStore._();

  /// True when running from the home screen rather than a browser tab.
  ///
  /// `display-mode: standalone` covers Android and current iOS; the
  /// non-standard `navigator.standalone` covers older iOS.
  static bool get isInstalledWebApp {
    // Inside a ZApp's own address Zend is in a frame, and Google won't load in one: use the popup.
    if (runningInZendFrame()) return false;
    if (web.window.matchMedia('(display-mode: standalone)').matches) {
      return true;
    }
    final legacy = (web.window.navigator as JSObject).getProperty<JSAny?>(
      'standalone'.toJS,
    );
    return legacy.isA<JSBoolean>() && (legacy as JSBoolean).toDart;
  }

  /// True when sign-in should take the whole window to Google and back instead of opening a popup.
  ///
  /// That is the installed app, and a ZApp's own address on a phone. A phone opens the popup as
  /// another tab and pauses the page behind it, and inside a frame the token has to cross back
  /// through storage the paused page may not read; a full-window trip has no hand-back at all.
  static bool get signsInByRedirect =>
      isInstalledWebApp || (runningInZendFrame() && touchFirstDevice());

  /// True when auth.html has handed back a Google callback for us.
  static bool get hasReturn => _get(_callbackKey) != null;

  static void park(String pending) {
    web.window.localStorage.removeItem(_callbackKey);
    web.window.localStorage.setItem(_pendingKey, pending);
    // In a ZApp's own address, remember where to come back to: the app's address, not Zend's.
    final back = zendFrameReturnUrl();
    if (back == null) {
      web.window.localStorage.removeItem(_returnKey);
    } else {
      web.window.localStorage.setItem(
        _returnKey,
        '${DateTime.now().millisecondsSinceEpoch}|$back',
      );
    }
  }

  /// Leaves the app for [url]. In a frame that means the page around it, since Google won't load
  /// inside one. A tap is still the last thing that happened, so no extra permission is needed.
  static void navigate(String url) {
    if (runningInZendFrame()) {
      navigateZendFrameWindow(url);
    } else {
      web.window.location.assign(url);
    }
  }

  /// Goes back to [url] without leaving this page in the history.
  static void goBackTo(String url) => web.window.location.replace(url);

  /// The ZApp address a redirect sign-in began on, once, or null. Only a recent
  /// `https://<slug>.z.usezend.app/` address counts, so a stale or edited value can't send anyone
  /// elsewhere.
  static String? takeReturnTo() {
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
    final url = Uri.tryParse(raw.substring(bar + 1));
    if (url == null ||
        url.scheme != 'https' ||
        url.hasPort ||
        url.userInfo.isNotEmpty ||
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
