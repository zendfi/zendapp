import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

/// The only sites that frame Zend: a ZApp's own address, `<slug>.z.usezend.app`, which is a page
/// Zend serves and which holds nothing but Zend. (The server allows no other page to frame it.)
bool _isZFrameHost(String host) => host.endsWith('.z.usezend.app') || host.endsWith('.z.localhost');

/// The frame's own parent: `ancestorOrigins` where the browser has it, the referrer where not.
String _frameParentOrigin() {
  String? origin;
  final list = (web.window.location as JSObject).getProperty<JSAny?>('ancestorOrigins'.toJS);
  if (list.isA<JSObject>()) {
    final first = (list as JSObject).getProperty<JSAny?>('0'.toJS);
    if (first.isA<JSString>()) origin = (first as JSString).toDart;
  }
  return origin ?? web.document.referrer;
}

/// True when this page sits in an iframe on a `*.z.usezend.app` page.
bool runningInZendFrame() {
  final parent = web.window.parent;
  if (parent == null || parent.strictEquals(web.window).toDart) return false;
  final host = Uri.tryParse(_frameParentOrigin())?.host;
  return host != null && _isZFrameHost(host);
}

/// True on a phone or tablet, where the pointer is a finger. Those browsers open a sign-in popup as
/// a separate tab and pause the page behind it, so the hand-back through shared storage is not
/// reliable there.
bool touchFirstDevice() => web.window.matchMedia('(pointer: coarse)').matches;

/// The address to come back to after a sign-in that took the whole window away: the ZApp's own
/// address, with the launch parameters this frame was opened with. Null outside a frame.
String? zendFrameReturnUrl() {
  if (!runningInZendFrame()) return null;
  final parent = Uri.tryParse(_frameParentOrigin());
  if (parent == null || parent.host.isEmpty) return null;
  final params = {...Uri.base.queryParameters}..remove('embed');
  return Uri(
    scheme: parent.scheme,
    host: parent.host,
    path: '/',
    queryParameters: params.isEmpty ? null : params,
  ).toString();
}

/// Sends the whole window (the page that holds this frame) to [url]. Google won't load in a frame.
void navigateZendFrameWindow(String url) {
  final top = web.window.top;
  if (top == null) return;
  // Setting `href` is one of the two things a page may do to another origin's `location`
  // (`replace` is the other). Reading `assign` off it throws a SecurityError.
  (top as JSObject).getProperty<JSObject>('location'.toJS).setProperty('href'.toJS, url.toJS);
}

/// Takes the whole window back to Zend, out of the frame.
void leaveZendFrame() {
  final top = web.window.top;
  if (top == null) return;
  (top as JSObject).getProperty<JSObject>('location'.toJS).callMethod<JSAny?>(
    'replace'.toJS,
    'https://app.usezend.app/'.toJS,
  );
}
