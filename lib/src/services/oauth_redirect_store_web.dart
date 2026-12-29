import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'dart:math' show Random;

import 'package:web/web.dart' as web;

import 'web_embed_web.dart';

import 'oauth_redirect_store.dart';

// Keys shared with web/auth.js. Change them together.
const _pendingKey = 'zend-oauth-pending';
const _callbackKey = 'zend-oauth-callback';
// Written here only; web/auth.js never touches it.
const _returnKey = 'zend-oauth-return';
const _returnTtlMs = 15 * 60 * 1000;
const _traceKey = 'zend-oauth-trace';
const _requestParam = 'zsignin';
const _nonceParam = 'znonce';
const _handbackParam = 'zsi';
// The frame's one-time code, kept in the frame's own storage; and the copy Zend's own page holds
// while the trip to Google is under way.
const _sentNonceKey = 'zend-oauth-nonce';
const _heldNonceKey = 'zend-oauth-hb-nonce';
final _nonceShape = RegExp(r'^[A-Za-z0-9_-]{16,64}$');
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

  /// A short, secret-free trail of where a redirect sign-in has been (page, step, yes/no). It is
  /// always written, and shown on the welcome screen only when the address has `zdebug=1`, so a
  /// failure on a phone can be read off the screen. Never put tokens or keys in it.
  static void trace(String line) {
    try {
      final at = DateTime.now().toIso8601String().substring(11, 19);
      final where = runningInZendFrame() ? 'frame' : 'top';
      final lines = (_get(_traceKey) ?? '').split('\n').where((l) => l.isNotEmpty).toList()
        ..add('$at $where $line');
      final keep = lines.length > 16 ? lines.sublist(lines.length - 16) : lines;
      web.window.localStorage.setItem(_traceKey, keep.join('\n'));
    } catch (_) {}
  }

  /// The trail, only when this address asks for it.
  static String? get traceText =>
      Uri.base.queryParameters['zdebug'] == '1' ? _get(_traceKey) : null;

  /// True when auth.html has handed back a Google callback for us.
  static bool get hasReturn => _get(_callbackKey) != null;

  static void park(String pending) {
    web.window.localStorage.removeItem(_callbackKey);
    web.window.localStorage.setItem(_pendingKey, pending);
    trace('parked sign-in');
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
    // A one-time code only this frame knows. It comes back with the sign-in, so a sign-in someone
    // else made can't be pushed into this frame through a crafted link.
    final nonce = _newNonce();
    try {
      web.window.localStorage.setItem(
        _sentNonceKey,
        '${DateTime.now().millisecondsSinceEpoch}|$nonce',
      );
    } catch (_) {}
    final query = Uri(
      queryParameters: {_requestParam: 'google', _returnParam: ?back, _nonceParam: nonce},
    ).query;
    trace('tap: sending window, return=${back != null}');
    navigateZendFrameWindow('${Uri.base.origin}/?$query');
  }

  static String _newNonce() {
    final r = Random.secure();
    return base64Url.encode(List<int>.generate(24, (_) => r.nextInt(256))).replaceAll('=', '');
  }

  /// True on Zend's own page when it was opened to start a sign-in for a ZApp's own address.
  static bool get frameSignInRequested =>
      !runningInZendFrame() && Uri.base.queryParameters[_requestParam] == 'google';

  /// The ZApp address the request asked to come back to, if it names a real one.
  static String? get frameSignInReturn => _validReturn(Uri.base.queryParameters[_returnParam]);

  /// The ZApp the request came from (`gist` for `gist.z.usezend.app`), so Zend's own page can show
  /// that app's entry screen while it starts the trip to Google, not Zend's.
  static String? get frameSignInSlug {
    final host = Uri.tryParse(frameSignInReturn ?? '')?.host;
    return host?.split('.').first;
  }

  /// Takes the request in the address, once: remembers where to come back to. False if there was
  /// no request.
  static bool acceptFrameSignIn() {
    if (!frameSignInRequested) return false;
    final back = frameSignInReturn;
    final nonce = Uri.base.queryParameters[_nonceParam];
    try {
      if (nonce != null && _nonceShape.hasMatch(nonce)) {
        web.window.localStorage.setItem(_heldNonceKey, nonce);
      } else {
        web.window.localStorage.removeItem(_heldNonceKey);
      }
    } catch (_) {}
    trace('zsignin page, return=${back != null}');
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

  /// Zend's own page, back from Google, for a sign-in begun at a ZApp's own address. Returns the
  /// address to go to: the ZApp's, carrying the saved sign-in in the part after `#`, which is
  /// never sent to any server. The ZApp's page moves it into the frame and clears it from the
  /// address bar. Null when there is no ZApp to return to.
  ///
  /// This is how the sign-in crosses over because the frame cannot be assumed to see what this page
  /// saved: on a phone the two keep separate storage.
  static String? handBackUrl() {
    final back = takeReturnTo();
    if (back == null) return null;
    final nonce = _get(_heldNonceKey);
    final pending = _get(_pendingKey);
    final callback = _get(_callbackKey);
    try {
      web.window.localStorage.removeItem(_heldNonceKey);
    } catch (_) {}
    discard();
    trace('handing back: nonce=${nonce != null} pending=${pending != null} callback=${callback != null}');
    if (nonce == null || pending == null || callback == null) return back;
    final packed = base64Url
        .encode(utf8.encode(jsonEncode({'n': nonce, 'p': pending, 'c': callback})))
        .replaceAll('=', '');
    return Uri.parse(back).replace(fragment: '$_handbackParam=$packed').toString();
  }

  /// In the frame: takes a sign-in handed back through the address (see [handBackUrl]) and saves it
  /// where [take] looks, then clears the address. Only accepted with the one-time code this frame
  /// sent out, within 15 minutes, and only for Zend's own callback address.
  static bool adoptHandback() {
    if (!runningInZendFrame()) return false;
    final frag = Uri.base.fragment;
    if (!frag.startsWith('$_handbackParam=')) return false;
    // Gone from the address first, whatever happens next.
    try {
      final here = Uri.base;
      web.window.history.replaceState(
        null,
        '',
        '${here.path}${here.hasQuery ? '?${here.query}' : ''}',
      );
    } catch (_) {}
    try {
      final packed = frag.substring(_handbackParam.length + 1);
      if (packed.isEmpty || packed.length > 8000) return false;
      final data = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(packed))));
      if (data is! Map) return false;
      final nonce = data['n'], pending = data['p'], callback = data['c'];
      if (nonce is! String || pending is! String || callback is! String) return false;
      final sent = _get(_sentNonceKey);
      try {
        web.window.localStorage.removeItem(_sentNonceKey);
      } catch (_) {}
      final bar = sent?.indexOf('|') ?? -1;
      if (sent == null || bar < 1) return false;
      final at = int.tryParse(sent.substring(0, bar));
      if (at == null ||
          DateTime.now().millisecondsSinceEpoch - at > _returnTtlMs ||
          sent.substring(bar + 1) != nonce) {
        trace('handback refused: code does not match');
        return false;
      }
      if (!callback.startsWith('${Uri.base.origin}/auth.html') ||
          pending.length > 4000 ||
          callback.length > 6000) {
        trace('handback refused: not Zend\'s own callback');
        return false;
      }
      web.window.localStorage.setItem(_pendingKey, pending);
      web.window.localStorage.setItem(_callbackKey, callback);
      trace('handback adopted');
      return true;
    } catch (_) {
      trace('handback unreadable');
      return false;
    }
  }

  /// Reads and deletes the parked sign-in and its callback, in one step.
  /// Null unless both are present; either way nothing is left behind.
  static OAuthRedirectReturn? take() {
    final pending = _get(_pendingKey);
    final callback = _get(_callbackKey);
    trace('take: pending=${pending != null} callback=${callback != null}');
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
