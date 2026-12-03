import 'app_logger.dart';

/// Windows session locking is intentionally disabled. Pomodoro breaks use
/// the app's fullscreen red overlay so the timer remains visible and the
/// Windows sign-in surface never hides it or makes the user think they were
/// logged out.
class LockScreenService {
  LockScreenService._();
  static final LockScreenService instance = LockScreenService._();

  /// Legacy entry point retained for existing timer callers. Never invoke
  /// Win32 LockWorkStation from a Pomodoro break; the in-app break overlay
  /// provides the visible lock without changing the Windows session state.
  Future<void> lockIfEnabledForBreak() async {
    AppLogger.instance.info(
      'lock_screen: Windows workstation lock disabled; keeping the Pomodoro red overlay visible',
    );
  }
}
