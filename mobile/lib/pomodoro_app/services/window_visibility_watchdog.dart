import 'dart:async';
import 'dart:ui';

import 'package:window_manager/window_manager.dart';

import 'app_logger.dart';
import 'keyboard_block_service.dart';
import 'emergency_foreground_probe.dart';
import 'window_mode_controller.dart';

/// Self-heals the widget/break window if it silently stops being actually
/// visible on screen while a focus or break session is running — the user
/// hit exactly this on 2026-07-24 ("타이머가 돌고 있는데 위젯이 안 뜬다"): the
/// window can end up hidden, minimized, or positioned off whatever the
/// CURRENT primary display's bounds are (monitor unplugged/resolution
/// changed since the position was last saved, some other window_manager
/// call leaving `alwaysOnTop` dropped, etc.) without any single code path
/// being the one "bug" to blame.
///
/// Rather than chase every individual root cause, this runs a cheap
/// periodic sanity check ONLY while a session is actually running (never
/// while idle — see [start]/[stop], driven by TimerEngine phase in
/// main.dart) and re-asserts the correct window state the moment it
/// notices something's wrong. A session running with no visible timer on
/// screen should never be possible again, regardless of which specific
/// thing caused it.
class WindowVisibilityWatchdog {
  WindowVisibilityWatchdog._();
  static final WindowVisibilityWatchdog instance = WindowVisibilityWatchdog._();

  // Now runs for the app's entire lifetime (not just while a session is
  // active — @incident 2026-07-24 round 2), so a shorter interval keeps
  // "disappeared while idly working" recoveries snappy without meaningful
  // extra cost (this check is a handful of cheap window_manager getters).
  // Windows Show Desktop can minimize borderless/topmost windows without a
  // dependable window_manager minimize callback. Two confirmed bad samples
  // now recover within about four seconds instead of twenty, so the mini
  // timer returns promptly after the mouse's Show Desktop button is used.
  static const Duration kCheckInterval = Duration(seconds: 2);
  // How far off the current display's bounds the window is allowed to sit
  // before it's considered "lost" — a small margin so a window that's
  // mostly on-screen but slightly past an edge (dragged near a corner)
  // isn't treated as an error.
  static const double kOffscreenMargin = 24;

  // @incident 2026-08-23 ("Photoshop/PureRef z-order got weird after the
  // timer update"): this used to re-issue setAlwaysOnTop(true) every 2s to
  // keep the widget above PureRef. That was too blunt: on Windows, topmost
  // windows are ordered by the most recent SetWindowPos(HWND_TOPMOST) call,
  // so constantly touching the timer window turns the desktop into a z-order
  // tug-of-war with other pinned apps. In practice Photoshop ended up in the
  // topmost band too, causing newly opened windows and PureRef to appear
  // behind it. Keep the timer topmost when entering widget/break mode, and
  // only re-apply the full mode when the visibility watchdog detects a real
  // lost/hidden/offscreen window. This preserves recovery without constantly
  // reshuffling other apps.

  // @incident 2026-08-22: user reported the widget window sitting exactly
  // where it should, `isVisible`/`isMinimized`/offscreen all reading fine,
  // yet rendering as a flat black rectangle -- no ring, no mm:ss digits.
  // This is a per-pixel-transparent layered window (see the note on
  // setBackgroundColor in WindowModeController) whose DWM-composited swap
  // chain can go stale after the window sits untouched for a long stretch,
  // independent of any of the position/visibility checks above -- none of
  // which detect "window is on-screen but its content stopped repainting".
  // Killing and relaunching the process fixed it instantly (forces Flutter
  // to recreate the swap chain), so the cheap in-process equivalent is a
  // periodic no-visible-effect 1px position nudge: shift the window by a
  // pixel then immediately shift it back. That round-trip forces Windows to
  // invalidate and recomposite the window's surface without an actual
  // fade/animation, so it never reads as a jump on screen. (A size nudge
  // would be simpler, but widget mode pins setMaximumSize to kWidgetSize
  // exactly -- see WindowModeController -- so a +1 grow would just get
  // silently clamped back to the same size and never actually invalidate
  // anything; position isn't constrained that way.)
  static const Duration kRepaintNudgeInterval = Duration(minutes: 5);

  Timer? _timer;
  Timer? _repaintNudgeTimer;
  Timer? _emergencyHandoffTimer;
  WindowModeController? _controller;
  WindowMode Function()? _currentMode;
  Future<void> Function()? _onEmergencyDesktopWork;
  bool _expectedAppSeenDuringEmergency = false;
  bool _emergencyRelockInProgress = false;
  bool _checkInProgress = false;

  // @incident 2026-08-10: user reported the widget snapping back to its old
  // saved position while trying to drag it, and again right after taking a
  // screenshot (via LaunchPad's new screen-capture feature). This window is
  // a per-pixel-transparent, always-on-top, hidden-title-bar layered window
  // — exactly the kind of window whose `isVisible()`/z-order state can read
  // as transiently "off" for a single poll tick when something else (a
  // screen-capture call, a DWM composition hiccup, a mid-drag native
  // message-loop block) disturbs window state for a moment, without the
  // window actually being lost. Previously a single bad tick triggered
  // `applyWidgetMode()`, which re-pins the window to the OLD saved
  // coordinates — from the user's side this reads as "it keeps jumping
  // back to the same spot no matter where I put it". Requiring the SAME
  // bad reading on two consecutive ticks (kCheckInterval apart) filters out
  // one-off blips while still catching a genuinely stuck/lost window within
  // one extra interval — the original safety net (@incident 2026-07-24)
  // is preserved, just no longer trigger-happy on transient noise.
  int _consecutiveBadChecks = 0;

  /// [currentMode] reads the live mode from Riverpod (e.g.
  /// `() => container.read(windowModeProvider)`) — [WindowModeController]'s
  /// own `state` getter is `@protected`/test-only, so this avoids reaching
  /// into it directly from another service.
  void start(
    WindowModeController controller,
    WindowMode Function() currentMode, {
    required Future<void> Function() onEmergencyDesktopWork,
  }) {
    _controller = controller;
    _currentMode = currentMode;
    _onEmergencyDesktopWork = onEmergencyDesktopWork;
    _timer?.cancel();
    _timer = Timer.periodic(kCheckInterval, (_) => _check());
    _repaintNudgeTimer?.cancel();
    _repaintNudgeTimer = Timer.periodic(
      kRepaintNudgeInterval,
      (_) => _repaintNudge(),
    );
    _emergencyHandoffTimer?.cancel();
    _emergencyHandoffTimer = Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => unawaited(_checkEmergencyHandoffFlow()),
    );
  }

  Future<void> _checkEmergencyHandoffFlow() async {
    final WindowModeController? controller = _controller;
    if (controller == null ||
        !<WindowMode>{
          WindowMode.breakFullscreen,
          WindowMode.breakCompact,
        }.contains(_currentMode?.call())) {
      _resetEmergencyTracking();
      return;
    }

    final KeyboardBlockService block = KeyboardBlockService.instance;
    if (block.isAiWorkDesktopAccessActive) {
      _resetEmergencyTracking();
      return;
    }
    if (!block.isEmergencyDesktopAccessActive) {
      _resetEmergencyTracking();
      return;
    }

    final String? expectedProcess = block.expectedEmergencyProcessName;
    if (expectedProcess == null) {
      _resetEmergencyTracking();
      return;
    }
    final bool expectedProcessForeground = isEmergencyProcessForeground(
      expectedProcess,
    );
    if (expectedProcessForeground) {
      _expectedAppSeenDuringEmergency = true;
      return;
    }

    if (!_expectedAppSeenDuringEmergency) {
      // A named target is only accepted after the handoff code verified it
      // was foreground before releasing the input hooks.
      _expectedAppSeenDuringEmergency = true;
    }

    // Lock again on the first poll where the one expected emergency app is
    // no longer foreground; a switch to any other app cannot extend access.
    if (_emergencyRelockInProgress) return;

    _emergencyRelockInProgress = true;
    try {
      AppLogger.instance.info(
        'emergency_handoff: expected foreground app lost; immediately restoring strict break',
      );
      await _onEmergencyDesktopWork?.call();
    } catch (error) {
      AppLogger.instance.warn(
        'emergency_handoff: could not restore break after foreground change (${error.runtimeType})',
      );
    } finally {
      _emergencyRelockInProgress = false;
      _resetEmergencyTracking();
    }
  }

  void _resetEmergencyTracking() {
    _expectedAppSeenDuringEmergency = false;
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _repaintNudgeTimer?.cancel();
    _repaintNudgeTimer = null;
    _emergencyHandoffTimer?.cancel();
    _emergencyHandoffTimer = null;
    _controller = null;
    _currentMode = null;
    _onEmergencyDesktopWork = null;
    _resetEmergencyTracking();
    _consecutiveBadChecks = 0;
  }

  Future<void> _repaintNudge() async {
    if (KeyboardBlockService.instance.isEmergencyDesktopAccessActive ||
        KeyboardBlockService.instance.isAiWorkDesktopAccessActive)
      return;
    final WindowMode Function()? currentMode = _currentMode;
    if (currentMode == null) return;
    if (currentMode() == WindowMode.main) return;
    try {
      final Offset pos = await windowManager.getPosition();
      await windowManager.setPosition(Offset(pos.dx + 1, pos.dy));
      await windowManager.setPosition(pos);
    } catch (e) {
      // best-effort -- a failed nudge just waits for the next interval.
      AppLogger.instance.warn(
        'window_visibility_watchdog: repaint nudge failed: $e',
      );
    }
  }

  Future<void> _check() async {
    if (_currentMode?.call() != WindowMode.breakCompact &&
        (KeyboardBlockService.instance.isEmergencyDesktopAccessActive ||
            KeyboardBlockService.instance.isAiWorkDesktopAccessActive)) {
      _consecutiveBadChecks = 0;
      return;
    }
    final WindowModeController? controller = _controller;
    final WindowMode Function()? currentMode = _currentMode;
    if (controller == null || currentMode == null) return;
    final WindowMode mode = currentMode();
    // Never fights the user while they're actively looking at the main
    // settings/stats view — only widget and break-fullscreen are
    // "should always be visible while a session runs" states.
    if (mode == WindowMode.main) return;
    if (mode == WindowMode.breakFullscreen &&
        KeyboardBlockService.instance.isSaveGraceActive) {
      _consecutiveBadChecks = 0;
      return;
    }
    // Timer.periodic does not wait for an async callback. Skip a tick if a
    // native window/display query from the previous tick is still pending.
    if (_checkInProgress) return;
    _checkInProgress = true;

    try {
      final bool visible = await windowManager.isVisible();
      final bool minimized = await windowManager.isMinimized();
      final bool offscreen = await _isOffscreen(controller);
      final Rect? breakBoundsError = mode == WindowMode.breakFullscreen
          ? await _breakBoundsError(controller)
          : null;
      final bool badlySizedBreak =
          breakBoundsError != null &&
          (breakBoundsError.width > 0.15 || breakBoundsError.height > 0.15);

      if (visible && !minimized && !offscreen && breakBoundsError == null) {
        _consecutiveBadChecks = 0;
        return;
      }

      // Battery saver or display wake can change resolution while Windows
      // keeps the old fullscreen window bounds. A severe size mismatch is
      // unambiguous, so repair it on the first check instead of waiting for
      // the normal two-sample visibility debounce.
      if (badlySizedBreak) {
        AppLogger.instance.warn(
          'window_visibility_watchdog: break window no longer fills the virtual screen '
          '(widthError=${(breakBoundsError.width * 100).toStringAsFixed(0)}%, '
          'heightError=${(breakBoundsError.height * 100).toStringAsFixed(0)}%) — restoring fullscreen',
        );
        _consecutiveBadChecks = 0;
        await controller.applyBreakMode();
        return;
      }

      _consecutiveBadChecks++;
      if (_consecutiveBadChecks < 2) {
        AppLogger.instance.info(
          'window_visibility_watchdog: bad reading #$_consecutiveBadChecks '
          '(mode=$mode visible=$visible minimized=$minimized offscreen=$offscreen '
          'breakBoundsError=$breakBoundsError) '
          '- waiting for confirmation before recovering',
        );
        return;
      }

      AppLogger.instance.warn(
        'window_visibility_watchdog: recovering (mode=$mode visible=$visible '
        'minimized=$minimized offscreen=$offscreen breakBoundsError=$breakBoundsError)',
      );
      _consecutiveBadChecks = 0;
      if (mode == WindowMode.breakFullscreen) {
        await controller.applyBreakMode();
      } else if (mode == WindowMode.breakCompact) {
        await controller.applyBreakCompactMode();
      } else {
        await controller.applyWidgetMode();
      }
    } catch (e) {
      AppLogger.instance.warn('window_visibility_watchdog: check failed: $e');
    } finally {
      _checkInProgress = false;
    }
  }

  /// Returns normalized position and size errors for a fullscreen break.
  /// A null result means the window matches the current virtual display.
  Future<Rect?> _breakBoundsError(WindowModeController controller) async {
    try {
      final Rect expected = await controller.virtualScreenBounds();
      final Offset position = await windowManager.getPosition();
      final Size size = await windowManager.getSize();
      if (expected.width <= 0 || expected.height <= 0) return null;
      final double xError =
          (position.dx - expected.left).abs() / expected.width;
      final double yError =
          (position.dy - expected.top).abs() / expected.height;
      final double widthError =
          (size.width - expected.width).abs() / expected.width;
      final double heightError =
          (size.height - expected.height).abs() / expected.height;
      if (xError <= 0.03 &&
          yError <= 0.03 &&
          widthError <= 0.03 &&
          heightError <= 0.03) {
        return null;
      }
      return Rect.fromLTWH(xError, yError, widthError, heightError);
    } catch (_) {
      return null;
    }
  }

  // @incident 2026-08-19: this used to check only against the PRIMARY
  // display's bounds (0,0 .. work.width,work.height), so on a multi-monitor
  // setup with a second display sitting at negative X, a widget the user
  // deliberately dragged onto that monitor read as "offscreen" every 10s
  // check — after 2 consecutive bad ticks this fired `applyWidgetMode()`,
  // which re-pins to the (primary-clamped) saved position. From the user's
  // side: "I move it and it drags itself back within seconds." Now checks
  // against the union of ALL displays (via [controller]'s virtual bounds —
  // the same ones [WindowModeController] uses to place/clamp the widget) so
  // any monitor counts as "on screen".
  Future<bool> _isOffscreen(WindowModeController controller) async {
    try {
      final Offset pos = await windowManager.getPosition();
      final Size size = await windowManager.getSize();
      Rect bounds = await controller.virtualScreenBounds();
      bool offscreen = _isPositionOutsideBounds(pos, size, bounds);
      if (offscreen) {
        bounds = await controller.refreshVirtualScreenBoundsIfStale();
        offscreen = _isPositionOutsideBounds(pos, size, bounds);
      }
      return offscreen;
    } catch (_) {
      return false; // can't determine -> don't false-positive
    }
  }

  bool _isPositionOutsideBounds(Offset pos, Size size, Rect bounds) {
    final bool entirelyLeftOrAbove =
        pos.dx + size.width < bounds.left - kOffscreenMargin ||
        pos.dy + size.height < bounds.top - kOffscreenMargin;
    final bool entirelyRightOrBelow =
        pos.dx > bounds.right + kOffscreenMargin ||
        pos.dy > bounds.bottom + kOffscreenMargin;
    return entirelyLeftOrAbove || entirelyRightOrBelow;
  }
}
