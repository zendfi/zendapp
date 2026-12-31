import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/zend_format.dart';
import '../../core/zend_state.dart';
import '../../design/zend_keypad.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import '../../services/offline_pay_service.dart';
import '../../models/api_exceptions.dart';

/// Forces the screen on in builds made with `--dart-define=ZEND_OFFLINE_TEST=true`.
/// Otherwise it shows only for accounts the server lists in
/// `ZEND_OFFLINE_TEST_EMAILS` (see [OfflinePayGate]).
const bool kOfflinePayTest = bool.fromEnvironment('ZEND_OFFLINE_TEST');

/// The commit this build came from (set by CI), shown so a stale tab is easy to spot.
const String _kBuild = String.fromEnvironment(
  'ZEND_BUILD',
  defaultValue: 'local',
);

/// Builds [builder] only when paying without signal is on for this account.
class OfflinePayGate extends StatelessWidget {
  const OfflinePayGate({super.key, required this.builder});
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    if (kOfflinePayTest) return builder(context);
    return FutureBuilder<bool>(
      future: OfflinePayService.isAvailable(
        ZendScope.of(context).walletService.apiClient,
      ),
      builder: (context, snap) =>
          snap.data == true ? builder(context) : const SizedBox.shrink(),
    );
  }
}

/// Test screen for paying without signal (R21, task 0.9). See
/// `.kiro/specs/appkit-primitives/offline-test.md` for the two-phone steps.
class OfflinePayScreen extends StatefulWidget {
  const OfflinePayScreen({super.key});

  @override
  State<OfflinePayScreen> createState() => _OfflinePayScreenState();
}

class _OfflinePayScreenState extends State<OfflinePayScreen> {
  // Built once. `didChangeDependencies` runs again every time the app model notifies, so
  // assigning a `late final` there threw LateInitializationError on the second run.
  OfflinePayService? _svcInstance;
  OfflinePayService get _svc => _svcInstance!;
  bool _busy = false;
  String? _message;
  String? _receiveCode;
  String? _paymentCode;
  ReceiveCode? _payee;
  final _amount = TextEditingController();
  final AmountEntry _entry = AmountEntry.current();
  Timer? _tick;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final model = ZendScope.of(context);
    _svcInstance ??= OfflinePayService(
      api: model.walletService.apiClient,
      zkLogin: model.zkLoginService,
    );
    _tick ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _tick?.cancel();
    _amount.dispose();
    _amountFocus.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await f();
    } on OfflinePayException catch (e) {
      _message = e.message;
    } catch (e) {
      _message = friendlyError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _getReady() => _run(() async {
    final model = ZendScope.of(context);
    final until = await _svc.getReady();
    _receiveCode = _svc.receiveCode(
      username: model.zendtagIsPlaceholder ? null : model.currentZendtag,
      name: model.currentDisplayName,
    );
    _message = 'Ready. Keep Zend open. Works until ${formatDateTime(until)}.';
  });

  Future<String?> _scan(String title) => Navigator.of(
    context,
  ).push<String>(MaterialPageRoute(builder: (_) => _ScanPage(title: title)));

  final _amountFocus = FocusNode();

  void _toast(String text) => ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _scanPayee() async {
    final raw = await _scan("Scan the other person's receive code");
    if (raw == null || !mounted) return;
    _usePayee(raw);
  }

  /// A scanned or pasted receive code: say clearly what happened.
  void _usePayee(String raw) {
    final code = OfflinePayService.readReceiveCode(raw);
    if (code == null) {
      final seen = raw.length > 40 ? '${raw.substring(0, 40)}…' : raw;
      setState(() => _message = null);
      _toast(
        OfflinePayService.isPaymentCode(raw)
            ? "That's a payment code. Scan it under Receive instead."
            : "That isn't a Zend receive code (read: $seen)",
      );
      return;
    }
    setState(() {
      _payee = code;
      _paymentCode = null;
      _message = null;
    });
    _toast('Paying ${code.label}. Enter an amount.');
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _amountFocus.requestFocus(),
    );
  }

  Future<void> _pastePayee() async {
    final t = (await Clipboard.getData('text/plain'))?.text;
    if (!mounted) return;
    if (t == null || t.trim().isEmpty) {
      _toast('Nothing to paste. Copy their receive code first.');
      return;
    }
    _usePayee(t);
  }

  Future<void> _pay() => _run(() async {
    final usd = _entry.usd(_amount.text);
    _paymentCode = await _svc.pay(_payee!, usd);
    _message = 'Signed with no signal. Show this to ${_payee!.label}.';
  });

  Future<void> _collect([String? pasted]) async {
    final model = ZendScope.of(context);
    final raw = pasted ?? await _scan('Scan the payment code');
    if (raw == null) return;
    await _run(() async {
      final r = await _svc.collect(raw);
      final usd = (r['amount_usd'] as num?)?.toDouble() ?? 0;
      _message =
          'Received ${formatMoney(usd)}${r['from'] != null ? ' from @${r['from']}' : ''}.';
      unawaited(model.fetchBalance());
    });
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final until = _svc.readyUntil;
    TextStyle s(double size, {FontWeight w = FontWeight.w400, Color? c}) =>
        TextStyle(
          fontFamily: 'Geist',
          fontSize: size,
          fontWeight: w,
          color: c ?? zt.textPrimary,
        );
    Widget qr(String data) => Center(
      child: Container(
        color: Colors.white,
        padding: const EdgeInsets.all(12),
        child: QrImageView(
          data: data,
          size: 280,
          errorCorrectionLevel: QrErrorCorrectLevel.L,
        ),
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Pay without signal (test)')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            until == null
                ? 'Not ready. While you have signal, tap Get ready, then keep Zend open.'
                : 'Ready until ${formatDateTime(until)}. Keep Zend open.',
            style: s(14, c: zt.textSecondary),
          ),
          const SizedBox(height: 10),
          PrimaryButton(
            label: until == null ? 'Get ready' : 'Get ready again',
            isLoading: _busy && until == null,
            onPressed: _busy ? null : _getReady,
          ),
          Text(
            'Build ${_kBuild.length > 7 ? _kBuild.substring(0, 7) : _kBuild}',
            style: s(11, c: zt.textSecondary),
          ),
          if (_message != null) ...[
            const SizedBox(height: 12),
            Text(_message!, style: s(14, w: FontWeight.w600)),
          ],
          const Divider(height: 36),
          Text('Receive', style: s(17, w: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            'Show this to the person paying you.',
            style: s(13, c: zt.textSecondary),
          ),
          const SizedBox(height: 10),
          if (_receiveCode != null) ...[
            qr(_receiveCode!),
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: _receiveCode!));
                if (!mounted) return;
                _toast('Receive code copied');
              },
              child: const Text('Copy receive code'),
            ),
          ] else
            Text(
              'Tap Get ready to make your code.',
              style: s(13, c: zt.textSecondary),
            ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: _busy ? null : () => _collect(),
            child: const Text('Scan a payment code (needs signal)'),
          ),
          TextButton(
            onPressed: _busy
                ? null
                : () async {
                    final t = (await Clipboard.getData('text/plain'))?.text;
                    if (t != null && OfflinePayService.isPaymentCode(t)) {
                      await _collect(t);
                    }
                  },
            child: const Text('Paste a payment code'),
          ),
          const Divider(height: 36),
          Text('Pay', style: s(17, w: FontWeight.w700)),
          const SizedBox(height: 6),
          Text('Works in airplane mode.', style: s(13, c: zt.textSecondary)),
          const SizedBox(height: 10),
          OutlinedButton(
            onPressed: _busy ? null : _scanPayee,
            child: Text(
              _payee == null
                  ? 'Scan their receive code'
                  : 'Paying ${_payee!.label} (scan again)',
            ),
          ),
          TextButton(
            onPressed: _busy ? null : _pastePayee,
            child: const Text('Paste a receive code'),
          ),
          if (_payee != null) ...[
            TextField(
              controller: _amount,
              focusNode: _amountFocus,
              inputFormatters: [AmountInputFormatter(whole: _entry.whole)],
              keyboardType: TextInputType.numberWithOptions(
                decimal: !_entry.whole,
              ),
              decoration: InputDecoration(
                labelText: 'Amount',
                prefixText: _entry.symbol,
              ),
            ),
            const SizedBox(height: 10),
            PrimaryButton(
              label: 'Confirm payment',
              isLoading: _busy,
              onPressed: _busy ? null : _pay,
            ),
          ],
          if (_paymentCode != null) ...[
            const SizedBox(height: 16),
            qr(_paymentCode!),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: _paymentCode!));
                    if (!mounted) return;
                    setState(
                      () => _message = 'Copied. Paste it on the other device.',
                    );
                  },
                  child: const Text('Copy code'),
                ),
                TextButton(
                  onPressed: () => Share.share(_paymentCode!),
                  child: const Text('Share'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ScanPage extends StatefulWidget {
  const _ScanPage({required this.title});
  final String title;
  @override
  State<_ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<_ScanPage> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    returnImage: false,
  );
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: MobileScanner(
      controller: _controller,
      onDetect: (capture) {
        final v = capture.barcodes.firstOrNull?.rawValue;
        if (v == null || _done) return;
        _done = true;
        Navigator.of(context).pop(v);
      },
    ),
  );
}
