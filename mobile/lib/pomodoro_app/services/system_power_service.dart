import 'dart:io';

import 'app_logger.dart';

/// The two deliberate, mouse-click-only escape valves on the "실제 잠금"
/// break screen (see BreakView) — added per user request alongside closing
/// the Ctrl+Alt+S hotkey bypass. The distinction from the hotkey that just
/// got closed: these require a visible, on-screen click during an active
/// strict lock, not a keyboard shortcut that could be pressed reflexively
/// (or by someone who doesn't know it's "supposed" to be locked) — and
/// [shutdown] in particular doesn't hand back working computer access at
/// all, it just turns the machine off.
class SystemPowerService {
  SystemPowerService._();
  static final SystemPowerService instance = SystemPowerService._();

  static const String closerTimerProcessName = 'closer_timer.exe';

  String? get closerTimerExecutable {
    if (!Platform.isWindows) return null;
    final String? localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.trim().isEmpty) return null;
    return '$localAppData\\35CloserTimer\\app\\$closerTimerProcessName';
  }

  bool get is35CloserTimerInstalled {
    final String? executable = closerTimerExecutable;
    return executable != null && File(executable).existsSync();
  }

  /// Opens only the installed 35 Closer Timer. Its Windows runner forwards a
  /// second launch to the existing tray instance and restores its window.
  Future<bool> open35CloserTimer() async {
    final String? executable = closerTimerExecutable;
    if (executable == null || !await File(executable).exists()) {
      AppLogger.instance.warn(
        '35_closer_timer: installed executable not found; no app launched',
      );
      return false;
    }
    try {
      await Process.start(
        executable,
        const <String>[],
        mode: ProcessStartMode.detached,
      );
      AppLogger.instance.info(
        '35_closer_timer: existing or new installed app activated',
      );
      return true;
    } catch (e) {
      AppLogger.instance.warn('35_closer_timer: launch failed: $e');
      return false;
    }
  }

  /// Schedules a shutdown [delaySeconds] from now (default 4s) instead of
  /// firing immediately — @incident 2026-07-28 (user request): an
  /// instant, zero-delay shutdown gave no chance to back out of a
  /// misclick. Windows' own `shutdown /t N` handles the delay natively, so
  /// [cancelPendingShutdown] (`shutdown /a`) works even if this app
  /// crashes or is killed during the countdown — the OS owns the pending
  /// shutdown, not a Dart Timer that would silently stop protecting
  /// against a misclick the moment the process died. Still safe even
  /// under strict lock's "no manual escape" design — unlike the closed
  /// Ctrl+Alt+S bypass, this doesn't hand back usable computer time, it
  /// ends the session (and the break) entirely once it actually fires.
  Future<void> shutdown({int delaySeconds = 4}) async {
    AppLogger.instance.info(
      'system_power: 컴퓨터 종료 clicked — issuing shutdown /s /t $delaySeconds',
    );
    try {
      await Process.run('shutdown', <String>['/s', '/t', '$delaySeconds']);
    } catch (e) {
      AppLogger.instance.warn('system_power: shutdown command failed: $e');
    }
  }

  /// Aborts a shutdown previously scheduled by [shutdown] — must be called
  /// before its delay elapses. No-ops (harmlessly returns a non-zero exit
  /// from `shutdown /a`) if nothing is pending.
  Future<void> cancelPendingShutdown() async {
    AppLogger.instance.info('system_power: 컴퓨터 종료 취소');
    try {
      await Process.run('shutdown', <String>['/a']);
    } catch (e) {
      AppLogger.instance.warn('system_power: cancel shutdown failed: $e');
    }
  }
}
