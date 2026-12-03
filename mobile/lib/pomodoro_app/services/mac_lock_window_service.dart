import 'dart:convert';

import '../models/mac_lock_window.dart';
import 'app_logger.dart';
import 'settings_service.dart';

/// Stores/reads/enforces Mac's `lockMode.activeWindows[]` — see
/// [MacLockWindow]'s doc. Purely additive to [LockScreenService]'s existing
/// single-window schedule check: never touches whether OS-lock is enabled
/// at all (that stays 100% local, per the standing "no silent remote
/// hard-lock" safety policy), only widens WHEN it fires while already on.
class MacLockWindowService {
  MacLockWindowService._();
  static final MacLockWindowService instance = MacLockWindowService._();

  final SettingsService _settings = SettingsService.instance;

  /// Applies an incoming `settings.lockMode.activeWindows` list — Mac's
  /// schema has no per-field `updatedAt` for this array (unlike
  /// `noLockSchedule`/`timeOverrides`), so this always stores the latest
  /// received list verbatim; Mac's own snapshot always reflects its current
  /// full set anyway (never a delta).
  Future<void> applyIncoming(Object? rawActiveWindows) async {
    if (rawActiveWindows is! List) return;
    final List<MacLockWindow> windows = rawActiveWindows.map(MacLockWindow.fromJson).whereType<MacLockWindow>().toList();
    await _settings.setString(
      SettingsService.kMacLockWindowsJson,
      jsonEncode(<Object?>[for (final MacLockWindow w in windows) w.toJson()]),
    );
    if (windows.isNotEmpty) {
      AppLogger.instance.info('mac_lock_window: stored ${windows.length} window(s) from Mac');
    }
  }

  Future<List<MacLockWindow>> loadWindows() async {
    final String? raw = await _settings.getString(SettingsService.kMacLockWindowsJson, null);
    if (raw == null || raw.isEmpty) return const <MacLockWindow>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is List) return decoded.map(MacLockWindow.fromJson).whereType<MacLockWindow>().toList();
    } catch (_) {}
    return const <MacLockWindow>[];
  }

  /// For echoing back in the outgoing snapshot — verbatim round-trip.
  Future<List<Object?>> rawForSnapshot() async {
    final List<MacLockWindow> windows = await loadWindows();
    return <Object?>[for (final MacLockWindow w in windows) w.toJson()];
  }

  Future<bool> anyActiveAt(DateTime now) async {
    final List<MacLockWindow> windows = await loadWindows();
    return windows.any((MacLockWindow w) => w.isActiveAt(now));
  }

  Future<bool> hasAny() async => (await loadWindows()).isNotEmpty;
}
