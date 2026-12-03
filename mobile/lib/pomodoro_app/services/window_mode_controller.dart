import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import '../app_root.dart';
import 'display_geometry.dart';
import 'app_logger.dart';
import 'idle_hide_controller.dart';
import 'keyboard_block_service.dart';
import 'system_power_service.dart';
import 'emergency_foreground_probe.dart';
import 'settings_service.dart';
import 'scheduled_lock_controller.dart';
import 'window_mode_transition_gate.dart';

enum WindowMode { widget, breakFullscreen, breakCompact, main }

/// A strict keyboard lock must keep a visible timer surface available.
/// Explicit minimize controls therefore collapse to the compact break timer
/// while the lock hook is installed, instead of hiding the only recovery UI.
bool shouldAllowExplicitTaskbarMinimize({required bool strictLockActive}) =>
    !strictLockActive;

bool shouldRedirectExplicitMinimizeToCompactTimer({
  required bool strictLockActive,
}) => strictLockActive;

/// Independent scheduled locks and strict breaks both need recovery after a
/// native minimize. Save grace exempts only the break lock; emergency desktop
/// access is an explicit override for either lock owner.
bool shouldRecoverStrictLockAfterMinimize({
  required bool activeStrictBreak,
  required bool scheduledLockActive,
  required bool scheduledLockTemporaryRelease,
  required bool saveGraceActive,
  required bool emergencyAccessActive,
  required bool keyboardLockInstalled,
  required bool strictBreakPolicyActive,
}) {
  if (emergencyAccessActive) return false;
  if (scheduledLockActive && !scheduledLockTemporaryRelease) return true;
  if (saveGraceActive) return false;
  return activeStrictBreak &&
      (keyboardLockInstalled || strictBreakPolicyActive);
}

final breakDesignPreviewProvider = StateProvider<bool>((ref) => false);

// @incident 2026-07-22: the previous design resized+repositioned the real
// OS window on every hover enter/exit (kWidgetIdleSize <-> kWidgetSize,
// anchored to whichever corner it currently sat in). On Windows that native
// resize/reposition round-trip is not instantaneous, so rapid mouse
// in/out (hovering the small ring, which is easy to bounce across the
// edge of) made the window visibly jitter/shift, and the ring itself
// appeared to "jump" because it was centered differently within a 96x96
// box vs a 260x132 box. Fix: the window is now a SINGLE fixed size/position
// for the entire time it's in widget mode — it is set once here and never
// touched again by hover. Only in-app content (opacity/layout inside
// WidgetView) changes on hover; the ring's on-screen coordinates never
// move. See WidgetView for the fixed-left-ring / expanding-right-panel
// layout this enables.
const Size kWidgetSize = Size(200, 88);
const Size kMainSize = Size(880, 640);

/// Owns which of the three visual modes the single native window is
/// currently in, and drives `window_manager` resize/reposition/alwaysOnTop
/// calls accordingly. See BLUEPRINT.md section 2-4 / build brief section 3.
///
/// Click-through tradeoff (documented per the build brief): true OS-level
/// click-through combined with reliable hover-in detection via
/// `setIgnoreMouseEvents(true, forward: true)` proved unreliable to drive
/// purely from Flutter's MouseRegion (the OS swallows enter events once
/// ignoring is active). We compromise: the widget window does NOT enable
/// OS click-through; instead it stays small (200x110, bottom-left corner)
/// so it rarely blocks anything, and a MouseRegion hover still reveals full
/// opacity + control affordances, with all clicks always working. This is
/// called out again in BLUEPRINT.md's Implementation Status section.
class WindowModeController extends StateNotifier<WindowMode>
    with ScreenListener {
  WindowModeController() : super(WindowMode.widget) {
    screenRetriever.addListener(this);
  }

  static const Duration _virtualBoundsCacheTtl = Duration(seconds: 30);
  static const Duration _offscreenRefreshCooldown = Duration(seconds: 5);
  Rect? _cachedVirtualScreenBounds;
  DateTime? _virtualScreenBoundsReadAt;
  Future<Rect>? _virtualScreenBoundsReadInFlight;

  @override
  void onScreenEvent(String eventName) {
    _cachedVirtualScreenBounds = null;
    _virtualScreenBoundsReadAt = null;
  }

  @override
  void dispose() {
    screenRetriever.removeListener(this);
    super.dispose();
  }

  /// Primary display's rect in LOCAL window coordinates (i.e. relative to
  /// the break window's own top-left, which is now the top-left of the
  /// whole multi-monitor union — see [applyBreakMode]/[_virtualScreenBounds]).
  /// BreakView centers its ring/text/buttons inside this rect instead of
  /// the whole window, so on a 2-monitor side-by-side setup the content
  /// still lands centered on one screen instead of split across the seam.
  /// Null until the first [applyBreakMode] call.
  Rect? primaryDisplayLocalRect;

  /// Primary display bounds in desktop coordinates. Widget positions are
  /// restored here on mode entry so a stale position on a secondary monitor
  /// cannot make the timer appear missing after restart/display changes.
  Rect? primaryDisplayBounds;
  bool isDesignPreview = false;
  Future<bool> Function()? allowsSelectedRestActivity;
  bool Function()? isScheduledLockEnforced;

  Future<void> applyDesignPreview() {
    isDesignPreview = true;
    KeyboardBlockService.instance.designPreviewActive = true;
    KeyboardBlockService.instance.uninstall();
    return applyBreakMode();
  }

  final SettingsService _settings = SettingsService.instance;

  // The native OS minimize button is deliberately intercepted in main.dart
  // (onWindowMinimize) to collapse to widget mode instead of a bare
  // taskbar-minimize — see that handler's doc for the incident history on
  // why ("타이머가 사라진다" after a plain minimize left no way back). But
  // the user separately asked for an explicit, real minimize-to-taskbar
  // and hide-to-tray as OPTIONS, not a replacement for that safety net —
  // so [minimizeToTaskbar]/[hideToTray] below set this flag right before
  // calling window_manager, and the main.dart handler checks+consumes it
  // to let exactly that one minimize event through unintercepted.
  bool _explicitMinimizeRequested = false;
  bool _emergencyHandoffInProgress = false;
  final WindowModeTransitionGate _transitionGate = WindowModeTransitionGate();

  bool consumeExplicitMinimizeRequest() {
    final bool v = _explicitMinimizeRequested;
    _explicitMinimizeRequested = false;
    if (v &&
        shouldRedirectExplicitMinimizeToCompactTimer(
          strictLockActive: KeyboardBlockService.instance.isInstalled,
        )) {
      // The explicit minimize may have been requested just before the lock
      // hook installed. Do not let main.dart's minimize handler consume the
      // flag and leave the strict-lock recovery timer minimized.
      unawaited(applyBreakCompactMode());
      AppLogger.instance.info(
        'window: explicit minimize raced with strict lock; restoring compact timer',
      );
    }
    return v;
  }

  /// Real, standard Windows minimize-to-taskbar — click the taskbar icon
  /// to restore. Only reachable via an explicit button in MainView, never
  /// the native title bar's own minimize button (still intercepted).
  Future<void> minimizeToTaskbar() async {
    if (!shouldAllowExplicitTaskbarMinimize(
      strictLockActive: KeyboardBlockService.instance.isInstalled,
    )) {
      _explicitMinimizeRequested = false;
      await applyBreakCompactMode();
      AppLogger.instance.info(
        'window: taskbar minimize kept strict-lock compact timer visible',
      );
      return;
    }
    _explicitMinimizeRequested = true;
    await windowManager.setSkipTaskbar(false);
    await windowManager.minimize();
    AppLogger.instance.info('window: explicit minimize-to-taskbar');
  }

  /// Launch the installed 35 Closer Timer and hand over input only after
  /// that exact executable owns the foreground. This never enumerates or
  /// minimizes unrelated desktop windows.
  Future<bool> yieldTo35CloserTimer() async {
    if (state != WindowMode.breakFullscreen || _emergencyHandoffInProgress) {
      return false;
    }
    final String? executable =
        SystemPowerService.instance.closerTimerExecutable;
    if (executable == null) return false;
    _emergencyHandoffInProgress = true;
    bool accessGranted = false;
    try {
      await windowManager.setAlwaysOnTop(false);
      final bool launched = await SystemPowerService.instance
          .open35CloserTimer();
      if (!launched) {
        await windowManager.setAlwaysOnTop(true);
        return false;
      }
      bool targetForeground = false;
      for (int attempt = 0; attempt < 30; attempt++) {
        if (isEmergencyProcessForeground(executable)) {
          targetForeground = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!targetForeground) {
        await windowManager.setAlwaysOnTop(true);
        AppLogger.instance.warn(
          '35_closer_timer: foreground handoff not confirmed; lock remains active',
        );
        return false;
      }
      KeyboardBlockService.instance.allowEmergencyDesktopAccess(
        expectedProcessName: executable,
      );
      accessGranted = true;
      // Do not put the compact/legacy-looking timer on screen while the
      // companion is foreground. The watchdog keeps the strict-break mode
      // active during this narrowly-scoped handoff and restores the current
      // fullscreen UI as soon as the verified companion loses foreground.
      await windowManager.hide();
      AppLogger.instance.info(
        '35_closer_timer: hid break overlay for verified foreground app',
      );
      return true;
    } catch (e) {
      AppLogger.instance.warn('35_closer_timer: handoff failed: $e');
      if (accessGranted) {
        try {
          await windowManager.setAlwaysOnTop(false);
          await windowManager.hide();
        } catch (_) {}
      } else {
        try {
          await windowManager.setAlwaysOnTop(true);
        } catch (_) {}
      }
      return false;
    } finally {
      _emergencyHandoffInProgress = false;
    }
  }

  /// Let a user-authorized AI agent use the compact Pomodoro timer during a
  /// strict break without dropping the lock or timer. Mouse input remains
  /// confined to that window and only Enter/Escape pass the keyboard hook.
  /// This is an explicit one-time transition; no foreground polling or
  /// repeated hide/show cycle is involved.
  Future<void> yieldToAiWork() async {
    if (state != WindowMode.breakFullscreen ||
        !KeyboardBlockService.instance.isInstalled) {
      return;
    }
    KeyboardBlockService.instance.allowAiWorkDesktopAccess();
    try {
      await applyBreakCompactMode();
      AppLogger.instance.info(
        'window: compact break timer shown for AI work; mouse stays timer-confined and only Enter/Escape pass',
      );
    } catch (error) {
      KeyboardBlockService.instance.cancelAiWorkDesktopAccess();
      AppLogger.instance.warn(
        'window: could not hide break overlay for AI work: $error',
      );
      await applyBreakMode();
    }
  }

  /// Fully hides to the tray — same as closing to widget mode but with no
  /// widget shown either; only the tray icon ("타이머 열기") brings it back.
  Future<void> hideToTray() async {
    if (KeyboardBlockService.instance.isInstalled) {
      await applyBreakCompactMode();
      AppLogger.instance.info(
        'window: hide-to-tray kept strict-lock compact timer visible',
      );
      return;
    }
    await windowManager.hide();
    AppLogger.instance.info('window: explicit hide-to-tray');
  }

  // @incident 2026-08-20 ("애니메이션이 너무 험악하고 정신 없어"): mode switches
  // (main <-> widget <-> break) used to call setSize/setPosition/setBounds
  // directly, which snaps the native window to its new size/position/
  // always-on-top state in a single frame. window_manager's `animate` param
  // on setSize/setPosition/setBounds is a macOS-only NSWindow feature —
  // confirmed by grepping the Windows plugin's C++ source (no `animate`
  // handling at all there) — so passing it here would silently do nothing
  // on this platform. Instead of a real animated resize (which would mean
  // dozens of setBounds calls per transition, itself a known source of
  // jitter per the kWidgetSize incident note above), we mask the instant
  // snap behind a quick opacity fade: fade the whole window out, make every
  // native change while invisible, then fade back in at the new size/spot.
  // setOpacity IS natively implemented on Windows (SetLayeredWindowAttributes,
  // see window_manager.cpp), so this part is real and cheap (~10 IPC calls
  // per fade, no repeated resizing).
  Future<void> _fadeOut() =>
      _fadeOpacity(to: 0, duration: const Duration(milliseconds: 90));
  Future<void> _fadeIn() =>
      _fadeOpacity(to: 1, duration: const Duration(milliseconds: 160));

  Future<void> _fadeOpacity({
    required double to,
    required Duration duration,
  }) async {
    double from;
    try {
      from = await windowManager.getOpacity();
    } catch (_) {
      from =
          to; // opacity unsupported on this platform build -- treat as no-op fade.
    }
    if ((from - to).abs() < 0.01) return;
    const int steps = 8;
    final int stepMs = (duration.inMilliseconds / steps).round();
    for (int i = 1; i <= steps; i++) {
      final double t = i / steps;
      // easeInOutCubic -- gentle start/end instead of a linear (still
      // slightly mechanical-feeling) or elastic/bounce curve (what read as
      // "정신 없다" in the first place).
      final double eased = t < 0.5
          ? 4 * t * t * t
          : 1 - math.pow(-2 * t + 2, 3) / 2;
      try {
        await windowManager.setOpacity(from + (to - from) * eased);
      } catch (_) {
        return; // best-effort -- never let a cosmetic fade break the transition.
      }
      if (i < steps) await Future<void>.delayed(Duration(milliseconds: stepMs));
    }
  }

  /// Runs a mode-transition body behind an opacity fade so the native
  /// resize/reposition/always-on-top snap inside [body] never shows on
  /// screen as a raw jump. Skips the fade entirely if the window isn't
  /// visible yet (first paint at app startup) -- nothing to mask there.
  Future<void> _withFadeTransition(Future<void> Function() body) async {
    bool wasVisible = false;
    try {
      wasVisible = await windowManager.isVisible();
    } catch (_) {
      wasVisible = false;
    }
    if (wasVisible) await _fadeOut();
    await body();
    if (wasVisible) {
      await _fadeIn();
    } else {
      // Not visible before -- body() likely just called show(); make sure
      // it's actually opaque rather than left at whatever _fadeOut last set.
      try {
        await windowManager.setOpacity(1);
      } catch (_) {}
    }
  }

  Future<void> applyWidgetMode() => _transitionGate.run(
    'widget',
    () => _withFadeTransition(_applyWidgetModeBody),
  );

  Future<void> applyBreakCompactMode() => _transitionGate.run(
    'breakCompact',
    () => _withFadeTransition(() => _applyWidgetModeBody(compactBreak: true)),
  );

  Future<void> _applyWidgetModeBody({bool compactBreak = false}) async {
    isDesignPreview = false;
    KeyboardBlockService.instance.designPreviewActive = false;
    state = compactBreak ? WindowMode.breakCompact : WindowMode.widget;
    // Dismiss any open modal dialogs so they don't get trapped in widget mode
    try {
      final NavigatorState? nav = appNavigatorKey.currentState;
      if (nav != null && nav.canPop()) {
        nav.popUntil((Route<dynamic> route) => route.isFirst);
      }
    } catch (_) {}
    // If the window is currently OS-minimized (iconic), setPosition/setSize
    // calls below can be silently ignored or applied only after a later
    // native restore snaps it back to whatever position Windows itself
    // last remembers — NOT the position we're about to set — which read as
    // "it moved on its own" (@incident 2026-07-24 round 2). Explicitly
    // restoring first guarantees our position always wins.
    if (!compactBreak && await windowManager.isMinimized()) {
      await windowManager.restore();
    }
    await windowManager.setAlwaysOnTop(true);
    // The mini timer must stay discoverable from the Windows taskbar. The
    // previous true value removed its only visible reopen entry while leaving
    // the tray icon tucked into the notification-area overflow.
    await windowManager.setSkipTaskbar(false);
    await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    await windowManager.setResizable(false);
    await windowManager.setHasShadow(false);
    // Re-assert real per-pixel transparency every time we enter widget
    // mode — on some Windows/GPU combos the layered-window transparency
    // set once at construction can get dropped by other window_manager
    // calls (setSize/setResizable etc. touch native window styles), which
    // is what made the "invisible" idle ring show up sitting inside a
    // visibly dark rectangle instead of true desktop passthrough.
    await windowManager.setBackgroundColor(const Color(0x00000000));
    // Fixed size for the whole widget-mode lifetime — see the note on
    // kWidgetSize above. Never resized again on hover.
    await windowManager.setMinimumSize(kWidgetSize);
    await windowManager.setMaximumSize(kWidgetSize);
    await windowManager.setSize(kWidgetSize);

    // @incident 2026-10-28: the Windows VDD virtual monitor was enumerated
    // beside the real display and became a valid timer destination. Geometry
    // now excludes virtual/remote displays on Windows, while preserving real
    // secondary monitors and their negative-coordinate support.
    // @incident 2026-08-19: clamping/restoring against the PRIMARY display's
    // bounds alone meant the widget could never actually stay on a secondary
    // monitor — this user's setup has monitor 2 sitting at negative X (to
    // the left of primary), and a plain `pos.dx.clamp(margin, maxX)` always
    // forces dx >= margin (16), so any drag onto that monitor got snapped
    // straight back onto the primary screen the moment it was saved (and
    // again by the visibility watchdog's offscreen check). Use the union of
    // all physical displays (same bounds `applyBreakMode` computes) so any
    // real monitor is a valid resting place.
    final Rect virtualBounds = await virtualScreenBounds(forceRefresh: true);
    final double? savedX = _tryParse(
      await _settings.getString(SettingsService.kWidgetX),
    );
    final double? savedY = _tryParse(
      await _settings.getString(SettingsService.kWidgetY),
    );
    final Rect primaryBounds = primaryDisplayBounds ?? virtualBounds;
    if (compactBreak) {
      await windowManager.setPosition(
        Offset(
          primaryBounds.right - kWidgetSize.width - 16,
          primaryBounds.top + 16,
        ),
      );
    } else if (restoreWidgetPosition(
          savedX: savedX,
          savedY: savedY,
          widgetSize: kWidgetSize,
          physicalBounds: virtualBounds,
        )
        case final Offset restored) {
      await windowManager.setPosition(restored);
    } else {
      // On cold start (or after a monitor layout change), prefer a position
      // that the user will see on the primary screen. Keep this corrected
      // location persisted so every subsequent launch is deterministic.
      await _pinBottomRight(primaryBounds);
      final Offset corrected = clampWidgetPosition(
        await windowManager.getPosition(),
        kWidgetSize,
        primaryBounds,
      );
      await _settings.setString(SettingsService.kWidgetX, '${corrected.dx}');
      await _settings.setString(SettingsService.kWidgetY, '${corrected.dy}');
    }
    if (!compactBreak || !showBreakTimerWithoutActivation()) {
      await windowManager.show(inactive: true);
      // Reapply after the native window is shown: Windows can ignore AddTab
      // when setSkipTaskbar(false) runs before first show.
      await windowManager.setSkipTaskbar(false);
    }
    IdleHideController.instance.notifyShown(reason: 'widget_mode');
    if (compactBreak || KeyboardBlockService.instance.isInstalled) {
      // With strict lock enabled, the physical mouse hook must follow the
      // active timer-window bounds instead of treating the whole desktop as
      // the break overlay. The hook is a no-op when no lock is installed.
      KeyboardBlockService.instance.allowMouseInsideOverlay(compact: true);
    }
    AppLogger.instance.info(
      compactBreak
          ? 'window: top-right compact break timer applied'
          : 'window: widget mode applied',
    );
  }

  /// Public wrapper so other services (e.g. [WindowVisibilityWatchdog]) can
  /// check "is this position within ANY monitor" using the exact same union
  /// bounds this controller uses to place/clamp the widget — see the
  /// 2026-08-19 incident note on [applyWidgetMode] for why primary-only
  /// bounds broke multi-monitor placement.
  Future<Rect> virtualScreenBounds({bool forceRefresh = false}) async {
    final DateTime now = DateTime.now();
    final Rect? cached = _cachedVirtualScreenBounds;
    final DateTime? readAt = _virtualScreenBoundsReadAt;
    if (!forceRefresh &&
        cached != null &&
        readAt != null &&
        now.difference(readAt) < _virtualBoundsCacheTtl) {
      return cached;
    }

    final Future<Rect>? pending = _virtualScreenBoundsReadInFlight;
    if (pending != null) return pending;

    final Future<Rect> refresh = _virtualScreenBounds();
    _virtualScreenBoundsReadInFlight = refresh;
    try {
      final Rect bounds = await refresh;
      _cachedVirtualScreenBounds = bounds;
      _virtualScreenBoundsReadAt = DateTime.now();
      return bounds;
    } finally {
      if (identical(_virtualScreenBoundsReadInFlight, refresh)) {
        _virtualScreenBoundsReadInFlight = null;
      }
    }
  }

  Future<Rect> refreshVirtualScreenBoundsIfStale() async {
    final DateTime? readAt = _virtualScreenBoundsReadAt;
    if (readAt != null &&
        DateTime.now().difference(readAt) < _offscreenRefreshCooldown) {
      return virtualScreenBounds();
    }
    return virtualScreenBounds(forceRefresh: true);
  }

  // Bottom-right, not bottom-left: on this user's desktop, bottom-left is
  // where Windows stacks desktop icons (e.g. "6 VPN Blocker"), so the
  // always-on-top widget sat directly on top of one — visually blending
  // with its icon/label and occasionally losing the click to whatever
  // else was fighting for foreground at that spot. Bottom-right is clear
  // of icons on a standard (top-left-anchored) Korean Windows desktop.
  // [virtualBounds] is the full multi-monitor union — the anchor itself is
  // still primary-only (via [primaryDisplayLocalRect], set as a side effect
  // of computing virtualBounds), only the *clamp* is monitor-aware now.
  Future<void> _pinBottomRight(Rect targetBounds) async {
    try {
      const double margin = 16;
      final double x = targetBounds.right - kWidgetSize.width - margin;
      final double y = targetBounds.bottom - kWidgetSize.height - margin;
      await windowManager.setPosition(
        clampWidgetPosition(Offset(x, y), kWidgetSize, targetBounds),
      );
    } catch (e) {
      AppLogger.instance.warn('window: could not read display bounds: $e');
    }
  }

  Future<void> savePosition() async {
    try {
      final Rect virtualBounds = await virtualScreenBounds(forceRefresh: true);
      final Offset pos = await windowManager.getPosition();
      final Offset clamped = clampWidgetPosition(
        pos,
        kWidgetSize,
        virtualBounds,
      );
      await _settings.setString(SettingsService.kWidgetX, '${clamped.dx}');
      await _settings.setString(SettingsService.kWidgetY, '${clamped.dy}');
    } catch (_) {
      /* best-effort */
    }
  }

  Future<bool> _allowsCompactRestMode() async {
    if (isDesignPreview) return false;
    if (isScheduledLockEnforced?.call() == true) return false;
    if (await SettingsService.instance.getBool(
      kScheduledLockActiveSetting,
      false,
    )) {
      return false;
    }
    return await allowsSelectedRestActivity?.call() == true;
  }

  Future<void> applyBreakMode() =>
      _transitionGate.run('breakFullscreen', () async {
        // Register intent before any async exemption read: an older slow read
        // cannot enqueue fullscreen after a newer compact/main request.
        if (isDesignPreview) {
          await _withFadeTransition(_applyBreakModeBody);
          await windowManager.setAlwaysOnTop(false);
          return;
        }
        if (await _allowsCompactRestMode()) {
          if (_transitionGate.isCurrentTransition) {
            await _withFadeTransition(
              () => _applyWidgetModeBody(compactBreak: true),
            );
          }
          return;
        }
        if (!_transitionGate.isCurrentTransition) return;
        isDesignPreview = false;
        KeyboardBlockService.instance.designPreviewActive = false;
        AppLogger.instance.info('window: applying break fullscreen transition');
        await _withFadeTransition(_applyBreakModeBody);
      });

  Future<void> _applyBreakModeBody() async {
    if (KeyboardBlockService.instance.isEmergencyDesktopAccessActive) return;
    if (await _allowsCompactRestMode()) {
      await _applyWidgetModeBody(compactBreak: true);
      return;
    }
    if (!isDesignPreview && !_transitionGate.isCurrentTransition) return;
    state = WindowMode.breakFullscreen;
    await windowManager.setSkipTaskbar(false);
    await windowManager.setResizable(false);
    // BUG FIX: applyWidgetMode() pins setMaximumSize to kWidgetSize
    // (260x132). That constraint sticks on the native window until
    // explicitly cleared, so a later setBounds()/setSize() call here to
    // fill the whole screen was silently clamped back down to widget size
    // — the break screen never actually became fullscreen red. Must clear
    // both min and max size before requesting a bigger bounds.
    await windowManager.setMinimumSize(Size.zero);
    await windowManager.setMaximumSize(const Size(100000, 100000));
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    try {
      final Rect bounds = await virtualScreenBounds(forceRefresh: true);
      await windowManager.setBounds(bounds);
    } catch (e) {
      AppLogger.instance.warn(
        'window: could not read display bounds for break mode: $e',
      );
      await windowManager.maximize();
    }
    if (KeyboardBlockService.instance.isEmergencyDesktopAccessActive) return;
    if (!isDesignPreview && !_transitionGate.isCurrentTransition) return;
    await windowManager.show();
    await windowManager.focus();
    KeyboardBlockService.instance.allowMouseInsideOverlay();
    IdleHideController.instance.notifyShown(reason: 'break_mode');
    AppLogger.instance.info('window: break fullscreen mode applied');
  }

  /// The bounding rect covering EVERY connected display, not just the
  /// primary one — a single window sized to `getPrimaryDisplay()` alone
  /// left every other monitor completely unaffected during a break, so the
  /// user could just keep working over there (@incident 2026-07-27: "옆
  /// 스크린에서 작업 가능" — multi-monitor made the break screen useless).
  /// Falls back to the primary display alone if only one is connected or
  /// `getAllDisplays()` fails for any reason. Also sets
  /// [primaryDisplayLocalRect] (the primary monitor's rect within this
  /// union, in local/window coordinates) so BreakView can center its
  /// content on the primary screen instead of the union's midpoint.
  Future<Rect> _virtualScreenBounds() async {
    try {
      final List<Display> displays = await screenRetriever.getAllDisplays();
      if (displays.isEmpty) throw StateError('no displays reported');
      final Display primary = await screenRetriever.getPrimaryDisplay();
      final VirtualDisplayGeometry geometry = virtualDisplayGeometry(
        displays: displays,
        primaryDisplay: primary,
        windowDevicePixelRatio: windowManager.getDevicePixelRatio(),
        filterVirtualDisplays: Platform.isWindows,
      );
      primaryDisplayLocalRect = geometry.primaryLocalBounds;
      primaryDisplayBounds = geometry.primaryBounds;
      // Log actual native geometry reads only. The watchdog reuses the cached
      // result between topology changes/TTL expiry, so normal 2-second checks
      // no longer produce repeated disk writes here.
      AppLogger.instance.info(
        'window: screen bounds computed (${geometry.displayCount} physical display(s), '
        '${geometry.virtualBounds.width}x${geometry.virtualBounds.height} at '
        '(${geometry.virtualBounds.left},${geometry.virtualBounds.top}), '
        'windowDpr=${windowManager.getDevicePixelRatio()} '
        'primary rect ${geometry.primaryLocalBounds} '
        'excluded virtual=${geometry.excludedVirtualDisplayIds})',
      );
      return geometry.virtualBounds;
    } catch (e) {
      AppLogger.instance.warn(
        'window: getAllDisplays failed, falling back to primary only: $e',
      );
      final Display primary = await screenRetriever.getPrimaryDisplay();
      final VirtualDisplayGeometry geometry = virtualDisplayGeometry(
        displays: <Display>[primary],
        primaryDisplay: primary,
        windowDevicePixelRatio: windowManager.getDevicePixelRatio(),
        // There is no inventory to prove which display is virtual. Preserve
        // the OS primary rather than guessing and making the app disappear.
        filterVirtualDisplays: false,
      );
      primaryDisplayLocalRect = geometry.primaryLocalBounds;
      primaryDisplayBounds = geometry.primaryBounds;
      return geometry.virtualBounds;
    }
  }

  Future<void> applyMainMode() => _transitionGate.run(
    'main',
    () => _withFadeTransition(_applyMainModeBody),
  );

  Future<void> _applyMainModeBody() async {
    state = WindowMode.main;
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setSkipTaskbar(false);
    await windowManager.setTitleBarStyle(TitleBarStyle.normal);
    await windowManager.setResizable(true);
    await windowManager.setHasShadow(true);
    // Same fix as applyBreakMode(): clear the widget-mode max-size pin
    // before setting the (larger) main-window size, or setSize below gets
    // silently clamped back to widget dimensions.
    await windowManager.setMaximumSize(const Size(100000, 100000));
    await windowManager.setMinimumSize(const Size(720, 520));
    await windowManager.setSize(kMainSize);
    if (Platform.isWindows) {
      final Offset? position = await _centerOnVerifiedPhysicalDisplay(
        kMainSize,
      );
      if (position == null) {
        AppLogger.instance.warn(
          'window: no verified physical display bounds; preserving current main-window position',
        );
      }
    } else {
      await windowManager.center();
    }
    await windowManager.show();
    await windowManager.focus();
    if (KeyboardBlockService.instance.isInstalled) {
      // Refresh immediately after the compact timer expands for settings;
      // the periodic bounds poll remains the fallback for later moves.
      KeyboardBlockService.instance.allowMouseInsideOverlay(compact: true);
    }
    IdleHideController.instance.notifyShown(reason: 'main_mode');
    AppLogger.instance.info('window: main mode applied');
  }

  Future<Offset?> _centerOnVerifiedPhysicalDisplay(Size windowSize) async {
    try {
      final List<Display> displays = await screenRetriever.getAllDisplays();
      final List<Display> physicalDisplays = displays
          .where((Display display) => !isVirtualDisplay(display))
          .toList(growable: false);
      if (physicalDisplays.isEmpty) return null;

      final Display primary = await screenRetriever.getPrimaryDisplay();
      final VirtualDisplayGeometry geometry = virtualDisplayGeometry(
        displays: displays,
        primaryDisplay: primary,
        windowDevicePixelRatio: windowManager.getDevicePixelRatio(),
        filterVirtualDisplays: true,
      );
      final Offset? position = centeredWindowPosition(
        windowSize,
        geometry.primaryBounds,
      );
      if (position == null) return null;
      await windowManager.setPosition(position);
      AppLogger.instance.info(
        'window: main window centered on verified physical display at $position; '
        'excluded virtual=${geometry.excludedVirtualDisplayIds}',
      );
      return position;
    } catch (error) {
      AppLogger.instance.warn(
        'window: physical display centering unavailable; preserving current position: $error',
      );
      return null;
    }
  }

  double? _tryParse(String? s) => s == null ? null : double.tryParse(s);
}

final StateNotifierProvider<WindowModeController, WindowMode>
windowModeProvider = StateNotifierProvider<WindowModeController, WindowMode>(
  (Ref ref) => WindowModeController(),
);
