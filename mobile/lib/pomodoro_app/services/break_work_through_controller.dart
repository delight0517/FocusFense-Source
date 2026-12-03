import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';
import 'package:window_manager/window_manager.dart';

import 'app_logger.dart';

/// Lets the user "work through" a break instead of only ever hitting Skip.
///
/// While a break is running, the fullscreen red overlay starts fully
/// blocking (opaque, click-catching) as before. The moment the user does
/// ANYTHING — moves the mouse or types — signaling they want to reach
/// whatever's underneath, the window becomes click-through
/// (`setIgnoreMouseEvents`) and fades down to just a thin breathing red
/// border so the desktop/other apps are usable, while still visibly
/// reminding them a break is running. If there's no input for
/// [kIdleReturnDelay], the overlay fades back to reclaim the screen.
///
/// Activity is detected via the OS-wide `GetLastInputInfo` (mouse AND
/// keyboard, tracked by Windows regardless of which window has focus)
/// rather than Flutter pointer/key events, because once the window is
/// click-through Flutter never receives pointer events again, and typing
/// happens in whatever app is underneath, not in our window at all — this
/// is the only way to detect "the user is doing something" in that state.
class BreakWorkThroughController {
  BreakWorkThroughController._();
  static final BreakWorkThroughController instance = BreakWorkThroughController._();

  static const Duration kIdleReturnDelay = Duration(seconds: 10);
  static const Duration kPollInterval = Duration(milliseconds: 200);

  Timer? _pollTimer;
  bool _workThrough = false;
  void Function(bool workThrough)? _onChange;

  void start(void Function(bool workThrough) onChange) {
    _onChange = onChange;
    _workThrough = false;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(kPollInterval, (_) => _tick());
  }

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (_workThrough) {
      windowManager.setIgnoreMouseEvents(false);
    }
    _workThrough = false;
    _onChange = null;
  }

  void _tick() {
    final int idleMs = _systemIdleMs();

    if (idleMs < kPollInterval.inMilliseconds) {
      // Input happened within the last poll tick — mouse move OR keypress.
      if (!_workThrough) {
        _workThrough = true;
        windowManager.setIgnoreMouseEvents(true, forward: true);
        AppLogger.instance.info('break_work_through: input detected -> click-through border mode');
        _onChange?.call(true);
      }
    } else if (_workThrough && idleMs >= kIdleReturnDelay.inMilliseconds) {
      _workThrough = false;
      windowManager.setIgnoreMouseEvents(false);
      windowManager.show();
      windowManager.focus();
      AppLogger.instance.info('break_work_through: idle ${kIdleReturnDelay.inSeconds}s -> block mode restored');
      _onChange?.call(false);
    }
  }

  /// Milliseconds since the last system-wide mouse or keyboard input.
  int _systemIdleMs() {
    final Pointer<LASTINPUTINFO> info = calloc<LASTINPUTINFO>();
    try {
      info.ref.cbSize = sizeOf<LASTINPUTINFO>();
      if (GetLastInputInfo(info) == 0) return kPollInterval.inMilliseconds;
      final int nowTicks = GetTickCount();
      // Both GetTickCount() and dwTime wrap to 0 every ~49.7 days of
      // uptime. A plain subtraction goes negative right at that boundary
      // (e.g. now=5, last=4294967290 -> -4294967285), which would read as
      // "just active" or "impossibly idle" depending on sign handling.
      // Masking to 32-bit unsigned reproduces the wraparound correctly.
      return (nowTicks - info.ref.dwTime) & 0xFFFFFFFF;
    } finally {
      calloc.free(info);
    }
  }
}
