// Mobile builds: sign-in uses the system browser and an App Link, never a
// full-page redirect, so there is nothing to park.
import 'oauth_redirect_store.dart';

class OAuthRedirectStore {
  const OAuthRedirectStore._();

  static bool get isInstalledWebApp => false;
  static bool get sendsWindowToSignIn => false;
  static void sendWindowToSignIn() {}
  static bool get frameSignInRequested => false;
  static String? get frameSignInReturn => null;
  static bool acceptFrameSignIn() => false;
  static String? get frameSignInSlug => null;
  static String? handBackUrl() => null;
  static bool adoptHandback() => false;
  static String? takeReturnTo() => null;
  static void goBackTo(String url) {}
  static void trace(String line) {}
  static String? get traceText => null;
  static bool get hasReturn => false;
  static void park(String pending) =>
      throw UnsupportedError('Redirect sign-in is web only');
  static void navigate(String url) =>
      throw UnsupportedError('Redirect sign-in is web only');
  static OAuthRedirectReturn? take() => null;
  static void discard() {}
}
