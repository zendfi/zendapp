import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';

import 'src/services/web_idle_guard.dart';
import 'src/design/zend_web_frame.dart';
import 'src/core/zend_features.dart';
import 'src/core/zend_state.dart';
import 'src/design/zend_drawn.dart' show ZendZDrawOn;
import 'src/design/zend_theme.dart';
import 'src/design/zend_tokens.dart';

import 'src/features/deeplink/deep_link_handler.dart';
import 'src/features/notifications/notification_opener.dart';
import 'src/features/ziro/customer/pay_with_palm_screen.dart';
import 'src/features/links/zlink_sheets.dart';
import 'src/features/zapps/discover_sign_in.dart';
import 'src/features/zapps/zapp_sheet.dart';
import 'src/features/drop/drop_receiver_sheet.dart';
import 'src/features/loading/loading_overlay.dart';
import 'src/features/lock/app_lock_overlay.dart';
import 'src/features/onboarding/language_intro_screen.dart';
import 'src/features/onboarding/welcome_screen.dart';
import 'src/features/onboarding/device_unlock_screen.dart';
import 'src/features/onboarding/pin_restore_screen.dart';
import 'src/features/onboarding/pin_setup_screen.dart';
import 'src/features/onboarding/pin_migration_screen.dart';
import 'src/features/lock/biometric_lock_screen.dart';
import 'src/features/pools/pool_detail_screen.dart';
import 'src/features/shell/zend_shell.dart';
import 'src/services/biometric_service.dart';
import 'src/services/oauth_redirect_store.dart';
import 'src/features/profile/user_profile_screen.dart';
import 'src/models/qr_payment_intent.dart';
import 'src/navigation/notification_navigator.dart';
import 'src/services/pending_deep_link_service.dart';
import 'src/services/pending_notification_service.dart';
import 'src/features/send/qr_payment_sheet.dart';
import 'src/features/send/dev_payment_modal_sheet.dart';
import 'src/features/pairing/pairing_approval_sheet.dart';
import 'src/features/pairing/bot_approval_sheet.dart';
import 'src/features/pairing/device_approval_sheet.dart';
import 'src/features/pairing/device_checkin_sheet.dart';
import 'src/features/pairing/bot_settings_sheet.dart';
import 'src/services/qr_scanner_state.dart';
import 'src/services/push_notification_service.dart';

import 'src/navigation/zend_routes.dart';

class ZendApp extends StatefulWidget {
  const ZendApp({super.key, required this.model});
  final ZendAppModel model;

  @override
  State<ZendApp> createState() => _ZendAppState();
}

final _navigatorKey = GlobalKey<NavigatorState>();

class _ZendAppState extends State<ZendApp> with WidgetsBindingObserver {
  late ThemeMode _themeMode;
  late final WebIdleGuard _webIdleGuard = WebIdleGuard(widget.model);
  StreamSubscription<DeepLinkPayload>? _deepLinkSub;
  StreamSubscription<Map<String, dynamic>>? _dropConfirmedSub;
  // Track when the app went to background so we know if SSE likely died.
  DateTime? _pausedAt;
  // Dedup guard: transfer IDs for which we've already shown the receiver sheet.
  // Prevents the reconciler's second dropConfirmed SSE (~45s later) from
  // showing a duplicate sheet for the same transfer.
  final Set<String> _shownDropTransferIds = {};

  @override
  void initState() {
    super.initState();
    // Default to system theme — follows device dark/light mode automatically.
    // The profile toggle overrides this to explicit dark or light.
    _themeMode = widget.model.hasExplicitTheme
        ? (widget.model.isDarkMode ? ThemeMode.dark : ThemeMode.light)
        : ThemeMode.system;
    widget.model.addListener(_onModelChanged);
    _webIdleGuard.start();
    // Listen for app-lock state changes so we can consume a pending deep link
    // the moment the user unlocks the app.
    widget.model.appLockService.addListener(_onLockStateChanged);
    WidgetsBinding.instance.addObserver(this);

    _deepLinkSub = DeepLinkHandler.stream.listen(_handleDeepLink);

    // Fire receiver haptics + balance notification when a Drop lands
    _dropConfirmedSub = widget.model.dropConfirmedEvents.listen(
      _onDropConfirmed,
    );

    // Register authentication hook to dispatch pending notification destinations
    // that were parked before auth completed (covers device OS-lock path).
    widget.model.onAuthenticated = () {
      _openPendingInboxLink(delay: const Duration(milliseconds: 600));
      _openPendingZiroCharge(delay: const Duration(milliseconds: 600));
      final pendingZlink = PendingZlink.consume();
      if (pendingZlink != null) {
        Future<void>.delayed(const Duration(milliseconds: 500), () {
          final ctx = _navigatorKey.currentContext;
          if (!mounted || ctx == null || !ctx.mounted) {
            PendingZlink.store(pendingZlink);
            return;
          }
          // ignore: use_build_context_synchronously
          _openParkedLink(ctx, pendingZlink);
        });
      }
      final pendingDest = PendingNotificationService.consume();
      if (pendingDest == null) return;
      Future<void>.delayed(const Duration(milliseconds: 400), () {
        if (!mounted) return;
        final ctx = _navigatorKey.currentContext;
        if (ctx == null ||
            !ctx.mounted ||
            widget.model.appLockService.isLocked) {
          PendingNotificationService.store(
            pendingDest,
          ); // still locked at app level
          return;
        }
        NotificationNavigator.dispatch(
          ctx,
          pendingDest,
          widget.model,
        ); // ignore: use_build_context_synchronously
      });
    };

    // Register the forced-sign-out hook — fires once ZendAppModel.resetState()
    // has already run (see handleUnauthorized()). Navigation is driven from
    // the global navigator key rather than any specific screen's context,
    // since a 401 can be discovered by a request fired from anywhere in the
    // app (zendapp-hardening spec Req 1.4).
    widget.model.onForcedSignOut = () {
      final navigator = _navigatorKey.currentState;
      if (navigator == null) return;
      navigator.pushAndRemoveUntil(
        zendRoute<void>(page: const WelcomeScreen()),
        (route) => false,
      );
    };

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final initial = DeepLinkHandler.initialLink;
      if (initial != null) _handleDeepLink(initial);

      final pending = PushNotificationService.consumePendingPaymentRequest();
      if (pending != null) {
        _handlePaymentRequestNotification(pending);
      }

      // Consume any notification tap that arrived at cold-launch
      // (getInitialMessage was already stored by PushNotificationService.initialize()).
      final pendingDest = PendingNotificationService.consume();
      if (pendingDest != null) {
        Future<void>.delayed(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          final ctx = _navigatorKey.currentContext;
          if (ctx == null || !ctx.mounted) return;
          if (!widget.model.isAuthenticated ||
              widget.model.appLockService.isLocked) {
            PendingNotificationService.store(
              pendingDest,
            ); // park until unlocked
            return;
          }
          NotificationNavigator.dispatch(
            ctx,
            pendingDest,
            widget.model,
          ); // ignore: use_build_context_synchronously
        });
      }

      if (PendingDeepLinkService.hasPending) {
        final ctx = _navigatorKey.currentContext;
        if (ctx != null &&
            widget.model.isAuthenticated &&
            !widget.model.appLockService.isLocked) {
          final pendingIntent = PendingDeepLinkService.consume();
          if (pendingIntent != null) {
            showQrPaymentSheet(
              ctx,
              intent: pendingIntent,
            ); // ignore: use_build_context_synchronously
          }
        }
      }
    });
  }

  /// Re-locks a PIN-less account behind the biometric gate after a long absence.
  ///
  /// Pushed as a full-screen route rather than handled by [AppLockService],
  /// because that service's lock state drives [AppLockOverlay], which unlocks by
  /// decrypting a local Solana key that a zkLogin account does not have.
  Future<void> _maybeShowBiometricGate(ZendAppModel model) async {
    if (!model.isAuthenticated) return;
    // Reads the in-session mirror rather than going back to secure storage.
    // _restoreSession already resolved this and assigned model.isZkLoginAccount
    // before authenticating, so a second Keychain round trip here would only
    // re-derive a value we already hold.
    if (!model.isZkLoginAccount) return;
    if (!await BiometricService().isAppLockEnabled()) return;
    if (!mounted) return;

    final navigator = _navigatorKey.currentState;
    if (navigator == null) return;
    await navigator.push(
      zendRoute<void>(
        page: BiometricLockScreen(
          // Already authenticated behind this gate, so unlocking just dismisses
          // it and returns the user exactly where they were.
          onUnlocked: () => navigator.pop(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _deepLinkSub?.cancel();
    _dropConfirmedSub?.cancel();
    widget.model.removeListener(_onModelChanged);
    _webIdleGuard.dispose();
    widget.model.appLockService.removeListener(_onLockStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Fires whenever a Drop transfer is confirmed — handles the receiver side.
  ///
  /// Sender: already handled by the Drop sheet's _executeTransfer success path.
  /// Receiver: fires haptics + shows a "catch" bottom sheet so they feel the money land.
  void _onDropConfirmed(Map<String, dynamic> data) {
    // Drop is gated off for launch — see [ZendFeatures.drop]. The money has
    // genuinely arrived if this fires, so the event is deliberately *not*
    // swallowed silently: balance and history still refresh through the
    // normal `dropConfirmed` handling in ZendAppModel, and the transfer
    // shows up in Feed like any other. Only the celebratory Drop-specific
    // receiver sheet is suppressed, because it names a feature the user has
    // no way to see or use.
    if (!ZendFeatures.drop) return;

    final role = data['role'] as String?;
    if (role != 'receiver') return;

    // Dedup by transfer_id or tx_hash — the reconciler fires a second dropConfirmed SSE
    // ~45s after the initial one when it confirms the tx on-chain. Without
    // this guard, the receiver sheet appears twice.
    // Note: transfer_id is not in the SSE payload (it's FCM-only), so we fall
    // back to tx_hash which is always present in the SSE DropConfirmed event.
    final transferId = data['transfer_id'] as String?;
    final txHash = data['tx_hash'] as String?;
    final dedupKey = transferId ?? txHash;
    if (dedupKey != null) {
      if (_shownDropTransferIds.contains(dedupKey)) {
        return;
      }
      _shownDropTransferIds.add(dedupKey);
      // Keep the set from growing unbounded — cap at 20 entries.
      if (_shownDropTransferIds.length > 20) {
        _shownDropTransferIds.remove(_shownDropTransferIds.first);
      }
    }

    final amountStr = data['amount_usdc'] as String? ?? '0';
    final amount = double.tryParse(amountStr) ?? 0.0;
    final senderTag = data['counterparty_zendtag'] as String? ?? '';
    final note = data['note'] as String?;

    // Defer to next frame in case this fires during a navigation transition.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null) return;

      // Look up the sender's avatar from local contacts/transfer history.
      // Falls back to initials if not found — always works.
      String? senderAvatarUrl;
      try {
        final model = widget.model;
        final matches = model.recentContacts.where(
          (c) => c.tag.toLowerCase() == senderTag.toLowerCase(),
        );
        senderAvatarUrl = matches.isEmpty ? null : matches.first.avatarUrl;
      } catch (_) {}

      showDropReceiverSheet(
        context: ctx,
        amount: amount,
        senderZendtag: senderTag,
        senderAvatarUrl: senderAvatarUrl,
        note: note,
      );
    });
  }

  /// Fires whenever the app-lock state changes (locked ↔ unlocked).
  /// Consumes any pending deep link or notification destination the moment
  /// the app is unlocked.
  /// Opens a parked `/n/{id}` link once the app is usable.
  void _openPendingInboxLink({Duration delay = const Duration(milliseconds: 450)}) {
    final id = PendingInboxLink.consume();
    if (id == null) return;
    Future<void>.delayed(delay, () {
      if (!mounted) return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null ||
          !ctx.mounted ||
          !widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        PendingInboxLink.store(id);
        return;
      }
      // ignore: use_build_context_synchronously
      unawaited(openInboxLink(ctx, widget.model, id));
    });
  }

  /// Opens a parked Ziro till code (`/z/{charge_id}`) once the app is usable.
  void _openPendingZiroCharge({Duration delay = const Duration(milliseconds: 450)}) {
    final id = PendingZiroCharge.consume();
    if (id == null) return;
    Future<void>.delayed(delay, () {
      if (!mounted) return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null ||
          !ctx.mounted ||
          !widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        PendingZiroCharge.store(id);
        return;
      }
      // ignore: use_build_context_synchronously
      unawaited(pushZendSlide(ctx, PayWithPalmScreen(chargeId: id)));
    });
  }

  void _onLockStateChanged() {
    if (widget.model.appLockService.isLocked) return;
    if (!widget.model.isAuthenticated) return;
    _openPendingInboxLink();
    _openPendingZiroCharge();

    // Deep-link intent (payment request URL)
    final pendingIntent = PendingDeepLinkService.consume();
    if (pendingIntent != null) {
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!mounted) return;
        final navigator = _navigatorKey.currentState;
        if (navigator == null) return;
        showQrPaymentSheetFromNavigator(navigator, intent: pendingIntent);
      });
    }

    // Notification tap destination (any type)
    final pendingDest = PendingNotificationService.consume();
    if (pendingDest != null) {
      Future<void>.delayed(const Duration(milliseconds: 350), () {
        if (!mounted) return;
        final ctx = _navigatorKey.currentContext;
        if (ctx == null || !ctx.mounted) return;
        NotificationNavigator.dispatch(
          ctx,
          pendingDest,
          widget.model,
        ); // ignore: use_build_context_synchronously
      });
    }
  }

  void _handlePaymentRequestNotification(dynamic notification) {
    if (!widget.model.isAuthenticated) return;
    if (widget.model.appLockService.isLocked) return;

    final context = _navigatorKey.currentContext;
    if (context == null) return;

    final zendtag = (notification as dynamic).requesterZendtag as String?;
    final amount = (notification as dynamic).amountUsdc as double? ?? 0.0;
    final description = (notification as dynamic).description as String?;

    if (zendtag != null && amount > 0) {
      final intent = QrPaymentIntent(
        zendtag: zendtag,
        amountUsdc: amount,
        note: description,
      );
      showQrPaymentSheet(context, intent: intent);
    }
  }

  Future<void> _handlePoolDeepLink(
    BuildContext context,
    String shortCode,
  ) async {
    // Pools are gated off for launch — see [ZendFeatures.pools]. A
    // `zdfi.me/pool/<code>` link can still be shared and opened, so ignore it
    // rather than dropping the user into a surface that has no other entry
    // point (and no way back to a pool list).
    if (!ZendFeatures.pools) return;
    try {
      final pool = await widget.model.walletService.apiClient
          .getPoolByShortCode(shortCode);
      if (!context.mounted) return;
      pushZendSlide(
        context,
        PoolDetailScreen(pool: pool),
      ); // ignore: use_build_context_synchronously
    } catch (_) {
      // Pool not found or network error — silently fail.
    }
  }

  /// Opens a link that waited for sign-in: an app, a money link, or the Discover web sign-in.
  void _openParkedLink(BuildContext context, DeepLinkPayload p) {
    if (p.isDiscoverAuth) {
      openDiscoverSignIn(context, p);
    } else if (p.isZApp) {
      openZAppLink(context, p);
    } else {
      openZlink(context, p);
    }
  }

  void _handleDeepLink(DeepLinkPayload payload) {
    // app.usezend.app/n/{id} — "Open" in a notification email. Parked until
    // signed in and unlocked (onAuthenticated / _onLockStateChanged).
    if (payload.isInboxLink) {
      final context = _navigatorKey.currentContext;
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked ||
          context == null) {
        PendingInboxLink.store(payload.notificationId!);
        return;
      }
      unawaited(openInboxLink(context, widget.model, payload.notificationId!));
      return;
    }

    // A Ziro till's code opened by the phone's camera: pay it from this phone.
    if (payload.isZiroCharge) {
      PendingZiroCharge.store(payload.ziroChargeId!);
      _openPendingZiroCharge(delay: Duration.zero);
      return;
    }
    // Zlinks — app.usezend.app/z/{id}#{key} (claim) and /a/{id} (pay).
    // Signed out: the welcome screen shows "X sent you ₦…" and the link opens
    // right after Continue with Google (see onAuthenticated).
    // Signing in to Discover on the web (app.usezend.app/connect/discover) rides the
    // same holder: it waits for sign-in and the app lock, then asks the person.
    if (payload.isZlink || payload.isZApp || payload.isDiscoverAuth) {
      final context = _navigatorKey.currentContext;
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked ||
          context == null) {
        PendingZlink.store(payload);
        return;
      }
      _openParkedLink(context, payload);
      return;
    }

    // "Pay with Zend" CLI device pairing — zdfi.me/cli-auth/{code}.
    if (payload.isCliPairing) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      showPairingApprovalSheet(context, pairingCode: payload.cliPairingCode!);
      return;
    }

    // Approve a new automated account — zdfi.me/bot-auth/{code}.
    if (payload.isBotPairing) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      showBotApprovalSheet(context, pairingCode: payload.botPairingCode!);
      return;
    }
    // Check in at a device — zdfi.me/device-checkin/{code}.
    if (payload.isDeviceCheckin) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      showDeviceCheckinSheet(context, code: payload.deviceCheckinCode!);
      return;
    }
    // Add a device — zdfi.me/device-auth/{code}.
    if (payload.isDevicePairing) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      showDeviceApprovalSheet(context, code: payload.devicePairingCode!);
      return;
    }
    // Approve a bot settings change asked for from the CLI — zdfi.me/bot-settings/{code}.
    if (payload.isBotSettings) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      showBotSettingsSheet(context, code: payload.botSettingsCode!);
      return;
    }
    // Pool discovery deep link — zdfi.me/pool/{short_code}
    if (payload.isPoolLink) {
      if (!widget.model.isAuthenticated ||
          widget.model.appLockService.isLocked) {
        return;
      }
      final context = _navigatorKey.currentContext;
      if (context == null) return;
      _handlePoolDeepLink(context, payload.poolShortCode!);
      return;
    }

    // User profile deep link — zdfi.me/@username opens UserProfileScreen
    // instead of QrPaymentSheet when the app is authenticated and the link
    // is a plain user link (no amount or request ID).
    if (payload.amountUsdc == null &&
        payload.requestId == null &&
        !payload.isCliPairing &&
        widget.model.isAuthenticated &&
        !widget.model.appLockService.isLocked) {
      final context = _navigatorKey.currentContext;
      if (context != null) {
        pushZendSlide(context, UserProfileScreen(zendtag: payload.zendtag));
        return;
      }
    }

    final intent = QrPaymentIntent(
      zendtag: payload.zendtag,
      amountUsdc: payload.amountUsdc,
      note: payload.note,
      requestLinkId: payload.requestId,
    );

    if (!widget.model.isAuthenticated || widget.model.appLockService.isLocked) {
      PendingDeepLinkService.store(intent);
      return;
    }

    final context = _navigatorKey.currentContext;
    if (context == null) {
      PendingDeepLinkService.store(intent);
      return;
    }
    if (QrScannerState.isActive) return;
    _dispatchPaymentIntent(context, intent);
  }

  /// Dispatches a resolved [QrPaymentIntent] to either the existing
  /// [QrPaymentSheet] (peer-to-peer, `source='app'`) or the new
  /// `DevPaymentModalSheet` (Developer-created, `source='api'` — "Pay with
  /// Zend"). Both share the identical `zdfi.me/@{zendtag}/{request_id}`
  /// URL shape, so the dispatch decision can only be made after fetching
  /// the request's `source` field (Requirement 4.1) — open/fixed-amount
  /// intents with no `requestLinkId` are always peer-to-peer and go
  /// straight to [QrPaymentSheet] without any fetch.
  Future<void> _dispatchPaymentIntent(
    BuildContext context,
    QrPaymentIntent intent,
  ) async {
    if (intent.requestLinkId == null) {
      showQrPaymentSheet(context, intent: intent);
      return;
    }

    String source = 'app';
    try {
      final details = await widget.model.walletService.apiClient
          .getPublicUserRequestData(intent.zendtag, intent.requestLinkId!);
      source = details.source;
    } catch (_) {
      // Fetch failure (e.g. 404 for an expired/paid request) — fall back to
      // QrPaymentSheet, which already has its own fetch-and-error-state
      // handling for exactly this case.
      source = 'app';
    }

    if (!mounted) return;
    // Use NavigatorState (not BuildContext) captured after the async gap,
    // matching the existing showQrPaymentSheetFromNavigator pattern in this
    // file — avoids holding a BuildContext across the await above.
    final navigator = _navigatorKey.currentState;
    if (navigator == null) return;

    if (source == 'api') {
      showDevPaymentModalSheet(
        navigator.context,
        zendtag: intent.zendtag,
        requestLinkId: intent.requestLinkId!,
      );
    } else {
      showQrPaymentSheetFromNavigator(navigator, intent: intent);
    }
  }

  /// Page colour for the mode actually on screen (see `color:` on MaterialApp).
  Color get _systemBarColor {
    final dark = switch (_themeMode) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system =>
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
            Brightness.dark,
    };
    // Same values as ZendTheme's light/dark bgPrimary.
    return dark ? const Color(0xFF000000) : ZendColors.bgPrimary;
  }

  /// Web only. MaterialApp calls setSystemUIOverlayStyle(SystemUiOverlayStyle
  /// .dark/.light) on every build, and those carry no statusBarColor. Flutter
  /// web reads "no colour" as "delete <meta name=theme-color>", so the colour
  /// from `color:` above was wiped right after it was written, and the phone
  /// drew its default bar over the page. SystemChrome applies only the last
  /// style asked for in a frame, and this runs after MaterialApp's call (it is
  /// inside MaterialApp's builder), so the page colour wins.
  void _paintWebStatusBar(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    SystemChrome.setSystemUIOverlayStyle(
      (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
          .copyWith(statusBarColor: ZendTheme.of(context).bgPrimary),
    );
  }

  // Following the system theme: repaint the bar colour when the phone flips.
  @override
  void didChangePlatformBrightness() {
    if (_themeMode == ThemeMode.system) setState(() {});
  }

  void _onModelChanged() {
    final newMode = widget.model.hasExplicitTheme
        ? (widget.model.isDarkMode ? ThemeMode.dark : ThemeMode.light)
        : ThemeMode.system;
    if (newMode != _themeMode) {
      setState(() => _themeMode = newMode);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final model = widget.model;

    if (state == AppLifecycleState.resumed) {
      // Clear the iOS home-screen badge whenever the app is actually opened
      // — flutter_local_notifications never touches the badge count on its
      // own, so without this it can sit at a stale number indefinitely even
      // after the user has read everything.
      unawaited(model.pushNotificationService.clearBadge());

      if (model.isAuthenticated) {
        if (ZendFeatures.drop) {
          unawaited(model.dropDiscoverabilityService.onAppForeground());
        }

        final bgDuration = _pausedAt != null
            ? DateTime.now().difference(_pausedAt!)
            : Duration.zero; // null means we were never actually paused

        // Lock if backgrounded for 2+ minutes — brief switches don't lock.
        if (bgDuration.inSeconds >= 120 &&
            model.appLockService.pinIsAvailable) {
          model.appLockService.lock();
        }

        // Same rule for accounts with no PIN, which the line above cannot cover
        // because it is gated on pinIsAvailable. These re-lock through the
        // biometric gate instead of the PIN overlay.
        if (bgDuration.inSeconds >= 120 &&
            !model.appLockService.pinIsAvailable) {
          unawaited(_maybeShowBiometricGate(model));
        }

        if (bgDuration.inMinutes >= 2) {
          model.forceRestartRealTimeUpdates();
        } else {
          model.startRealTimeUpdates();
        }
        _pausedAt = null;
        unawaited(model.fetchBalance());
        unawaited(model.fetchHistory());
        model.appLockService.startTimer();
      }

      // Note: drop_confirmed push notifications no longer use pendingDropConfirmedFromNotification.
      // The receiver sheet is shown exclusively via the SSE dropConfirmed event path,
      // which has dedup via _shownDropTransferIds. See push_notification_service.dart.

      // Consume any pending payment request notification that arrived while
      // the app was in the background. The notification tap sets the static
      // field synchronously; we read it here on every resume so it's never
      // missed regardless of whether initState already ran.
      final pending = PushNotificationService.consumePendingPaymentRequest();
      if (pending != null) {
        // Small delay to let the resuming animation settle before presenting
        // the sheet on top.
        Future<void>.delayed(const Duration(milliseconds: 200), () {
          if (!mounted) return;
          if (!model.isAuthenticated || model.appLockService.isLocked) {
            // App is locked — convert to a pending deep link so the
            // lock-state listener can present it after unlock.
            final intent = QrPaymentIntent(
              zendtag: pending.requesterZendtag,
              amountUsdc: pending.amountUsdc,
              note: pending.description,
            );
            PendingDeepLinkService.store(intent);
            return;
          }
          _handlePaymentRequestNotification(pending);
        });
      }

      // Consume any other notification destination that arrived while backgrounded.
      final pendingDest = PendingNotificationService.consume();
      if (pendingDest != null) {
        Future<void>.delayed(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          if (!model.isAuthenticated || model.appLockService.isLocked) {
            PendingNotificationService.store(pendingDest);
            return;
          }
          final ctx = _navigatorKey.currentContext;
          if (ctx != null && ctx.mounted) {
            NotificationNavigator.dispatch(
              ctx,
              pendingDest,
              model,
            ); // ignore: use_build_context_synchronously
          }
        });
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _pausedAt = DateTime.now();
      if (ZendFeatures.drop) model.dropDiscoverabilityService.onAppBackground();
      if (state == AppLifecycleState.detached) {
        model.stopRealTimeUpdates();
      }
      if (model.isAuthenticated) {
        // Don't lock immediately on every background transition — brief switches
        // (notification shade, permission dialogs) would lock constantly.
        // Lock is applied on RESUME if we were gone long enough (see above).
        // Only lock immediately on detached (process about to die).
        if (state == AppLifecycleState.detached) {
          model.appLockService.lock();
        }
        // For paused: stopTimer so the inactivity countdown stops while backgrounded.
        // Lock will be applied on resume if bgDuration >= threshold.
        model.appLockService.stopTimer();
      }
    } else if (state == AppLifecycleState.inactive) {
      // The notification shade was pulled down, another app overlaid,
      // or the app switcher was opened — the app is still visible (not fully
      // backgrounded). Record the time so that if the user quickly returns
      // we know the actual elapsed time and don't default to a large value.
      // Do NOT stop the inactivity timer or lock here — these brief overlays
      // should be transparent to the lock mechanism.
      _pausedAt ??= DateTime.now();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ZendScope(
      notifier: widget.model,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'Zend! App',
        // On web Flutter writes this into <meta name="theme-color">, which the
        // phone paints behind the status bar. Left unset it falls back to the
        // light theme's primary (ink #0F0F0E), so a light page sat under a
        // black bar. Use the page colour so bar and app read as one surface.
        color: _systemBarColor,
        navigatorKey: _navigatorKey,
        theme: buildZendTheme(),
        darkTheme: buildZendDarkTheme(),
        themeMode: _themeMode,
        home: _SplashWithSessionRestore(model: widget.model),
        localeResolutionCallback: (locale, _) {
          if (locale != null) {
            widget.model.setLocale(locale);
          }
          return locale;
        },
        // ZendWebFrame is a pass-through off web. On web it hosts the app in
        // a phone-width column (plus a desktop sidebar on wide screens) and
        // rewrites MediaQuery to the column's size, so the text scaling below
        // computes from the column, not the monitor.
        builder: (context, child) => ZendWebFrame(
          navigatorKey: _navigatorKey,
          child: Builder(
            builder: (context) {
              if (kIsWeb) _paintWebStatusBar(context);
              // Width-relative text scaling: derive a text scale factor from the
              // device's screen width relative to a 375dp reference (iPhone SE /
              // standard design frame). This replaces the old OS text-scale clamp
              // approach. Instead of reacting to the OS accessibility slider, we
              // Tie text size to the physical width of the device so that text,
              // spacing, and containers stay proportional across different screen
              // sizes -- fixing the "looks great on some devices, bulky or
              // cramped on others" inconsistency. The width-relative factor is
              // multiplied by the user's OS accessibility text scale preference
              // (dampened by the width factor) so that accessibility settings are
              // honoured rather than silently discarded. The combined result is
              // clamped to 0.85x-1.35x to protect layouts from extremes.
              final screenWidth = MediaQuery.sizeOf(context).width;
              final widthScale = screenWidth / 375.0;
              final osScale = MediaQuery.textScalerOf(context).scale(1.0);
              final combined = (widthScale * osScale).clamp(0.85, 1.35);
              final scaler = TextScaler.linear(combined);
              return MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: scaler),
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) {
                    widget.model.appLockService.recordActivity();
                    _webIdleGuard.recordActivity();
                  },
                  child: AppLockOverlay(
                    lockService: widget.model.appLockService,
                    child: LoadingOverlay(child: child ?? const SizedBox()),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SplashWithSessionRestore extends StatefulWidget {
  const _SplashWithSessionRestore({required this.model});

  final ZendAppModel model;

  @override
  State<_SplashWithSessionRestore> createState() =>
      _SplashWithSessionRestoreState();
}

class _SplashWithSessionRestoreState extends State<_SplashWithSessionRestore> {
  /// Done once the Z has drawn itself on; navigation waits for it so the
  /// first screen never cuts it off halfway.
  final _drawn = Completer<void>();

  @override
  void initState() {
    super.initState();
    // Swap the still native splash for the Z drawing itself on, as soon as
    // Flutter can paint. Session restore runs underneath, so this costs no
    // time unless restoring is quicker than the drawing (under a second).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!kIsWeb) FlutterNativeSplash.remove();
    });
    _restoreSession();
  }

  Future<void> _restoreSession() async {
    // Route from the *local* token; confirm it against the backend afterwards,
    // off the critical path (see below).
    //
    // This used to await AuthService.validateStoredSession() here, which meant
    // a full HTTP round trip — or its timeout — sat between the user tapping
    // the app icon and seeing any pixel of UI, since the native splash is held
    // for this whole method. The response body was then discarded.
    //
    // It also could only ever act on one of three outcomes. `unknown` (no
    // network, 5xx) is deliberately treated as a live session so the app
    // degrades gracefully offline, and `valid` changes nothing; only a
    // confirmed 401 is actionable. That case is already handled
    // deterministically from anywhere in the app — ApiClient's interceptor
    // deletes the token and calls ZendAppModel.handleUnauthorized, which
    // resets state and navigates to WelcomeScreen (zendapp-hardening Req 1.4).
    //
    // So the guarantee in Req 1.3 is preserved: a dead session still never
    // keeps running. It's just discovered a moment after first paint instead
    // of before it.
    final hasStoredSession = await widget.model.authService.isAuthenticated();
    if (!mounted) return;

    // Installed web app coming back from Google (see oauth_redirect_store.dart).
    // WelcomeScreen finishes that sign-in. Every other launch clears whatever
    // an abandoned trip left parked, so the ephemeral key never lingers.
    // In a ZApp's own address a sign-in may have come back through the address (see
    // OAuthRedirectStore.handBackUrl); put it where the normal return path looks.
    if (kIsWeb) OAuthRedirectStore.adoptHandback();
    final returningFromGoogle =
        kIsWeb && !hasStoredSession && OAuthRedirectStore.hasReturn;
    if (kIsWeb && !returningFromGoogle) OAuthRedirectStore.discard();

    // A ZApp's own address on a phone sent the whole window here to sign in (see
    // oauth_redirect_store.dart). Two cases, and neither signs in on this page: the sign-in has to
    // be created inside the frame, because the session is kept per page context (sessionStorage)
    // and a session made here would be invisible to the frame it was made for.
    //  * Coming back from Google with a ZApp to return to: hand the window back to it, with the
    //    sign-in carried in the address. The frame's welcome screen finishes it.
    //  * Just arrived with the request: WelcomeScreen starts the trip to Google.
    if (kIsWeb) {
      OAuthRedirectStore.trace(
        'start: session=$hasStoredSession return=${OAuthRedirectStore.hasReturn} request=${OAuthRedirectStore.frameSignInRequested}',
      );
    }
    if (kIsWeb && OAuthRedirectStore.hasReturn) {
      final back = OAuthRedirectStore.handBackUrl();
      OAuthRedirectStore.trace('top: back to the app=${back != null}');
      if (back != null) {
        OAuthRedirectStore.goBackTo(back);
        return;
      }
    }
    final signInForFrame = kIsWeb && OAuthRedirectStore.frameSignInRequested;
    if (returningFromGoogle || signInForFrame) {
      await LanguageIntroScreen.markSeen();
      if (!mounted) return;
      _finishSplashAndNavigate(const WelcomeScreen());
      return;
    }

    if (!hasStoredSession) {
      // The language intro is a first-install moment, not a "logged out"
      // moment — LanguageIntroScreen.shouldShow() persists its own
      // once-per-install flag, so a user who signs out and back in lands
      // straight on WelcomeScreen instead of replaying it.
      //
      // Someone who arrived through a link skips it: the welcome screen says
      // "Kemi sent you $20", and that comes first.
      final initial = DeepLinkHandler.initialLink;
      final arrivedByLink =
          initial != null &&
          (initial.isZlink || initial.isZApp || initial.isDiscoverAuth);
      if (arrivedByLink) await LanguageIntroScreen.markSeen();
      final showIntro =
          !arrivedByLink && await LanguageIntroScreen.shouldShow();
      if (!mounted) return;
      _finishSplashAndNavigate(
        showIntro ? const LanguageIntroScreen() : const WelcomeScreen(),
      );
      return;
    }

    // Resolved before restoreUserIdentity(), which calls setAuthenticated() and so
    // immediately starts polling and fetching balances. Reading the account type
    // afterwards would let that first balance fetch fall back to a rail this
    // account has no wallet for.
    final isZkLogin = await widget.model.authService.isZkLoginAccount();
    if (!mounted) return;
    widget.model.isZkLoginAccount = isZkLogin;
    widget.model.transferService.accountUsesLocalKeyRail = !isZkLogin;

    await widget.model.restoreUserIdentity();
    if (!mounted) return;

    // Ordering matters: this is fired only now, after restoreUserIdentity()
    // has called setAuthenticated(). handleUnauthorized() no-ops while
    // `isAuthenticated` is false, so validating any earlier would let a
    // confirmed-dead session slip past the sign-out and wait to be noticed by
    // some later request instead.
    //
    // Not awaited — that's the entire point. Nothing below needs its answer.
    unawaited(widget.model.authService.validateStoredSession());

    // zkLogin accounts are routed before the keypair checks below, because those
    // checks assume every account owns a local Solana key protected by a PIN. A
    // zkLogin account owns neither: its signing key is ephemeral and lives only in
    // memory, and there is no local secret for a PIN to protect. Falling through
    // would land it on PinRestoreScreen, which would try to fetch a server key
    // backup that never existed.
    if (isZkLogin) {
      // The PIN-based inactivity lock must stay disarmed: AppLockOverlay unlocks
      // by decrypting a local Solana key, which this account does not have.
      widget.model.appLockService.pinIsAvailable = false;

      // Opt-in biometric gate, off unless the user turned it on in settings.
      final lockEnabled = await BiometricService().isAppLockEnabled();
      if (!mounted) return;
      if (lockEnabled) {
        _finishSplashAndNavigate(
          BiometricLockScreen(
            onUnlocked: () {
              final navigator = _navigatorKey.currentState;
              navigator?.pushAndRemoveUntil(
                zendRoute<void>(page: const ZendShell()),
                (route) => false,
              );
            },
          ),
        );
        return;
      }
      _finishSplashAndNavigate(const ZendShell());
      return;
    }

    // Two independent secure-storage reads, concurrent rather than stacked —
    // still on the held-splash path.
    final walletChecks = await Future.wait([
      widget.model.walletService.hasLocalKeypair(),
      widget.model.walletService.hasPinSetup(),
    ]);
    final hasLocalKeypair = walletChecks[0];
    final hasPinSetup = walletChecks[1];
    if (!mounted) return;

    if (hasLocalKeypair && hasPinSetup) {
      // PIN is available — arm the lock service before showing unlock screen
      widget.model.appLockService.pinIsAvailable = true;

      // Check if 4→6 digit PIN migration is needed
      final needsMigration = await widget.model.walletService.needsMigration();
      if (!mounted) return;
      if (needsMigration) {
        _finishSplashAndNavigate(const PinMigrationScreen());
      } else {
        _finishSplashAndNavigate(const DeviceUnlockScreen());
      }
    } else if (hasLocalKeypair) {
      // Keypair generated but PIN not yet set — do NOT arm lock
      widget.model.appLockService.pinIsAvailable = false;
      _finishSplashAndNavigate(const PinSetupScreen());
    } else {
      // No keypair at all — do NOT arm lock
      widget.model.appLockService.pinIsAvailable = false;
      _finishSplashAndNavigate(const PinRestoreScreen());
    }
  }

  /// Navigates to [page] once the Z has finished drawing on (capped, so a
  /// slow frame never holds the app). The native splash was removed on the
  /// first frame; this screen's build is the drawn hand-off.
  Future<void> _finishSplashAndNavigate(Widget page) async {
    // The native splash is already gone (removed on the first frame, see
    // initState). Wait for the Z to finish, but never long.
    await _drawn.future.timeout(
      const Duration(milliseconds: 1200),
      onTimeout: () {},
    );
    if (!mounted) return;
    pushReplacementZendSlide(context, page);
  }

  @override
  Widget build(BuildContext context) {
    // Shown from the first Flutter frame (when the native splash goes, see
    // initState) while the session restores: the Z drawing itself on, then
    // the underline, on the page colour the native splash also uses.
    final zt = ZendTheme.of(context);
    return Scaffold(
      backgroundColor: zt.bgPrimary,
      body: Center(
        child: ZendZDrawOn(
          size: 88,
          duration: const Duration(milliseconds: 800),
          onDone: () {
            if (!_drawn.isCompleted) _drawn.complete();
          },
        ),
      ),
    );
  }
}
