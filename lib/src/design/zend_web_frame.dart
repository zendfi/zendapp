import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/zend_state.dart';
import '../features/notifications/notifications_screen.dart';
import '../features/shell/zend_entry_sheet.dart';
import '../navigation/zend_routes.dart';
import '../navigation/zend_shell_controller.dart';
import '../services/web_embed.dart';
import 'web_safe_area.dart';
import 'zend_tokens.dart';

/// Which web layout the app is rendered in.
class ZendWebLayout extends InheritedWidget {
  const ZendWebLayout({
    super.key,
    required this.desktop,
    required this.wide,
    required super.child,
  });

  /// True when the desktop sidebar is showing (signed in, wide window).
  /// [ZendShell] then drops its bottom bar/FAB and goes two-pane.
  final bool desktop;

  /// True on any wide web window, signed in or not. Sheets open as dialogs.
  final bool wide;

  static bool isDesktop(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ZendWebLayout>()?.desktop ??
      false;

  static bool isWide(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ZendWebLayout>()?.wide ?? false;

  @override
  bool updateShouldNotify(ZendWebLayout old) =>
      old.desktop != desktop || old.wide != wide;
}

/// Hosts the app on the web.
///
///  * **Narrow** (< [desktopBreakpoint]) — full bleed, identical to the phone.
///  * **Wide, signed out** — onboarding as a centred card on a plain page.
///  * **Wide, signed in** — a real desktop layout: full-height sidebar on the
///    left, the app filling the rest of the window (ZendShell goes two-pane).
///
/// Pass-through off web.
class ZendWebFrame extends StatelessWidget {
  const ZendWebFrame({
    super.key,
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  static const double desktopBreakpoint = 900;
  static const double sidebarWidth = 240;
  static const double sidebarCollapsedWidth = 76;

  /// Remembered for the session; toggled from the sidebar.
  static final ValueNotifier<bool> sidebarCollapsed = ValueNotifier(false);

  /// Phone-width web: give the app the device's real safe area (home
  /// indicator, notch), which Flutter web leaves at zero. Without it the tab
  /// bar in the home-screen app sat right on top of the home indicator.
  /// Re-read whenever the window size changes (rotation), as build depends on
  /// MediaQuery size.
  static Widget _withDeviceSafeArea(BuildContext context, Widget child) {
    final device = webSafeAreaInsets();
    if (device == EdgeInsets.zero) return child;
    final media = MediaQuery.of(context);
    EdgeInsets atLeast(EdgeInsets a) => EdgeInsets.fromLTRB(
      math.max(a.left, device.left),
      math.max(a.top, device.top),
      math.max(a.right, device.right),
      math.max(a.bottom, device.bottom),
    );
    final viewPadding = atLeast(media.viewPadding);
    // Same rule as the engine: the keyboard covers the bottom inset.
    final padding = atLeast(media.padding).copyWith(
      bottom: math.max(0.0, viewPadding.bottom - media.viewInsets.bottom),
    );
    return MediaQuery(
      data: media.copyWith(padding: padding, viewPadding: viewPadding),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb) return child;

    final size = MediaQuery.sizeOf(context);
    // At a ZApp's own address (<slug>.z.usezend.app) Zend is the app itself: full window, with
    // none of the desktop page (the "Zend!" heading, the card, the sidebar) around it.
    if (size.width < desktopBreakpoint || runningInZendFrame()) {
      return ZendWebLayout(
        desktop: false,
        wide: false,
        child: _withDeviceSafeArea(context, child),
      );
    }

    final zt = ZendTheme.of(context);
    final media = MediaQuery.of(context);
    final flat = media.copyWith(
      padding: EdgeInsets.zero,
      viewPadding: EdgeInsets.zero,
    );

    // The sidebar sits outside the app's Navigator, so it needs its own
    // Overlay for tooltips. A plain Overlay with one opaque entry, not
    // Overlay.wrap: Overlay.wrap's child is laid out lazily, and on web the
    // focus system measured it before layout ("Null check operator used on a
    // null value" from RenderSemanticsAnnotations.size, on every browser
    // focus change).
    return _FrameOverlay(
      child: Material(
        color: zt.bgSecondary,
        child: ValueListenableBuilder<int?>(
          valueListenable: ZendShellController.currentTab,
          builder: (context, tab, _) {
            if (tab == null) {
              return _SignedOutPage(
                media: flat,
                child: ZendWebLayout(desktop: false, wide: true, child: child),
              );
            }
            return ValueListenableBuilder<bool>(
              valueListenable: sidebarCollapsed,
              builder: (context, collapsed, _) {
                final railWidth = collapsed
                    ? sidebarCollapsedWidth
                    : sidebarWidth;
                final contentWidth = size.width - railWidth - 1;
                // A plain key handler, not CallbackShortcuts: CallbackShortcuts
                // marks the key handled even when the callback does nothing,
                // so "n" never reached text fields. Here the key is only
                // claimed when it actually opens Zend; while typing it's
                // passed on untouched.
                return Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: (node, event) {
                    final plainN =
                        event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.keyN &&
                        !HardwareKeyboard.instance.isControlPressed &&
                        !HardwareKeyboard.instance.isMetaPressed &&
                        !HardwareKeyboard.instance.isAltPressed &&
                        !HardwareKeyboard.instance.isShiftPressed;
                    if (!plainN || _isTyping()) return KeyEventResult.ignored;
                    _Sidebar.openZend(navigatorKey);
                    return KeyEventResult.handled;
                  },
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      AnimatedContainer(
                        duration: ZendMotion.quick,
                        curve: ZendMotion.springSnappy,
                        width: railWidth,
                        child: _Sidebar(
                          navigatorKey: navigatorKey,
                          currentTab: tab,
                          collapsed: collapsed,
                        ),
                      ),
                      Container(width: 1, color: zt.border),
                      Expanded(
                        child: MediaQuery(
                          data: flat.copyWith(
                            size: Size(contentWidth, size.height),
                          ),
                          child: ColoredBox(
                            color: zt.bgPrimary,
                            child: ZendWebLayout(
                              desktop: true,
                              wide: true,
                              child: child,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// Sign-in / onboarding on a wide window: the phone onboarding screens in a
/// card, with the wordmark above and a quiet "get the app" link below.
class _SignedOutPage extends StatelessWidget {
  const _SignedOutPage({required this.media, required this.child});

  final MediaQueryData media;
  final Widget child;

  static const double _cardWidth = 440;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final cardHeight = (media.size.height - 160).clamp(480.0, 720.0);

    // No card: the page and the onboarding share one surface, so sign-in
    // reads as a centred desktop page rather than a phone in a box.
    return ColoredBox(
      color: zt.bgPrimary,
      child: SizedBox.expand(
        child: Center(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _Wordmark(),
                const SizedBox(height: 20),
                SizedBox(
                  width: _cardWidth,
                  height: cardHeight,
                  child: MediaQuery(
                    data: media.copyWith(size: Size(_cardWidth, cardHeight)),
                    child: child,
                  ),
                ),
                const SizedBox(height: 16),
                TextButton(
                  onPressed: () => launchUrl(Uri.parse('https://usezend.app')),
                  child: Text(
                    'Get the Zend! app for your phone',
                    style: TextStyle(
                      fontFamily: 'Geist',
                      fontSize: 13,
                      color: zt.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Full-height desktop navigation, mirrored from [ZendShell] through
/// [ZendShellController].
class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.navigatorKey,
    required this.currentTab,
    required this.collapsed,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final int currentTab;
  final bool collapsed;

  void _goToTab(int index) {
    navigatorKey.currentState?.popUntil((route) => route.isFirst);
    ZendShellController.instance?.switchToTab(index);
  }

  void _openNotifications() {
    final navigator = navigatorKey.currentState;
    if (navigator == null) return;
    navigator.popUntil((route) => route.isFirst);
    navigator.push(zendRoute<void>(page: const NotificationsScreen()));
  }

  static void openZend(GlobalKey<NavigatorState> navigatorKey) {
    final navigator = navigatorKey.currentState;
    if (navigator == null) return;
    navigator.popUntil((route) => route.isFirst);
    showZendEntrySheet(navigator.context);
  }

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final model = ZendScope.of(context);
    final tag = model.currentZendtag;
    final name = model.currentDisplayName ?? tag ?? '';
    final avatar = model.currentAvatarUrl;

    return ColoredBox(
      color: zt.bgSecondary,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          collapsed ? 12 : 16,
          16,
          collapsed ? 12 : 16,
          20,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: collapsed ? Alignment.center : Alignment.centerRight,
              child: IconButton(
                tooltip: collapsed ? 'Expand sidebar' : 'Collapse sidebar',
                icon: Icon(
                  collapsed
                      ? PhosphorIconsRegular.sidebarSimple
                      : PhosphorIconsRegular.caretDoubleLeft,
                  size: 20,
                  color: zt.textSecondary,
                ),
                onPressed: () =>
                    ZendWebFrame.sidebarCollapsed.value = !collapsed,
              ),
            ),
            const SizedBox(height: 12),
            _NavItem(
              collapsed: collapsed,
              icon: PhosphorIconsRegular.houseLine,
              activeIcon: PhosphorIconsFill.houseLine,
              label: 'Feed',
              active: currentTab == 0,
              badge: model.activityUnreadCount,
              onTap: () => _goToTab(0),
            ),
            _NavItem(
              collapsed: collapsed,
              icon: PhosphorIconsRegular.usersThree,
              activeIcon: PhosphorIconsFill.usersThree,
              label: 'People',
              active: currentTab == 1,
              onTap: () => _goToTab(1),
            ),
            _NavItem(
              collapsed: collapsed,
              icon: PhosphorIconsRegular.chatCircleText,
              activeIcon: PhosphorIconsFill.chatCircleText,
              label: 'Chats',
              active: currentTab == 2,
              badge: model.dmUnreadTotal,
              onTap: () => _goToTab(2),
            ),
            _NavItem(
              collapsed: collapsed,
              icon: PhosphorIconsRegular.compass,
              activeIcon: PhosphorIconsFill.compass,
              label: 'Discover',
              active: currentTab == 3,
              onTap: () => _goToTab(3),
            ),
            // Web has no push, so this is where people catch up.
            _NavItem(
              collapsed: collapsed,
              icon: PhosphorIconsRegular.bellSimple,
              activeIcon: PhosphorIconsFill.bellSimple,
              label: 'Notifications',
              active: false,
              badge: model.notificationsUnread,
              onTap: _openNotifications,
            ),
            const SizedBox(height: 20),
            Semantics(
              button: true,
              label: 'Zend money (N)',
              child: Material(
                color: ZendColors.bgDeep,
                borderRadius: BorderRadius.circular(ZendRadii.pill),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  mouseCursor: SystemMouseCursors.click,
                  // Explicit, subtle hover: the theme default painted a
                  // near-white overlay across the whole button.
                  hoverColor: Colors.white.withValues(alpha: 0.06),
                  splashColor: Colors.white.withValues(alpha: 0.10),
                  highlightColor: Colors.transparent,
                  onTap: () => openZend(navigatorKey),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        ColorFiltered(
                          colorFilter: const ColorFilter.mode(
                            ZendColors.accentPop,
                            BlendMode.srcIn,
                          ),
                          child: Image.asset(
                            'assets/icons/zend-icon-navbar.png',
                            width: 18,
                            height: 18,
                          ),
                        ),
                        if (!collapsed) ...[
                          const SizedBox(width: 10),
                          const Text(
                            'Zend',
                            style: TextStyle(
                              fontFamily: 'Geist',
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: ZendColors.accentPop,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const Spacer(),
            // "You" lives at the bottom as the account row, desktop-style.
            Material(
              color: currentTab == 4 ? zt.bgCard : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                mouseCursor: SystemMouseCursors.click,
                onTap: () => _goToTab(4),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    mainAxisAlignment: collapsed
                        ? MainAxisAlignment.center
                        : MainAxisAlignment.start,
                    children: [
                      CircleAvatar(
                        radius: 16,
                        backgroundColor: zt.bgCard,
                        backgroundImage: (avatar != null && avatar.isNotEmpty)
                            ? CachedNetworkImageProvider(avatar)
                            : null,
                        child: (avatar == null || avatar.isEmpty)
                            ? Text(
                                name.isNotEmpty ? name[0].toUpperCase() : '?',
                                style: TextStyle(color: zt.textPrimary),
                              )
                            : null,
                      ),
                      if (!collapsed) ...[
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'Geist',
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: zt.textPrimary,
                                ),
                              ),
                              if (tag != null)
                                Text(
                                  '@$tag',
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'Geist',
                                    fontSize: 12,
                                    color: zt.textSecondary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Icon(
                          PhosphorIconsRegular.gearSix,
                          size: 18,
                          color: zt.textSecondary,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    this.collapsed = false,
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.active,
    required this.onTap,
    this.badge = 0,
  });

  final bool collapsed;
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    final color = active ? zt.textPrimary : zt.textSecondary;

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Tooltip(
        message: collapsed ? label : '',
        child: Semantics(
          selected: active,
          button: true,
          child: Material(
            color: active ? zt.bgCard : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              mouseCursor: SystemMouseCursors.click,
              hoverColor: zt.bgCard.withValues(alpha: 0.6),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
                child: Row(
                  mainAxisAlignment: collapsed
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  children: [
                    Icon(active ? activeIcon : icon, color: color, size: 21),
                    if (!collapsed) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          label,
                          style: TextStyle(
                            fontFamily: 'Geist',
                            fontSize: 15,
                            fontWeight: active
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: color,
                          ),
                        ),
                      ),
                    ],
                    if (badge > 0 && !active && !collapsed)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: ZendColors.destructive,
                          borderRadius: BorderRadius.circular(ZendRadii.pill),
                        ),
                        child: Text(
                          badge > 99 ? '99+' : '$badge',
                          style: const TextStyle(
                            fontFamily: 'Geist',
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Wordmark extends StatelessWidget {
  const _Wordmark();

  @override
  Widget build(BuildContext context) {
    final zt = ZendTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 12),
      child: Text(
        'Zend!',
        style: TextStyle(
          fontFamily: 'Geist',
          fontSize: 26,
          fontWeight: FontWeight.w600,
          letterSpacing: -1.04,
          color: zt.textPrimary,
        ),
      ),
    );
  }
}

/// One-entry Overlay hosting the desktop frame, so popups (tooltips) shown
/// from the sidebar have somewhere to go.
class _FrameOverlay extends StatefulWidget {
  const _FrameOverlay({required this.child});

  final Widget child;

  @override
  State<_FrameOverlay> createState() => _FrameOverlayState();
}

class _FrameOverlayState extends State<_FrameOverlay> {
  late final OverlayEntry _entry = OverlayEntry(
    opaque: true,
    maintainState: true,
    builder: (_) => widget.child,
  );

  @override
  void didUpdateWidget(_FrameOverlay old) {
    super.didUpdateWidget(old);
    // Rebuild the entry when the frame rebuilds (window resize, tab change).
    _entry.markNeedsBuild();
  }

  @override
  void dispose() {
    _entry.remove();
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Overlay(initialEntries: [_entry]);
}

/// True while focus is in a text field, so single-key shortcuts stay quiet.
bool _isTyping() {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return false;
  return ctx.widget is EditableText ||
      ctx.findAncestorWidgetOfExactType<EditableText>() != null;
}
