import 'dart:async';

import 'package:window_manager/window_manager.dart';

import 'app_logger.dart';

/// If the app is truly idle (no focus/break session running) AND there has
/// been no user interaction for [kIdleTimeout], fully hides the window
/// (not just faded to low opacity) — an idle timer sitting on screen doing
/// nothing is clutter. Only the tray icon ("열기") brings it back.
///
/// Deliberately simple: a single last-interaction timestamp + a coarse
/// periodic check, no dedicated input-tracking infra. `recordInteraction()`
/// is called from the handful of places a user can actually interact with
/// this app (widget hover/drag/buttons, main window taps/focus, tray menu
/// use) — see call sites in `widget_view.dart`, `main_view.dart`, and
/// `main.dart`'s window/tray listeners.
class IdleHideController {
  IdleHideController._();
  static final IdleHideController instance = IdleHideController._();

  static const Duration kIdleTimeout = Duration(minutes: 5);
  static const Duration kCheckInterval = Duration(seconds: 30);

  DateTime _lastInteraction = DateTime.now();
  Timer? _timer;
  bool _hidden = false;
  bool _enabled = false;
  bool Function() _isIdlePhase = () => false;

  /// [isIdlePhase] should return true only when `TimerEngine.state.phase`
  /// is `TimerPhase.idle` — never hide while a focus/break session is
  /// running, and stand down automatically the instant one starts (the
  /// periodic check simply stops matching once this returns false; no
  /// separate "session started" signal needed).
  ///
  /// [enabled] gates the whole feature — default false (see
  /// SettingsService.kIdleAutoHideEnabled): users reported the widget
  /// "disappearing" mid-use, which was this auto-hide firing during a gap
  /// between sessions. Off by default now; opt back in via Settings.
  void start({required bool Function() isIdlePhase, bool enabled = false}) {
    _isIdlePhase = isIdlePhase;
    _enabled = enabled;
    _lastInteraction = DateTime.now();
    _timer?.cancel();
    _timer = Timer.periodic(kCheckInterval, (_) => _check());
  }

  /// Live-toggled from Settings without needing to restart [start].
  void setEnabled(bool enabled) {
    _enabled = enabled;
  }

  void recordInteraction() {
    _lastInteraction = DateTime.now();
  }

  Future<void> _check() async {
    if (!_enabled) return;
    if (_hidden) return;
    if (!_isIdlePhase()) return;
    final Duration since = DateTime.now().difference(_lastInteraction);
    if (since < kIdleTimeout) return;
    _hidden = true;
    AppLogger.instance.info(
        'idle_hide: no interaction for ${kIdleTimeout.inMinutes}m, hiding window');
    try {
      await windowManager.hide();
    } catch (e) {
      AppLogger.instance.warn('idle_hide: hide failed: $e');
    }
  }

  /// Call whenever some code path is about to (or just did) call
  /// `windowManager.show()` on the user's behalf (tray "열기", a new focus
  /// session starting, etc.) so our own hidden-flag and interaction clock
  /// stay in sync.
  void notifyShown({String reason = 'interaction'}) {
    if (_hidden) {
      AppLogger.instance.info('idle_hide: shown via $reason');
    }
    _hidden = false;
    recordInteraction();
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
