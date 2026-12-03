import 'dart:io';

import 'package:path/path.dart' as p;

/// Persistent Windows protection switches, separate from autostart/recovery.
/// Checked synchronously by boot entry points so cold starts never race async
/// preference loads.
final class WindowsProtectionModePrefs {
  WindowsProtectionModePrefs._();
  static final WindowsProtectionModePrefs instance =
      WindowsProtectionModePrefs._();

  static String get _markerPath {
    final String local = Platform.environment['LOCALAPPDATA'] ?? '';
    return p.join(local, 'SixVPNBlocker', 'protection_disabled_v1.json');
  }

  static String get _osHardeningOptInMarkerPath {
    final String local = Platform.environment['LOCALAPPDATA'] ?? '';
    return p.join(local, 'SixVPNBlocker', 'os_hardening_opted_in_v1.json');
  }

  static bool get isProtectionExplicitlyOff =>
      Platform.isWindows && File(_markerPath).existsSync();

  /// True when launched from a Steam/standard user package where OS-invasive
  /// operations (UAC prompts, hosts edits, watchdog auto-respawn, default
  /// browser prompts) stay off until the user explicitly opts in.
  static bool get isStandardPackageInstall {
    if (!Platform.isWindows) return false;
    try {
      final String exePath = Platform.resolvedExecutable;
      final String lower = exePath.toLowerCase();
      if (lower.contains('steamapps\\common')) return true;
      final String dir = File(exePath).parent.path;
      return File(p.join(dir, 'steam_appid.txt')).existsSync() ||
          File(p.join(dir, 'standard_user_mode.json')).existsSync();
    } catch (_) {
      return false;
    }
  }

  static bool get isOsHardeningOptedIn {
    if (!Platform.isWindows) return false;
    return File(_osHardeningOptInMarkerPath).existsSync();
  }

  static bool get shouldDeferOsHardening =>
      isProtectionExplicitlyOff ||
      (isStandardPackageInstall && !isOsHardeningOptedIn);

  Future<bool> isProtectionEnabled() async => !isProtectionExplicitlyOff;

  Future<void> setProtectionEnabled(bool enabled) async {
    if (!Platform.isWindows) return;
    final File marker = File(_markerPath);
    if (enabled) {
      if (await marker.exists()) await marker.delete();
      return;
    }
    await marker.parent.create(recursive: true);
    await marker.writeAsString('{"protectionDisabled":true}', flush: true);
  }

  Future<void> setOsHardeningOptedIn(bool enabled) async {
    if (!Platform.isWindows) return;
    final File marker = File(_osHardeningOptInMarkerPath);
    if (!enabled) {
      if (await marker.exists()) await marker.delete();
      return;
    }
    await marker.parent.create(recursive: true);
    await marker.writeAsString('{"osHardeningOptedIn":true}', flush: true);
  }
}
