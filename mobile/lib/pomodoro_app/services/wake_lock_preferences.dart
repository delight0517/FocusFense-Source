import 'settings_service.dart';
import 'wake_lock_service.dart';
import 'app_logger.dart';

/// Persistence and cancellation boundary for the post-wake lock settings UI.
abstract interface class WakeLockPreferences {
  Future<bool> readEnabled();
  Future<int> readDurationMinutes();
  Future<bool> readCutoffEnabled();
  Future<int> readCutoffMinute();
  Future<void> setEnabled(bool enabled);
  Future<void> setDurationMinutes(int minutes);
  Future<void> setCutoffEnabled(bool enabled);
  Future<void> setCutoffMinute(int minute);
}

class SettingsWakeLockPreferences implements WakeLockPreferences {
  const SettingsWakeLockPreferences();

  @override
  Future<bool> readEnabled() =>
      SettingsService.instance.getBool('wake_lock_enabled', false);

  @override
  Future<int> readDurationMinutes() =>
      SettingsService.instance.getInt('wake_lock_minutes', 120);

  @override
  Future<bool> readCutoffEnabled() => SettingsService.instance.getBool(
    SettingsService.kWakeLockCutoffEnabled,
    true,
  );

  @override
  Future<int> readCutoffMinute() => SettingsService.instance.getInt(
    SettingsService.kWakeLockCutoffMinute,
    12 * 60,
  );

  @override
  Future<void> setEnabled(bool enabled) async {
    await SettingsService.instance.setBool('wake_lock_enabled', enabled);
    if (!enabled) await WakeLockService.instance.cancel();
  }

  @override
  Future<void> setDurationMinutes(int minutes) =>
      SettingsService.instance.setInt('wake_lock_minutes', minutes);

  @override
  Future<void> setCutoffEnabled(bool enabled) async {
    await SettingsService.instance.setBool(
      SettingsService.kWakeLockCutoffEnabled,
      enabled,
    );
    AppLogger.instance.info(
      'wake_lock: daily cutoff preference changed source=local-ui enabled=$enabled',
    );
  }

  @override
  Future<void> setCutoffMinute(int minute) async {
    final normalized = minute.clamp(0, 1439).toInt();
    await SettingsService.instance.setInt(
      SettingsService.kWakeLockCutoffMinute,
      normalized,
    );
    AppLogger.instance.info(
      'wake_lock: daily cutoff minute changed source=local-ui minute=$normalized',
    );
  }
}
