// zkLogin OAuth callback for the web build (see kZkLoginWebRedirectUri in
// lib/main.dart). Two ways in:
//
//  * Popup (browser tab): hands the full callback URL (the id_token is in the
//    fragment) back to the app window using flutter_web_auth_2's protocol,
//    then closes. postMessage is pinned to our own origin so the token is
//    never delivered anywhere else.
//  * Same-window redirect (installed home-screen app, and a ZApp's own address
//    on a phone): the app parked its sign-in under zend-oauth-pending and sent
//    this window to Google. Store the callback beside it and go back to the
//    app, which finishes sign-in on start (lib/src/services/oauth_redirect_store.dart;
//    keys must match).
(function () {
  var href = window.location.href;

  function read(key) {
    try {
      return localStorage.getItem(key);
    } catch (e) {
      return null;
    }
  }

  // A parked sign-in means this window made the trip itself. That is decided by what the app
  // left behind, not by whether the window has an opener: a tab opened from another page keeps
  // its opener through the trip to Google, and it must not be mistaken for a popup. The popup
  // path never parks anything, and the app clears a stale one every time it starts.
  var parked = read('zend-oauth-pending') !== null;
  try {
    var t = (read('zend-oauth-trace') || '') + '\n' +
      new Date().toISOString().substr(11, 8) + ' top auth.html parked=' + parked + ' opener=' + !!window.opener;
    localStorage.setItem('zend-oauth-trace', t.split('\n').filter(Boolean).slice(-16).join('\n'));
  } catch (e) {}
  if (parked) {
    localStorage.setItem('zend-oauth-callback', href);
    // replace(), so this URL (and the token in it) leaves the history.
    window.location.replace(window.location.origin + '/');
    return;
  }

  if (window.opener) {
    window.opener.postMessage({ 'flutter-web-auth-2': href }, window.location.origin);
  } else {
    // The opener can be severed by Cross-Origin-Opener-Policy during the
    // Google round-trip; flutter_web_auth_2 polls this key and deletes it on read.
    try {
      localStorage.setItem('flutter-web-auth-2', href);
    } catch (e) {
      // Nothing can be handed back; the notice below says so.
    }
  }
  // Drop the token from this tab's URL and history before closing.
  history.replaceState(null, '', window.location.pathname);
  window.close();

  // A tab the browser won't close (one the person opened themselves) would sit on a blank
  // "Signing you in…" for good. If we are still here a moment later, say so and give a way back.
  setTimeout(function () {
    var why = [
      window.opener ? 'o' : '-',
      read('zend-oauth-return') !== null ? 'r' : '-',
      read('flutter-web-auth-2') !== null ? 'h' : '-',
    ].join('');
    var p = document.querySelector('p');
    if (!p) return;
    p.textContent = "That didn't go through. ";
    var a = document.createElement('a');
    a.href = '/';
    a.textContent = 'Back to Zend';
    p.appendChild(a);
    var small = document.createElement('small');
    small.textContent = ' (' + why + ')';
    p.appendChild(small);
  }, 1500);
})();
