import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import '../../services/appkit_service.dart';
import 'zapp_bridge.dart';

/// On web the browser's own back button handles history, so this does nothing.
class ZAppHostHandle {
  Future<bool> back() async => false;
  void Function(String raw)? _push;

  /// Sends an event to the page (live room messages).
  void push(String raw) => _push?.call(raw);
}

/// Web host: a sandboxed iframe filling the window under Zend's bar. Only messages
/// from this iframe's window and a registered origin are handled. The sandbox omits
/// `allow-top-navigation`, so the app can't navigate Zend away.
class ZAppHost extends StatefulWidget {
  const ZAppHost({
    super.key,
    required this.app,
    required this.bridge,
    required this.handle,
    required this.onReady,
    required this.onLeave,
    this.path,
  });
  final ZAppDescriptor app;
  final ZAppBridge bridge;
  final ZAppHostHandle handle;
  final void Function(Color? background) onReady;
  final void Function(Uri uri) onLeave;
  final String? path;

  @override
  State<ZAppHost> createState() => _ZAppHostState();
}

class _ZAppHostState extends State<ZAppHost> {
  static int _seq = 0;
  late final String _viewType = 'zapp-iframe-${_seq++}';
  late final web.HTMLIFrameElement _frame;
  JSFunction? _listener;
  bool _readySent = false;

  @override
  void initState() {
    super.initState();
    _frame = web.HTMLIFrameElement()
      ..src = widget.app.entryUri(widget.path).toString()
      ..style.border = 'none'
      ..style.width = '100%'
      ..style.height = '100%'
      ..allow = 'clipboard-write';
    _frame.setAttribute(
      'sandbox',
      'allow-scripts allow-same-origin allow-forms allow-popups',
    );
    _frame.addEventListener(
      'load',
      ((web.Event _) {
        if (!_readySent && mounted) {
          _readySent = true;
          widget.onReady(null);
        }
      }).toJS,
    );
    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int _) => _frame,
    );
    // Block body, not `=>`: the arrow returns _onMessage's Future, and a
    // function passed to JS via toJS may only return void or a JS type.
    // (This regressed once already; keep it a block.)
    _listener = ((web.MessageEvent e) {
      unawaited(_onMessage(e));
    }).toJS;
    web.window.addEventListener('message', _listener);
    // Pushed events go only to the app's own origin.
    final origin = widget.app.entryUri(widget.path).origin;
    widget.handle._push = (raw) =>
        _frame.contentWindow?.postMessage(raw.toJS, origin.toJS);
  }

  Future<void> _onMessage(web.MessageEvent e) async {
    final origin = Uri.tryParse(e.origin);
    if (origin == null || !widget.app.allows(origin)) return;
    final child = _frame.contentWindow;
    // JS identity (===), not Dart `==`: Dart's equality inspects the object,
    // and touching a cross-origin window that way throws a SecurityError,
    // which silently dropped every message from the app.
    final source = e.source;
    if (child == null || source == null || !source.strictEquals(child).toDart) {
      return;
    }
    final data = e.data;
    if (!data.isA<JSString>()) return;
    final reply = await widget.bridge.handleRaw((data as JSString).toDart);
    if (reply == null || !mounted) return;
    _frame.contentWindow?.postMessage(reply.toJS, e.origin.toJS);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // An iframe is a separate document, so clicks inside its rectangle never
    // reach Flutter, even where a Zend sheet or dialog is drawn on top of it.
    // While anything is open over the app (its menu, "Leave Zend?", a payment
    // confirmation from the bridge), let clicks fall through to Flutter.
    final onTop = ModalRoute.isCurrentOf(context) ?? true;
    _frame.style.pointerEvents = onTop ? 'auto' : 'none';
  }

  @override
  void dispose() {
    if (_listener != null) web.window.removeEventListener('message', _listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView(viewType: _viewType);
}

/// Zend's controls for a running ZApp on the web: a small pill in the top-right corner that shrinks
/// to a faint handle after a few seconds, like the one on the phone. There is no bar, so the app
/// gets the whole window.
///
/// It is drawn as real page elements, not a Flutter widget. The app sits in an iframe, which is a
/// separate document: clicks inside its rectangle never reach Flutter, even on a widget drawn above
/// it, so a Flutter pill there could be seen but not pressed. Page elements above the iframe can.
class ZAppWebPill extends StatefulWidget {
  const ZAppWebPill({
    super.key,
    required this.name,
    required this.iconUrl,
    required this.onMenu,
    this.onClose,
  });
  final String name;
  final String? iconUrl;
  final VoidCallback onMenu;

  /// Back to Zend. Null at a ZApp's own address, where the app is the page and there is nothing to
  /// go back to: the pill then only has the menu (report, disconnect).
  final VoidCallback? onClose;

  @override
  State<ZAppWebPill> createState() => _ZAppWebPillState();
}

class _ZAppWebPillState extends State<ZAppWebPill> {
  static const _styleId = 'zapp-pill-style';
  static const _css = '''
.zapp-pill{position:fixed;top:12px;right:12px;z-index:2147483000;display:flex;align-items:center;height:36px;
  border-radius:999px;background:rgba(15,15,14,.6);color:#fff;font:600 13px Geist,system-ui,sans-serif;
  -webkit-backdrop-filter:blur(10px);backdrop-filter:blur(10px);box-shadow:0 8px 22px -10px rgba(0,0,0,.55);
  transition:opacity .25s ease}
.zapp-pill button{all:unset;box-sizing:border-box;cursor:pointer;display:grid;place-items:center;width:30px;height:30px;
  border-radius:50%;color:#fff;font:600 15px/1 system-ui,sans-serif}
.zapp-pill button:hover{background:rgba(255,255,255,.16)}
.zapp-pill button:focus-visible{outline:2px solid #fff;outline-offset:1px}
.zapp-pill .zp-body{display:none;align-items:center;gap:6px;padding:0 3px 0 8px}
.zapp-pill .zp-icon{width:22px;height:22px;border-radius:6px;object-fit:cover;background:rgba(255,255,255,.2);
  display:grid;place-items:center;font-size:12px}
.zapp-pill .zp-name{max-width:150px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;padding-right:4px}
.zapp-pill.open .zp-body{display:flex}
.zapp-pill.open .zp-handle{display:none}
.zapp-pill:not(.open){width:30px;height:30px;justify-content:center;opacity:.4}
.zapp-pill:not(.open):hover,.zapp-pill:not(.open):focus-within{opacity:.95}
@media (prefers-reduced-motion:reduce){.zapp-pill{transition:none}}
''';

  late final web.HTMLElement _root;
  final List<(web.EventTarget, String, JSFunction)> _listeners = [];
  Timer? _timer;

  web.HTMLElement _el(String tag, [String? cls]) {
    final e = web.document.createElement(tag) as web.HTMLElement;
    if (cls != null) e.className = cls;
    return e;
  }

  void _on(web.EventTarget target, String type, void Function() fn) {
    final f = ((web.Event _) => fn()).toJS;
    target.addEventListener(type, f);
    _listeners.add((target, type, f));
  }

  @override
  void initState() {
    super.initState();
    if (web.document.getElementById(_styleId) == null) {
      final style = web.document.createElement('style')..id = _styleId;
      style.textContent = _css;
      web.document.head!.append(style);
    }
    _root = _el('div', 'zapp-pill open')
      ..setAttribute('role', 'group')
      ..setAttribute('aria-label', 'Zend controls for ${widget.name}');

    final handle = _el('button', 'zp-handle')
      ..setAttribute('type', 'button')
      ..setAttribute('aria-label', 'Show Zend controls')
      ..textContent = '\u2039';
    final body = _el('div', 'zp-body');
    final icon = widget.iconUrl;
    if (icon != null) {
      final img = web.document.createElement('img') as web.HTMLImageElement
        ..className = 'zp-icon'
        ..src = icon
        ..alt = ''
        ..referrerPolicy = 'no-referrer';
      body.append(img);
    } else {
      body.append(
        _el('span', 'zp-icon')
          ..textContent = widget.name.isEmpty ? '?' : widget.name[0].toUpperCase(),
      );
    }
    body.append(_el('span', 'zp-name')..textContent = widget.name);
    final more = _el('button')
      ..setAttribute('type', 'button')
      ..setAttribute('aria-label', 'More')
      ..textContent = '\u22EF';
    final onClose = widget.onClose;
    body.append(more);
    if (onClose != null) {
      final close = _el('button')
        ..setAttribute('type', 'button')
        ..setAttribute('aria-label', 'Back to Zend')
        ..textContent = '\u2715';
      body.append(close);
      _on(close, 'click', onClose);
    }
    _root
      ..append(handle)
      ..append(body);

    _on(handle, 'click', () => _open(true));
    _on(more, 'click', widget.onMenu);
    _on(_root, 'mouseenter', () {
      _timer?.cancel();
      _open(false);
    });
    _on(_root, 'mouseleave', _schedule);
    _on(_root, 'focusin', () => _timer?.cancel());
    web.document.body!.append(_root);
    _schedule();
  }

  /// Shows the full pill, then folds it away again after a few seconds.
  void _open(bool schedule) {
    _root.classList.add('open');
    if (schedule) _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 3), () {
      // Leave it open while a button inside has keyboard focus.
      if (web.document.activeElement != null && _root.contains(web.document.activeElement)) return;
      _root.classList.remove('open');
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Hidden while a Zend sheet or dialog is open over the app, so it isn't drawn on top of it.
    final onTop = ModalRoute.isCurrentOf(context) ?? true;
    _root.style.display = onTop ? '' : 'none';
  }

  @override
  void dispose() {
    _timer?.cancel();
    for (final (target, type, f) in _listeners) {
      target.removeEventListener(type, f);
    }
    _root.remove();
    super.dispose();
  }

  // A Positioned child, always. A plain zero-size child in a Stack makes the whole Stack zero
  // size when its other children are Positioned.fill, and the app disappears: a blank screen.
  @override
  Widget build(BuildContext context) =>
      const Positioned(left: 0, top: 0, child: SizedBox.shrink());
}
