import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_state.dart';
import '../../design/zend_tokens.dart';
import '../../services/appkit_service.dart';

/// Where the person is signed in to Zend Discover on the web, with a way to sign
/// out of one browser or all of them (zend-discover R8.4).
class DiscoverWebScreen extends StatefulWidget {
  const DiscoverWebScreen({super.key});

  @override
  State<DiscoverWebScreen> createState() => _DiscoverWebScreenState();
}

class _DiscoverWebScreenState extends State<DiscoverWebScreen> {
  List<Map<String, dynamic>>? _sessions;
  bool _failed = false;

  AppKitService get _svc =>
      AppKitService(ZendScope.of(context).walletService.apiClient);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final rows = await _svc.discoverSessions();
      if (mounted) {
        setState(() {
          _sessions = rows;
          _failed = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  void _tell(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _signOut(Map<String, dynamic> s) async {
    try {
      await _svc.signOutDiscoverSession(s['id'] as String);
      await _load();
    } catch (_) {
      _tell("That didn't go through. Try again.");
    }
  }

  Future<void> _signOutAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Sign out everywhere?'),
        content: const Text(
          "You'll be signed out of Zend Discover on every browser. You can sign in again any time.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _svc.signOutDiscoverEverywhere();
      await _load();
    } catch (_) {
      _tell("That didn't go through. Try again.");
    }
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    TextStyle s(double size, {FontWeight w = FontWeight.w400, Color? c}) =>
        TextStyle(
          fontFamily: 'Geist',
          fontSize: size,
          fontWeight: w,
          color: c ?? zt.textPrimary,
        );
    final rows = _sessions;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
              child: Row(
                children: [
                  GestureDetector(
                    onTap: () => Navigator.of(context).pop(),
                    child: Icon(
                      PhosphorIconsRegular.caretLeft,
                      color: zt.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Discover on the web',
                      style: s(26, w: FontWeight.w700),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                'Browsers where you are signed in to discover.usezend.app. '
                'It can see which apps your people use. It can\'t see your money, messages or contacts.',
                style: s(13, c: zt.textSecondary),
              ),
            ),
            Expanded(
              child: _failed
                  ? Center(
                      child: Text(
                        "Couldn't load this",
                        style: s(14, c: zt.textSecondary),
                      ),
                    )
                  : rows == null
                  ? const Center(child: CircularProgressIndicator())
                  : rows.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          "You're not signed in to Discover on any browser.",
                          textAlign: TextAlign.center,
                          style: s(14, c: zt.textSecondary),
                        ),
                      ),
                    )
                  : RefreshIndicator(
                      onRefresh: _load,
                      child: ListView(
                        padding: const EdgeInsets.all(16),
                        children: [
                          for (final r in rows)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: _SessionRow(
                                row: r,
                                onSignOut: () => _signOut(r),
                              ),
                            ),
                          const SizedBox(height: 8),
                          if (rows.length > 1)
                            TextButton(
                              onPressed: _signOutAll,
                              child: Text(
                                'Sign out everywhere',
                                style: s(14, w: FontWeight.w600),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SessionRow extends StatelessWidget {
  const _SessionRow({required this.row, required this.onSignOut});
  final Map<String, dynamic> row;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final label = (row['label'] as String?)?.trim();
    final used = DateTime.tryParse(row['last_used_at'] as String? ?? '');
    final made = DateTime.tryParse(row['created_at'] as String? ?? '');
    final when = used != null
        ? 'Last used ${_ago(used)}'
        : made != null
        ? 'Signed in ${_ago(made)}'
        : '';
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: zt.bgSecondary,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(PhosphorIconsRegular.globe, color: zt.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label == null || label.isEmpty ? 'A web browser' : label,
                  style: TextStyle(
                    fontFamily: 'Geist',
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: zt.textPrimary,
                  ),
                ),
                if (when.isNotEmpty)
                  Text(
                    when,
                    style: TextStyle(
                      fontFamily: 'Geist',
                      fontSize: 13,
                      color: zt.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
          TextButton(onPressed: onSignOut, child: const Text('Sign out')),
        ],
      ),
    );
  }
}

/// "just now", "5 minutes ago", "3 days ago". Plain, no dates to read.
String _ago(DateTime t, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(t.toLocal());
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) {
    final n = d.inMinutes;
    return '$n ${n == 1 ? 'minute' : 'minutes'} ago';
  }
  if (d.inHours < 24) {
    final n = d.inHours;
    return '$n ${n == 1 ? 'hour' : 'hours'} ago';
  }
  final n = d.inDays;
  return '$n ${n == 1 ? 'day' : 'days'} ago';
}
