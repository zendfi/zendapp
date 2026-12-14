import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';

/// Web: the hosted check page in an iframe allowed to use the camera. The page reports back with
/// postMessage; only messages from this iframe's window and the page's own origin count.
class LivenessPage extends StatefulWidget {
  const LivenessPage({super.key, required this.url});

  final String url;

  @override
  State<LivenessPage> createState() => _LivenessPageState();
}

class _LivenessPageState extends State<LivenessPage> {
  static int _seq = 0;
  late final String _viewType = 'liveness-iframe-${_seq++}';
  late final web.HTMLIFrameElement _frame;
  JSFunction? _listener;
  bool _loading = true;
  String? _error;

  /// False when the browser won't let the check page use the camera. That happens when this page
  /// was loaded before the server allowed it (a tab or home-screen app left open since then, or
  /// the offline copy): the browser keeps the rules the page was loaded with, and the check page
  /// fails with "Permission denied" without ever asking. Asked of the iframe itself, after it
  /// loads, so it reflects the header this page actually got plus `allow`. Null when the browser
  /// can't say (Safari, Firefox), in which case we just try.
  bool? _frameMayUseCamera() {
    try {
      final policy = (_frame as JSObject).getProperty<JSObject?>('featurePolicy'.toJS);
      if (policy == null) return null;
      return policy.callMethod<JSBoolean>('allowsFeature'.toJS, 'camera'.toJS).toDart;
    } catch (_) {
      return null;
    }
  }

  bool _needsRefresh = false;

  @override
  void initState() {
    super.initState();
    // Set `allow` before `src` so the first load already has the camera.
    _frame = web.HTMLIFrameElement()
      ..allow = 'camera'
      ..src = widget.url
      ..style.border = 'none'
      ..style.width = '100%'
      ..style.height = '100%';
    _frame.addEventListener(
      'load',
      ((web.Event _) {
        if (!mounted) return;
        // Once blocked, stay blocked (unloading the check page fires another load).
        final blocked = _needsRefresh || _frameMayUseCamera() == false;
        setState(() {
          _loading = false;
          _needsRefresh = blocked;
        });
        if (blocked && _frame.src != 'about:blank') _frame.src = 'about:blank';
      }).toJS,
    );
    ui_web.platformViewRegistry.registerViewFactory(_viewType, (int _) => _frame);
    final origin = Uri.parse(widget.url).origin;
    _listener = ((web.MessageEvent e) {
      if (e.origin != origin) return;
      final source = e.source;
      final child = _frame.contentWindow;
      if (child == null || source == null || !source.strictEquals(child).toDart) {
        return;
      }
      final data = e.data;
      if (!data.isA<JSString>() || !mounted) return;
      final msg = (data as JSString).toDart;
      if (msg == 'done') {
        Navigator.of(context).pop(true);
      } else if (msg == 'cancel') {
        Navigator.of(context).pop(false);
      } else if (msg == 'error') {
        setState(() => _error = 'That didn\'t go through. Try again.');
      }
    }).toJS;
    web.window.addEventListener('message', _listener);
  }

  @override
  void dispose() {
    if (_listener != null) web.window.removeEventListener('message', _listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        iconTheme: IconThemeData(color: zt.textPrimary),
      ),
      body: _needsRefresh
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Refresh Zend to use your camera',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: zt.textPrimary, fontSize: 18, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'This page was opened before an update. Refresh it, then try again.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: zt.textSecondary, fontSize: 15),
                    ),
                    const SizedBox(height: 20),
                    FilledButton(
                      onPressed: () => web.window.location.reload(),
                      child: const Text('Refresh'),
                    ),
                  ],
                ),
              ),
            )
          : _error != null
          ? Center(child: Text(_error!, style: TextStyle(color: zt.destructive)))
          : Stack(
              children: [
                HtmlElementView(viewType: _viewType),
                if (_loading) const Center(child: ZendLoader(size: 22)),
              ],
            ),
    );
  }
}
