/// Sign-in and the services behind the Ziro merchant app (`main_ziro.dart`).
///
/// Ziro is its own front door, but not its own accounts: a merchant is a Zend person. Signing in
/// here uses the same Google sign-in, with the same Google client, as the Zend app, so a person
/// gets the same account and the same balance in both. A different client id would give them a
/// different, empty one (`app_config.dart`).
///
/// This mirrors what `WelcomeScreen` does for sign-in and the same browser rules (a session ready
/// before the tap, a full-page trip to Google when installed on the home screen), without the
/// Zend app's state, which Ziro doesn't use. If one changes, change the other.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/widgets.dart' show VoidCallback;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../core/app_config.dart';
import '../../../models/api_exceptions.dart';
import '../../../services/api_client.dart';
import '../../../services/auth_service.dart';
import '../../../services/fx_service.dart';
import '../../../services/oauth_redirect_store.dart';
import '../../../services/sui_oauth_provider.dart';
import '../../../services/sui_salt_custody_service.dart';
import '../../../services/sui_zklogin_models.dart';
import '../../../services/sui_zklogin_service.dart';
import '../shared/ziro_service.dart';

/// Signing in didn't work. [message] is fit to show.
class ZiroSignInException implements Exception {
  const ZiroSignInException(this.message);
  final String message;

  @override
  String toString() => 'ZiroSignInException: $message';
}

const kZiroSignInFailed = "Couldn't sign you in. Please try again.";
const kZiroSignInNotReady = 'Almost ready. Tap again in a second.';

/// What the Ziro merchant app needs from sign-in. An interface so screens can be tested without
/// a network.
abstract class ZiroSession {
  /// The merchant's Ziro service, for as long as the app lives (it survives sign-out and in).
  ZiroService get service;

  /// Web only: this load is the return from a Google sign-in done by full-page redirect (the app
  /// installed on the home screen), and [finishRedirect] should run instead of showing sign-in.
  bool get returningFromGoogle;

  /// Someone is signed in (a session is stored). Also loads their display currency.
  Future<bool> restore();

  /// Gets a sign-in ready before the tap. A browser only opens Google's window while the tap that
  /// asked for it is still fresh, and getting a session takes a network round trip, so it can't
  /// happen after the tap.
  Future<void> warmSignIn();

  /// Signs in with Google. Throws [ZiroSignInException] with words to show. On a full-page
  /// redirect it returns while the page is leaving.
  Future<void> signIn();

  /// Finishes a sign-in that went to Google by full-page redirect. Throws [ZiroSignInException].
  Future<void> finishRedirect();

  /// Signs out here and ends the signed-in sessions.
  Future<void> signOut();

  /// Called when the server says the session is no longer valid (any request, any screen).
  VoidCallback? onSignedOut;
}

class ZiroLiveSession extends ZiroSession {
  ZiroLiveSession._(this._api, this._auth, this._zk, this._fx) : service = ZiroService(apiClient: _api, zkLogin: _zk) {
    _api.onUnauthorized = _sessionEnded;
  }

  factory ZiroLiveSession.create() {
    const storage = FlutterSecureStorage();
    final api = ApiClient(baseUrl: kApiBaseUrl, secureStorage: storage);
    final auth = AuthService(apiClient: api, secureStorage: storage);
    final custody = SuiSaltCustodyService(apiClient: api, secureStorage: storage);
    final zk = SuiZkLoginService(
      apiClient: api,
      saltCustody: custody,
      oauthProvider: GoogleZkLoginOAuthProvider(
        clientId: kZkLoginGoogleClientId,
        redirectUri: kIsWeb ? kZkLoginWebRedirectUri : kZkLoginRedirectUri,
        callbackUrlScheme: 'https',
        httpsHost: kZkLoginRedirectHost,
        httpsPath: kZkLoginRedirectPath,
        flow: SuiOAuthFlow.implicitIdToken,
      ),
    );
    return ZiroLiveSession._(api, auth, zk, FxService(apiClient: api));
  }

  final ApiClient _api;
  final AuthService _auth;
  final SuiZkLoginService _zk;
  final FxService _fx;

  @override
  final ZiroService service;

  PreparedZkLoginSignIn? _prepared;
  Future<void>? _warming;
  bool _signedIn = false;
  OAuthRedirectReturn? _returned;

  @override
  bool get returningFromGoogle => kIsWeb && OAuthRedirectStore.hasReturn;

  @override
  Future<bool> restore() async {
    final stored = await _auth.isAuthenticated();
    // Not a return from Google: whatever an abandoned trip left parked is cleared, so the
    // ephemeral key never lingers (see oauth_redirect_store.dart).
    if (kIsWeb && !stored && !returningFromGoogle) OAuthRedirectStore.discard();
    _signedIn = stored;
    if (stored) await _loadCurrency();
    return stored;
  }

  @override
  Future<void> warmSignIn() {
    if (!kIsWeb) return Future.value();
    return _warming ??= _warm().whenComplete(() => _warming = null);
  }

  Future<void> _warm() async {
    try {
      final prepared = await _zk.preparePublicSignIn();
      _prepared?.dispose();
      _prepared = prepared;
    } catch (error) {
      // The button says "getting ready" and the next tap retries. Never fall back to starting
      // one inside the tap: that's what hung Safari (see WelcomeScreen).
      debugPrint('Ziro sign-in pre-warm failed: $error');
    }
  }

  /// The warmed session if it's still good; otherwise it's dropped.
  PreparedZkLoginSignIn? _takeUsable() {
    final p = _prepared;
    _prepared = null;
    if (p == null) return null;
    if (p.isUsable) return p;
    p.dispose();
    return null;
  }

  @override
  Future<void> signIn() async {
    final prepared = _takeUsable();
    try {
      // Installed on the home screen: no popup (iPhone opens it in a separate sheet that can't
      // hand the result back). Go to Google in this window; the app reloads on return.
      if (kIsWeb && OAuthRedirectStore.isInstalledWebApp) {
        final session = prepared ?? await _zk.preparePublicSignIn();
        await _zk.redirectPublicSignIn(session);
        return;
      }
      // A browser window opened after a network wait is blocked, and on Safari it never answers.
      if (kIsWeb && prepared == null) {
        unawaited(warmSignIn());
        throw const ZiroSignInException(kZiroSignInNotReady);
      }
      await _signedInWith(() => _auth.signInWithGoogle(_zk, prepared: prepared));
    } on ZiroSignInException {
      rethrow;
    } catch (error) {
      throw _readable(error);
    } finally {
      // The session is single-use: a retry needs a fresh one.
      if (kIsWeb) unawaited(warmSignIn());
    }
  }

  @override
  Future<void> finishRedirect() async {
    final returned = _returned ??= OAuthRedirectStore.take();
    if (returned == null) throw const ZiroSignInException(kZiroSignInFailed);
    try {
      await _signedInWith(() => _auth.completeGoogleRedirect(_zk, returned));
      _returned = null;
    } catch (error) {
      _returned = null;
      throw _readable(error);
    }
  }

  Future<void> _signedInWith(Future<SuiZkLoginPublicSignIn> Function() attempt) async {
    await attempt();
    _signedIn = true;
    await _loadCurrency();
  }

  /// Amounts show in the person's own currency (chosen from where they signed up). Needs the
  /// rates, so it can't wait for the first screen that formats money.
  Future<void> _loadCurrency() async {
    try {
      await _fx.restoreNairaRate();
      unawaited(_fx.refreshNairaRate());
    } catch (error) {
      debugPrint('Ziro currency not loaded: $error');
    }
  }

  ZiroSignInException _readable(Object error) {
    if (error is ZiroSignInException) return error;
    if (error is SuiOAuthException) return ZiroSignInException(error.message);
    if (error is SuiZkLoginIdentityConflict) return ZiroSignInException(error.message);
    if (error is ApiException) return ZiroSignInException(error.userMessage);
    // Anything else has no words of its own. The detail goes to the console, not the screen: an
    // OAuth error can echo request parameters back. On web the usual cause is an origin that
    // isn't registered on the Google client, which Google answers inside its window.
    debugPrint('Ziro sign-in failed. Origin: ${kIsWeb ? Uri.base.origin : 'app'}. Error: $error');
    return const ZiroSignInException(kZiroSignInFailed);
  }

  /// The server said the session is dead (a 401): end it here, once, wherever it was noticed.
  void _sessionEnded() {
    if (!_signedIn) return;
    _signedIn = false;
    unawaited(_auth.logout());
    onSignedOut?.call();
  }

  @override
  Future<void> signOut() async {
    _signedIn = false;
    // Ends the server's sessions first: it needs the stored session to do so.
    try {
      await _zk.signOut();
    } catch (error) {
      debugPrint('Ziro sign-out: sessions not ended ($error)');
    }
    await _auth.logout();
  }
}
