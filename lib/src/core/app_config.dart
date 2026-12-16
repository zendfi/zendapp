/// Settings both entry points share: the Zend app (`main.dart`) and the Ziro merchant app
/// (`main_ziro.dart`). They must stay identical for the two, so they live here and neither entry
/// point defines its own.
library;

const kApiBaseUrl = 'https://api.usezend.app';

/// Google OAuth client used for zkLogin sign-in.
///
/// **This must be the Web client id, and it must be the same value on every
/// platform.** A zkLogin Sui address is derived from `iss`, `aud`, `sub`, and the
/// user salt, and `aud` is this client id. Two client ids therefore produce two
/// different Sui addresses for the same Google account, and funds sent to one are
/// not spendable from the other.
///
/// The Android client id cannot be used here: Google documents the browser-based
/// OAuth flow for iOS and Desktop client types only, and directs Android to the
/// native Credential Manager SDK — which cannot set the OIDC `nonce` that zkLogin
/// requires. A Web client id is also the only kind a browser can use, so it is
/// the only value that lets zendapp and zendonline share one address.
///
/// `SUI_ZKLOGIN_GOOGLE_CLIENT_IDS` on the backend must contain this exact value,
/// or ID token verification fails on the `aud` claim.
const kZkLoginGoogleClientId =
    '896122105196-b2n7pk8f6brvngro80np66f99bh7vi8u.apps.googleusercontent.com';

/// Redirect target for the zkLogin OAuth round-trip.
///
/// Must be registered verbatim as an Authorized redirect URI on the Web client.
/// Google only accepts https redirects for a Web client, so this is an App Link
/// (Android) / Universal Link (iOS) rather than a custom scheme.
const kZkLoginRedirectUri = 'https://zdfi.me/auth/callback';
const kZkLoginRedirectHost = 'zdfi.me';
const kZkLoginRedirectPath = '/auth/callback';

/// Web redirect target: `auth.html` on whatever origin is serving the app
/// (https://app.usezend.app in production, `http://localhost:<port>` in dev).
/// Each origin used must be registered as an Authorized redirect URI *and*
/// an Authorized JavaScript origin on the same Google Web client.
String get kZkLoginWebRedirectUri => '${Uri.base.origin}/auth.html';

/// Where sign-in comes back to in the Ziro merchant app on a phone. Its own address, not
/// [kZkLoginRedirectUri]: that one belongs to the Zend app, and two apps claiming it would send a
/// Ziro sign-in to Zend. Must be registered verbatim as an Authorized redirect URI on the same Google
/// Web client, and match `android/app/src/ziro/AndroidManifest.xml`. (On the web it is the page's
/// own `auth.html`, as for Zend.)
const kZiroRedirectUri = 'https://ziro.usezend.app/auth/callback';
const kZiroRedirectHost = 'ziro.usezend.app';
const kZiroRedirectPath = '/auth/callback';
