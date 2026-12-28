import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/zend_state.dart';
import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../navigation/zend_routes.dart';

/// Opens identity verification for bank transfers. Returns true once verified.
Future<bool> showPajKycScreen(BuildContext context) async =>
    await pushZendSlide<bool>(context, const PajKycScreen()) ?? false;

/// PAJ hosts the checks (BVN or NIN, a code, a face check) on its own page. This
/// screen sends the user there and reads the outcome when they come back.
class PajKycScreen extends StatefulWidget {
  const PajKycScreen({super.key});

  @override
  State<PajKycScreen> createState() => _PajKycScreenState();
}

class _PajKycScreenState extends State<PajKycScreen>
    with WidgetsBindingObserver {
  String _status = 'NOT_STARTED';
  String? _declineCode;
  String? _link;
  String? _error;
  bool _loading = true;
  bool _starting = false;

  bool get _verified => _status == 'VERIFIED';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back from the browser.
    if (state == AppLifecycleState.resumed && !_verified) _refresh();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final api = ZendScope.read(context).walletService.apiClient;
    try {
      final data = await api.getPajKycStatus();
      if (!mounted) return;
      _apply(data);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _message(e, "Couldn't check your verification. Try again.");
      });
    }
  }

  void _apply(Map<String, dynamic> data) {
    setState(() {
      _status = data['status'] as String? ?? 'NOT_STARTED';
      _declineCode = data['decline_code'] as String?;
      if (_status == 'DECLINED') _link = null;
      _loading = false;
      _starting = false;
      _error = null;
    });
  }

  Future<void> _start() async {
    setState(() {
      _starting = true;
      _error = null;
    });
    final api = ZendScope.read(context).walletService.apiClient;
    try {
      final data = await api.startPajKyc();
      if (!mounted) return;
      _apply(data);
      final link = data['url'] as String?;
      if (link != null) {
        setState(() => _link = link);
        await _open(link);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = _message(e, "Couldn't start verification. Try again.");
      });
    }
  }

  Future<void> _open(String link) async {
    final opened = await launchUrl(
      Uri.parse(link),
      mode: LaunchMode.externalApplication,
    );
    if (!opened && mounted) {
      setState(() => _error = "Couldn't open the verification page.");
    }
  }

  String _message(Object e, String fallback) =>
      e is ApiException ? e.userMessage : fallback;

  (String, String) get _copy => switch (_status) {
    'VERIFIED' => (
      "You're verified",
      'You can now add money by bank transfer.',
    ),
    'IN_REVIEW' => (
      'Checking your details',
      "This needs a person to look at it. We'll let you know.",
    ),
    'DECLINED' => (
      "We couldn't verify you",
      _declineCode == 'ALREADY_LINKED'
          ? 'This identity is already linked to another Zend account.'
          : 'Check your details and try again.',
    ),
    _ => (
      'Verify your identity',
      'Required for bank transfers. Have your BVN or NIN, the phone linked '
          'to it (the code arrives on WhatsApp) and your camera ready. Our '
          'partner Paj runs the check.',
    ),
  };

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final (title, body) = _copy;
    final canStart =
        !_verified && _status != 'IN_REVIEW' && _declineCode != 'ALREADY_LINKED';
    final link = _link;

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: IconButton(
                  onPressed: () => Navigator.of(context).pop(_verified),
                  icon: Icon(
                    PhosphorIconsRegular.caretLeft,
                    color: zt.textPrimary,
                  ),
                ),
              ),
              if (_loading)
                const Expanded(child: Center(child: ZendLoader()))
              else ...[
                const Spacer(),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'Geist',
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    color: zt.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  body,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: 'Geist',
                    fontSize: 14,
                    height: 1.5,
                    color: zt.textSecondary,
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontFamily: 'Geist',
                      fontSize: 13,
                      color: ZendColors.destructive,
                    ),
                  ),
                ],
                const Spacer(),
                if (_verified)
                  PrimaryButton(
                    label: 'Continue',
                    onPressed: () => Navigator.of(context).pop(true),
                  )
                else ...[
                  if (canStart)
                    // Once a link exists, open it straight from the tap: a
                    // browser blocks pages opened after a network wait.
                    PrimaryButton(
                      label: link == null
                          ? 'Start verification'
                          : 'Open verification page',
                      isLoading: _starting,
                      onPressed: _starting
                          ? null
                          : () => link == null ? _start() : _open(link),
                    ),
                  TextButton(
                    onPressed: _refresh,
                    child: Text(
                      "I've finished, check again",
                      style: TextStyle(
                        fontFamily: 'Geist',
                        color: zt.textSecondary,
                      ),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}
