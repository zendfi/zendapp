/// Ziro for merchants. Loads the merchant and this phone's registration, then shows onboarding,
/// phone setup or the till.
///
/// Two homes use it: the Zend app's built-in `ziro` ZApp (design §13, through `ZendZiroHome`) and
/// the Ziro merchant app (`main_ziro.dart`). It takes its [ZiroService] rather than reading the
/// Zend app's state, so the second needs none of it.
library;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../models/api_exceptions.dart' show ApiException;

import '../../../design/zend_primitives.dart';
import '../../../design/zend_tokens.dart';
import '../shared/ziro_copy.dart';
import '../shared/ziro_models.dart';
import '../shared/ziro_service.dart';
import 'ziro_activity.dart';
import 'ziro_sign_out_menu.dart';
import 'ziro_till.dart';

class ZiroHome extends StatefulWidget {
  const ZiroHome({super.key, required this.service, this.onSignOut});

  final ZiroService service;

  /// Set in the Ziro merchant app, where nothing else offers it: adds "Sign out" to the menu.
  final VoidCallback? onSignOut;

  @override
  State<ZiroHome> createState() => _ZiroHomeState();
}

class _ZiroHomeState extends State<ZiroHome> {
  late final ZiroService _svc = widget.service;
  bool _started = false;
  ZiroConfig? _config;
  ZiroMerchant? _merchant;
  ZiroDeviceRecord? _device;
  /// This device's old registration, replaced when it sets up again.
  String? _replaces;
  String? _error;
  bool _loading = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      _load();
    }
  }

  Future<void> _load() async {
    final svc = _svc;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final c = await svc.config(refresh: true);
      ZiroMerchant? m;
      ZiroDeviceRecord? d;
      String? replaces;
      if (c.enabled) {
        m = await svc.api.myMerchant();
        d = await svc.savedDevice();
        // A record from another business on this device (a different Zend account) isn't ours
        // to replace; an expired one of ours is replaced instead of adding a new till.
        if (d != null && d.merchantId != null && m != null && d.merchantId != m.id) {
          d = null;
        } else if (d != null && !d.fresh) {
          replaces = d.deviceId;
          d = null;
        }
        // Warm the palm models while the merchant looks at the screen.
        // Only the hand finder: the till sends crops, read by the enclave's own model.
        if (m != null && m.active && d != null) svc.vision.prepare(palmModel: false).ignore();
      }
      if (!mounted) return;
      setState(() {
        _config = c;
        _merchant = m;
        _device = d;
        _replaces = replaces;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = ziroErrorText(e);
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    Widget body;
    if (_loading) {
      body = const Center(child: ZendLoader());
    } else if (_error != null) {
      body = ZendErrorState(title: _error!, subtitle: '', onRetry: _load);
    } else if (_config?.enabled != true) {
      body = const ZendErrorState(title: "Ziro isn't available yet", subtitle: 'Check back soon.');
    } else if (_merchant == null || !_merchant!.active) {
      body = _Onboarding(svc: _svc, config: _config!, merchant: _merchant, onDone: _load, standalone: widget.onSignOut != null);
    } else if (_device == null) {
      body = _PhoneSetup(svc: _svc, merchantId: _merchant!.id, replaces: _replaces, onDone: _load);
    } else {
      return ZiroTill(svc: _svc, merchant: _merchant!, device: _device!, config: _config!, onSignOut: widget.onSignOut, onDeviceLost: _deviceLost);
    }
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      appBar: AppBar(
        backgroundColor: zt.bgPrimary,
        elevation: 0,
        title: Text('Ziro', style: TextStyle(color: zt.textPrimary)),
        iconTheme: IconThemeData(color: zt.textPrimary),
        actions: [
          if (_merchant?.active == true)
            IconButton(
              icon: const Icon(Icons.receipt_long),
              onPressed: _openActivity,
            ),
          if (widget.onSignOut != null) ZiroSignOutMenu(onSignOut: widget.onSignOut!),
        ],
      ),
      body: SafeArea(child: body),
    );
  }

  Future<void> _openActivity() async {
    final removed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => ZiroActivityScreen(svc: _svc, merchant: _merchant!)),
    );
    if (removed == true) await _deviceLost();
  }

  /// The server no longer takes this phone as a till (removed from the list, or refused): forget
  /// the saved registration and show the phone set-up. Otherwise it stayed on the till, failing.
  Future<void> _deviceLost() async {
    await _svc.forgetThisPhone();
    if (mounted) await _load();
  }
}

class _Onboarding extends StatefulWidget {
  const _Onboarding({required this.svc, required this.config, required this.merchant, required this.onDone, this.standalone = false});
  final ZiroService svc;
  final ZiroConfig config;
  final ZiroMerchant? merchant;
  final VoidCallback onDone;

  /// The Ziro merchant app, which has no real-person check of its own (the Zend app does).
  final bool standalone;

  @override
  State<_Onboarding> createState() => _OnboardingState();
}

class _OnboardingState extends State<_Onboarding> {
  final _name = TextEditingController();
  String _category = 'Food and drink';
  List<ZiroCampus> _campuses = const [];
  String? _campus;
  bool _campusesLoaded = false;
  bool _busy = false;
  String? _error;
  /// Selling needs the real-person check, which is done in the Zend app, not here.
  bool _needsBadge = false;

  /// With no campuses listed there is nothing to choose, so it isn't asked.
  bool get _campusOptional => _campusesLoaded && _campuses.isEmpty;

  static const _categories = ['Food and drink', 'Shop', 'Books and print', 'Services', 'Transport', 'Other'];

  @override
  void initState() {
    super.initState();
    widget.svc.api.campuses().then((c) {
      if (mounted) {
        setState(() {
          _campuses = c;
          _campusesLoaded = true;
          // One campus: pick it.
          if (c.length == 1) _campus = c.first.id;
        });
      }
    }).catchError((Object _) {
      if (mounted) setState(() => _campusesLoaded = true);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_name.text.trim().isEmpty || (_campus == null && !_campusOptional)) return;
    setState(() {
      _busy = true;
      _error = null;
      _needsBadge = false;
    });
    try {
      await widget.svc.api.registerMerchant(businessName: _name.text.trim(), category: _category, campusId: _campus);
      widget.onDone();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = ziroErrorText(e);
          _needsBadge = e is ApiException && e.errorCode == 'HUMAN_BADGE_REQUIRED';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final pending = widget.merchant != null && !widget.merchant!.active;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text('Sell with Ziro', style: TextStyle(color: zt.textPrimary, fontSize: 28, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text(
          'Customers pay with a palm scan. Money goes straight to your Zend.',
          style: TextStyle(color: zt.textSecondary, fontSize: 15),
        ),
        const SizedBox(height: 8),
        Text('Ziro fee ${widget.config.feePercent} per payment.', style: TextStyle(color: zt.textSecondary, fontSize: 15)),
        if (pending) ...[
          const SizedBox(height: 16),
          Text(
            widget.merchant!.status == 'suspended'
                ? 'Ziro is paused for your business. Contact Zend support.'
                : 'Ziro is still being set up. Try again in a moment.',
            style: TextStyle(color: zt.destructive),
          ),
        ],
        const SizedBox(height: 24),
        TextField(
          controller: _name,
          maxLength: 60,
          decoration: const InputDecoration(labelText: 'Business name'),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          initialValue: _category,
          decoration: const InputDecoration(labelText: 'What you sell'),
          items: [for (final c in _categories) DropdownMenuItem(value: c, child: Text(c))],
          onChanged: (v) => setState(() => _category = v ?? _category),
        ),
        const SizedBox(height: 12),
        if (!_campusOptional) DropdownButtonFormField<String>(
          initialValue: _campus,
          decoration: const InputDecoration(labelText: 'Campus'),
          hint: Text(_campusesLoaded ? 'Choose your campus' : 'Loading…'),
          items: [for (final c in _campuses) DropdownMenuItem(value: c.id, child: Text(c.name, overflow: TextOverflow.ellipsis))],
          isExpanded: true,
          onChanged: (v) => setState(() => _campus = v),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(_error!, style: TextStyle(color: zt.destructive)),
          if (_needsBadge) ...[
            const SizedBox(height: 4),
            Text(
              widget.standalone
                  ? "It takes a minute: open Zend, go to Settings, then ZendID, and tap \"You're a real person\". Then come back here."
                  : "It takes a minute: go to Settings, then ZendID, and tap \"You're a real person\".",
              style: TextStyle(color: zt.textSecondary, fontSize: 14),
            ),
            if (widget.standalone)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => launchUrl(Uri.parse('https://app.usezend.app'), mode: LaunchMode.externalApplication),
                  child: const Text('Open Zend'),
                ),
              ),
          ],
        ],
        const SizedBox(height: 24),
        PrimaryButton(
          label: 'Start selling',
          isLoading: _busy,
          onPressed: _name.text.trim().isEmpty || (_campus == null && !_campusOptional) || _busy ? null : _submit,
        ),
      ],
    );
  }
}

class _PhoneSetup extends StatefulWidget {
  const _PhoneSetup({required this.svc, required this.merchantId, this.replaces, required this.onDone});
  final ZiroService svc;
  final String merchantId;
  final String? replaces;
  final VoidCallback onDone;

  @override
  State<_PhoneSetup> createState() => _PhoneSetupState();
}

class _PhoneSetupState extends State<_PhoneSetup> {
  bool _busy = false;
  String? _error;

  Future<void> _setup() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.svc.registerThisPhone(merchantId: widget.merchantId, replaces: widget.replaces);
      widget.onDone();
    } catch (e) {
      if (mounted) setState(() => _error = ziroErrorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(kZiroWebTill ? 'Set up this browser' : 'Set up this phone',
              style: TextStyle(color: zt.textPrimary, fontSize: 28, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text(
            kZiroWebTill
                ? 'Customers pay here with their ZendID: they hold up either palm, then enter their ZendID PIN. '
                    'Point the camera at their palm or turn the screen to them. You can remove this browser any time.'
                : 'Customers pay here with their ZendID: they hold up either palm, then enter their ZendID PIN. '
                    'Point the camera at their palm or turn the screen to them. You can remove this phone any time.',
            style: TextStyle(color: zt.textSecondary, fontSize: 15),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: zt.destructive)),
          ],
          const Spacer(),
          PrimaryButton(label: kZiroWebTill ? 'Set up this browser' : 'Set up this phone', isLoading: _busy, onPressed: _busy ? null : _setup),
        ],
      ),
    );
  }
}
