import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/cash_code.dart';
import '../../core/zend_format.dart';
import '../../design/zend_avatar.dart';
import '../../design/zend_country_flag.dart';
import '../../design/zend_keypad.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../core/zend_state.dart';
import '../../design/zend_modal.dart';
import '../../design/zend_money.dart' show ZendFeel;
import '../../design/zend_motion_widgets.dart' show showReceiveMoment;
import '../../design/zend_primitives.dart';
import '../../design/zend_tokens.dart';
import '../../models/api_exceptions.dart';
import '../../navigation/zend_routes.dart' show zendRoute;
import '../../services/dev_return_redirect_service.dart';
import '../../services/sound_service.dart';
import '../../services/zlink_service.dart';
import '../deeplink/deep_link_handler.dart';
import '../dm/dm_thread_screen.dart';
import '../onboarding/zendtag_prompt_sheet.dart' show showZendtagPromptSheet;
import 'cash_widgets.dart' show showCashCodeEntrySheet;
import '../wallet/add_cash_sheet.dart' show showAddCashSheet;
import 'my_links_screen.dart' show zlinkServiceOf;

import '../profile/paj_kyc_screen.dart';
import '../providers/provider_sheet.dart';

part 'ask_pay_sheet.dart';

/// Holds a Zlink opened before sign-in, so claiming happens right after the
/// normal "Continue with Google". In memory only: the link key must not be
/// written anywhere, and the web OAuth popup does not reload the page.
class PendingZlink {
  PendingZlink._();
  static DeepLinkPayload? _payload;

  static void store(DeepLinkPayload p) => _payload = p;
  static DeepLinkPayload? get peek => _payload;
  static DeepLinkPayload? consume() {
    final p = _payload;
    _payload = null;
    return p;
  }
}

/// Whether to offer "Message" after collecting or paying a link.
///
/// [userId] and [fromApp] come from the claim or pay response (the previews
/// never carry user ids). Hidden for links made through a ZApp, where the
/// person may not know who made the link, and when the server only knew the
/// other side as "Someone" (no name, or a closed account).
bool zlinkCanMessage({
  required Object? userId,
  required Object? fromApp,
  required Object? name,
}) =>
    userId is String &&
    userId.isNotEmpty &&
    fromApp != true &&
    name is String &&
    name.trim().isNotEmpty &&
    name != 'Someone';

/// Opens a chat with the other person on a link. Values are captured before
/// any sheet closes, since the caller's context may be gone by then. Nothing
/// is sent: the chat opens empty for the person to write in.
Future<void> _openChatWith({
  required ZendAppModel model,
  required NavigatorState navigator,
  required ScaffoldMessengerState? messenger,
  required String userId,
}) async {
  try {
    final room = await model.dmService.getOrCreateRoom(userId);
    if (!navigator.mounted) return;
    await navigator.push(
      zendRoute<void>(
        page: DmThreadScreen(
          roomId: room.roomId,
          counterparty: room.counterparty,
        ),
      ),
    );
  } catch (_) {
    // Blocked either way, a closed account, or the network.
    messenger?.showSnackBar(
      const SnackBar(content: Text("That didn't go through. Try again.")),
    );
  }
}

/// A link's amount for this person. Its Naira figure only when they see
/// Naira, or when the link was priced in Naira (that's the real price);
/// otherwise their own currency.
String zlinkAmountLabel(Map<String, dynamic> preview) {
  final kobo = preview['ngn_quote_kobo'] as num?;
  if (kobo != null &&
      (DisplayCurrency.isNaira || preview['priced_in_ngn'] == true)) {
    return formatNaira((kobo / 100).roundToDouble());
  }
  final usd = (preview['amount_usd'] ?? preview['max_amount_usd']) as num?;
  return usd == null ? 'money' : formatMoney(usd.toDouble());
}

/// Opens the right sheet for a Zlink payload. Caller ensures the user is signed in.
Future<void> openZlink(BuildContext context, DeepLinkPayload payload) async {
  final model = ZendScope.of(context);
  final navigator = Navigator.of(context, rootNavigator: true);
  try {
    if (payload.isCash) {
      await _receiveCash(context, payload.cashCode!);
    } else if (payload.isZlinkGive) {
      await _receiveQuietly(
        context,
        payload.zlinkGiveId!,
        payload.zlinkKey ?? '',
      );
    } else {
      await _openAsk(context, payload.zlinkAskId!);
    }
  } finally {
    await _afterLinkArrival(model, navigator, payload);
  }
}

/// Someone who just signed up through this link: the username offer and the
/// notifications prompt were held back so the money came first. Offer them
/// now, once, after the arrival moment has played out.
Future<void> _afterLinkArrival(
  ZendAppModel model,
  NavigatorState navigator,
  DeepLinkPayload payload,
) async {
  final offerName = model.zendtagOfferAfterLink;
  final heldPush = model.holdPromptsForLink;
  if (!offerName && !heldPush) return;
  model.zendtagOfferAfterLink = false;
  // Money that arrived keeps its moment (the count-up and "sent you" plays
  // for a few seconds); a closed pay sheet needs only a beat.
  await Future<void>.delayed(
    payload.isZlinkAsk
        ? const Duration(milliseconds: 400)
        : const Duration(milliseconds: 2500),
  );
  if (offerName && navigator.mounted && model.zendtagIsPlaceholder) {
    await showZendtagPromptSheet(navigator.context);
  }
  model.releaseHeldPushPrompt();
}

Future<void> _openAsk(BuildContext context, String id) {
  return showZendModalSheet<void>(
    context: context,
    isScrollControlled: true,
    useRootNavigator: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _AskPaySheet(id: id),
  );
}

/// One line for the welcome screen: "Tolu sent you ₦8,000". Empty otherwise.
class ZlinkWelcomeLine extends StatefulWidget {
  const ZlinkWelcomeLine({super.key});
  @override
  State<ZlinkWelcomeLine> createState() => _ZlinkWelcomeLineState();
}

class _ZlinkWelcomeLineState extends State<ZlinkWelcomeLine> {
  String? _text;
  String? _sub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final p = PendingZlink.peek;
    if (p == null || !p.isZlink) return;
    try {
      final service = zlinkServiceOf(context);
      if (p.isCash) {
        final code = cashCodeFromFragment(p.cashCode!);
        if (code == null) return;
        // Turning the code into its key takes a few seconds; say so.
        setState(() {
          _text = 'Opening your cash…';
          _sub = null;
        });
        final v = await service.openCash(code);
        final active = v['status'] == 'active';
        _text = active
            ? '${v['sender_name']} sent you ${zlinkAmountLabel(v)}'
            : _closedText(v['status'] as String?, cash: true);
        _sub = active ? "It'll be in your balance as soon as you're in." : null;
      } else if (p.isZlinkGive) {
        final v = await service.previewGive(p.zlinkGiveId!);
        final active = v['status'] == 'active';
        _text = active
            ? '${v['sender_name']} sent you ${zlinkAmountLabel(v)}'
            : _closedText(v['status'] as String?);
        _sub = active ? "It'll be in your balance as soon as you're in." : null;
      } else {
        final v = await service.previewAsk(p.zlinkAskId!);
        final shares = (v['shares'] as List? ?? const [])
            .map((s) => '${(s as Map)['name']} (${s['percent']}%)')
            .join(', ');
        _text = '${v['payee_name']} is asking for ${zlinkAmountLabel(v)}'
            '${shares.isEmpty ? '' : '. Part of it goes to $shares'}';
      }
      if (mounted) setState(() {});
    } on ApiException catch (e) {
      if (!mounted || !p.isCash) return;
      setState(() {
        _text = e.errorCode == 'CASH_NOT_FOUND'
            ? "That code doesn't match any cash"
            : "We couldn't open this cash";
        _sub = e.errorCode == 'CASH_NOT_FOUND'
            ? 'Check it and try again.'
            : 'Try again in a moment.';
      });
    } catch (_) {
      if (mounted && p.isCash) setState(() => _text = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_text == null) return const SizedBox.shrink();
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _text!,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'Geist',
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: zt.textPrimary,
            ),
          ),
          if (_sub != null) ...[
            const SizedBox(height: 4),
            Text(
              _sub!,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 14,
                color: zt.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

String _closedText(String? status, {bool cash = false}) => switch (status) {
  'claimed' when cash => 'This cash has already been collected',
  'claimed' => 'This money has already been received',
  'returned' => 'The sender took this back',
  _ when cash => 'This cash has expired',
  _ => 'This link has expired',
};

class _SheetFrame extends StatelessWidget {
  const _SheetFrame({
    required this.icon,
    required this.title,
    this.body,
    this.action,
  });
  final IconData icon;
  final String title;
  final String? body;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: zt.textPrimary),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: 'Geist',
                fontSize: 22,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.55,
                color: zt.textPrimary,
              ),
            ),
            if (body != null) ...[
              const SizedBox(height: 8),
              Text(
                body!,
                textAlign: TextAlign.center,
                style: TextStyle(fontFamily: 'Geist', color: zt.textSecondary),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 24), action!],
          ],
        ),
      ),
    );
  }
}

/// Money someone sent by link arrives like any other money: no sheet, no
/// spinner, nothing to tap. It moves into the balance in the background and a
/// quiet "Tolu sent you ₦8,000" appears once it's there, the way a normal
/// payment does. Only a link that can't be used gets a screen of its own.
void _explain(NavigatorState navigator, String title, String body) {
  if (!navigator.mounted) return;
  showZendModalSheet<void>(
    context: navigator.context,
    builder: (c) => _SheetFrame(
      icon: PhosphorIconsRegular.info,
      title: title,
      body: body,
      action: PrimaryButton(
        label: 'OK',
        onPressed: () => Navigator.of(c).pop(),
      ),
    ),
  );
}

Future<void> _receiveQuietly(
  BuildContext context,
  String id,
  String keyFragment,
) async {
  final model = ZendScope.of(context);
  final service = zlinkServiceOf(context);
  final navigator = Navigator.of(context, rootNavigator: true);

  final key = parseZlinkKey(keyFragment);
  if (key == null) {
    _explain(
      navigator,
      'This link is incomplete',
      'Ask the person who sent it to share it again.',
    );
    return;
  }
  // The count-up starts from the real balance, so load it alongside the link
  // (right after sign-in it may not be loaded yet).
  final balanceReady = model.fetchBalance();
  Map<String, dynamic> preview;
  try {
    preview = await service.previewGive(id);
  } catch (_) {
    _explain(
      navigator,
      "We couldn't open this link",
      'Open it again in a moment.',
    );
    return;
  }
  if (!context.mounted) return;
  await _collect(context, id, key, preview, balanceReady);
}

/// Cash: the code from the link, or typed. Opening it takes a few seconds
/// (the code is turned into its key on this device), then it arrives like
/// any link.
Future<void> _receiveCash(BuildContext context, String fragment) async {
  final model = ZendScope.of(context);
  final service = zlinkServiceOf(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final navigator = Navigator.of(context, rootNavigator: true);

  final balanceReady = model.fetchBalance();

  // Typed, or a link whose code is damaged: the code sheet opens it, and
  // says what's wrong right under the code, with the text kept to fix.
  Future<void> typeIt({String? initial}) async {
    if (!navigator.mounted) return;
    final opened = await showCashCodeEntrySheet(
      navigator.context,
      open: service.openCash,
      initial: initial,
    );
    if (opened == null || !navigator.mounted) return;
    final id = opened.preview['id'] as String?;
    if (id == null) return;
    // Already made while opening; this is the cached key.
    final key = await opened.code.seed();
    if (!navigator.mounted) return;
    await _collect(navigator.context, id, key, opened.preview, balanceReady);
  }

  final code = fragment.isEmpty ? null : cashCodeFromFragment(fragment);
  if (code == null) {
    await typeIt(
      initial: fragment.isEmpty ? null : Uri.decodeComponent(fragment),
    );
    return;
  }

  messenger?.showSnackBar(
    const SnackBar(
      content: Text('Opening your cash…'),
      duration: Duration(seconds: 20),
    ),
  );
  Map<String, dynamic> preview;
  Uint8List key;
  try {
    preview = await service.openCash(code);
    key = await code.seed();
  } catch (e) {
    messenger?.hideCurrentSnackBar();
    ZendFeel.error();
    final notFound = e is ApiException && e.errorCode == 'CASH_NOT_FOUND';
    if (!navigator.mounted) return;
    // Recoverable either way: fix the code, or try again.
    await showZendModalSheet<void>(
      context: navigator.context,
      builder: (c) => _SheetFrame(
        icon: PhosphorIconsRegular.info,
        title: notFound
            ? "That code doesn't match any cash"
            : "We couldn't open this cash",
        body: notFound
            ? 'Check the code with the person who sent it, or type it in.'
            : 'Check your connection and try again.',
        action: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PrimaryButton(
              label: notFound ? 'Type the code' : 'Try again',
              onPressed: () {
                Navigator.of(c).pop();
                if (notFound) {
                  unawaited(typeIt(initial: code.compact));
                } else if (navigator.mounted) {
                  unawaited(_receiveCash(navigator.context, fragment));
                }
              },
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.of(c).pop(),
              child: const Text('Not now'),
            ),
          ],
        ),
      ),
    );
    return;
  }
  messenger?.hideCurrentSnackBar();
  final id = preview['id'] as String?;
  if (id == null || !navigator.mounted) return;
  await _collect(navigator.context, id, key, preview, balanceReady);
}

Future<void> _collect(
  BuildContext context,
  String id,
  Uint8List key,
  Map<String, dynamic> preview,
  Future<void> balanceReady,
) async {
  final model = ZendScope.of(context);
  final service = zlinkServiceOf(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final navigator = Navigator.of(context, rootNavigator: true);
  final cash = preview['cash'] == true;
  void explain(String title, String body) => _explain(navigator, title, body);

  if (preview['status'] != 'active') {
    explain(
      _closedText(preview['status'] as String?, cash: cash),
      _closedBody(preview),
    );
    return;
  }

  // The money shows in the balance now and counts up into place, like any
  // money arriving; moving it in happens underneath. The display can't be
  // spent from until it lands (see ZendAppModel.beginArriving).
  await balanceReady;
  final amount = (preview['amount_usd'] as num?)?.toDouble() ?? 0;
  final arriving = amount > 0 ? model.beginArriving(amount) : null;
  // The arrival is felt and seen before the collect finishes underneath; if
  // it doesn't land, the balance steps back and the sheet below explains.
  if (amount > 0 && navigator.mounted) {
    unawaited(
      showReceiveMoment(
        navigator.context,
        amount: amount,
        from: (preview['sender_name'] as String?) ?? 'Someone',
        note: preview['memo'] as String?,
        viaLink: true,
      ),
    );
  }
  messenger?.showSnackBar(
    SnackBar(
      content: Text(
        '${preview['sender_name']} sent you ${zlinkAmountLabel(preview)}',
      ),
    ),
  );

  // A brief network or sponsor hiccup shouldn't become a message: try a few
  // times quietly before saying anything.
  Object? last;
  for (final wait in const [0, 2, 5]) {
    if (wait > 0) await Future<void>.delayed(Duration(seconds: wait));
    try {
      final claimed = await service.claim(linkId: id, linkKey: key);
      if (arriving != null) {
        unawaited(model.finishArriving(arriving, landed: true));
      } else {
        model.fetchBalance();
      }
      // Now that it has landed, offer a chat with the sender. Same line as
      // before, with a Message action added.
      final senderId = claimed['sender_user_id'];
      if (zlinkCanMessage(
        userId: senderId,
        fromApp: claimed['from_app'],
        name: preview['sender_name'],
      )) {
        messenger?.hideCurrentSnackBar();
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              '${preview['sender_name']} sent you ${zlinkAmountLabel(preview)}',
            ),
            duration: const Duration(seconds: 6),
            action: SnackBarAction(
              label: 'Message',
              onPressed: () => _openChatWith(
                model: model,
                navigator: navigator,
                messenger: messenger,
                userId: senderId as String,
              ),
            ),
          ),
        );
      }
      return;
    } on ApiException catch (e) {
      last = e;
      if (e.errorCode == 'OWN_LINK') {
        if (arriving != null) {
          unawaited(model.finishArriving(arriving, landed: false));
        }
        messenger?.hideCurrentSnackBar();
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              cash
                  ? 'This is your own cash. You can take it back from My Links.'
                  : 'This is your own link. You can take it back from My Links.',
            ),
          ),
        );
        return;
      }
      // Only retry what can change on its own.
      if (e.retryable != true && e.statusCode < 500) break;
    } on ZlinkException catch (e) {
      last = e;
      break; // the app refused to sign: retrying won't help
    } catch (e) {
      last = e;
    }
  }
  // It didn't land: take it back off the balance and say so plainly.
  if (arriving != null) {
    unawaited(model.finishArriving(arriving, landed: false));
  }
  messenger?.hideCurrentSnackBar();
  explain(
    "That didn't go through",
    last is ZlinkException
        ? last.message
        : cash
        ? 'The money is still waiting for you. Open the code again in a moment.'
        : 'The money is still waiting for you. Open the link again in a moment.',
  );
}

String _closedBody(Map<String, dynamic> preview) {
  final name = preview['sender_name'] as String? ?? 'the sender';
  final cash = preview['cash'] == true;
  return switch (preview['status']) {
    'claimed' => 'If it was meant for you, ask $name about it.',
    'returned' => 'Ask $name to send it again if it was meant for you.',
    _ when cash => 'The money went back to $name.',
    _ => 'Links last a few days. The money went back to $name.',
  };
}
