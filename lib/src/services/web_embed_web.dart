import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

/// The only sites that frame Zend: a ZApp's own address, `<slug>.z.usezend.app`, which is a page
/// Zend serves and which holds nothing but Zend. (The server allows no other page to frame it.)
bool _isZFrameHost(String host) => host.endsWith('.z.usezend.app') || host.endsWith('.z.localhost');

/// True when this page sits in an iframe on a `*.z.usezend.app` page.
bool runningInZendFrame() {
  final parent = web.window.parent;
  if (parent == null || parent.strictEquals(web.window).toDart) return false;
  // The frame's own parent: `ancestorOrigins` where the browser has it, the referrer where not.
  String? origin;
  final list = (web.window.location as JSObject).getProperty<JSAny?>('ancestorOrigins'.toJS);
  if (list.isA<JSObject>()) {
    final first = (list as JSObject).getProperty<JSAny?>('0'.toJS);
    if (first.isA<JSString>()) origin = (first as JSString).toDart;
  }
  origin ??= web.document.referrer;
  final host = Uri.tryParse(origin)?.host;
  return host != null && _isZFrameHost(host);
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
