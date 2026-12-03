import 'dart:io' show Directory, File, FileStat, FileSystemEntity, Platform, Process, ProcessResult;

import 'package:flutter/services.dart';

import 'app_logger.dart';

/// Bridge to the macOS native [AppBlockBridge] inside MainFlutterWindow.swift.
///
/// What it does:
///   * Push the current "active right now" target list to the native
///     enforcer via [setTargets]. Native side keeps the list in memory and
///     terminates matching apps every 2 s (and on every NSWorkspace launch
///     notification).
///   * Read back diagnostic state for the test screen via [status].
///
/// Why a method channel: keeping the data flow in one direction (Dart → Swift)
/// avoids native-side persistence — DB stays the single source of truth and
/// we just keep the enforcer's in-memory list synced.
final class MacAppBlockService {
  MacAppBlockService._();
  static final MacAppBlockService instance = MacAppBlockService._();

  static const MethodChannel _channel =
      MethodChannel('com.sixvpnblocker.app/app_block');

  static const String _sanctuaryPlaceId = '87849381901583';

  Future<bool?> _classifyLatestMacRobloxLog() async {
    try {
      final String home = Platform.environment['HOME'] ?? '';
      if (home.isEmpty) return null;
      final Directory logsDir = Directory('$home/Library/Logs/Roblox');
      if (!await logsDir.exists()) return null;
      File? newest;
      DateTime? newestTime;
      await for (final FileSystemEntity ent in logsDir.list(followLinks: false)) {
        if (ent is! File) continue;
        final String low = ent.path.toLowerCase();
        if (!low.endsWith('.log') || !low.contains('_player_')) continue;
        final FileStat st = await ent.stat();
        if (newestTime == null || st.modified.isAfter(newestTime)) {
          newestTime = st.modified;
          newest = ent;
        }
      }
      if (newest == null) return null;
      final List<String> lines = await newest.readAsLines();
      final int start = lines.length > 300 ? lines.length - 300 : 0;
      for (int i = lines.length - 1; i >= start; i--) {
        final String low = lines[i].toLowerCase();
        if (low.contains('creating client process:')) continue;
        if (low.contains('client:disconnect') ||
            low.contains('places/mobile.rbxl')) {
          return null;
        }
        final RegExpMatch? joinMatch = RegExp(
          r'joining game\b.*?\bplace\s+(\d+)',
        ).firstMatch(low);
        if (joinMatch != null) return joinMatch.group(1) == _sanctuaryPlaceId;
        final RegExpMatch? idMatch = RegExp(
          r'placeid[:=]\s*(\d+)',
        ).firstMatch(low);
        if (idMatch != null) return idMatch.group(1) == _sanctuaryPlaceId;
      }
    } catch (_) {}
    return null;
  }

  Future<bool> isSanctuaryPid(int pid) async {
    if (!Platform.isMacOS || pid <= 0) return false;
    final bool? logActive = await _classifyLatestMacRobloxLog();
    return logActive ?? true;
  }

  Future<bool> isSanctuaryRunning() async {
    if (!Platform.isMacOS) return false;
    final bool? logActive = await _classifyLatestMacRobloxLog();
    return logActive ?? true;
  }

  Future<void> setTargets(List<String> names) async {
    if (!Platform.isMacOS) return;
    try {
      await _channel.invokeMethod<Map<Object?, Object?>>(
        'setTargets',
        <String, Object?>{'targets': names},
      );
      AppLogger.instance.info(
          'mac_app_block.setTargets count=${names.length} → $names');
    } on PlatformException catch (e) {
      AppLogger.instance.error('mac_app_block.setTargets failed', error: e);
    } on MissingPluginException catch (e) {
      // Happens when running an older bundle that doesn't yet have the
      // native bridge. Surface in the log instead of crashing.
      AppLogger.instance.warn('mac_app_block bridge missing: $e');
    }
  }

  Future<Map<String, Object?>?> status() async {
    if (!Platform.isMacOS) return null;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>('getStatus');
      if (raw is Map) {
        return raw.map((Object? k, Object? v) =>
            MapEntry<String, Object?>(k.toString(), v));
      }
    } catch (e) {
      AppLogger.instance.warn('mac_app_block.getStatus failed: $e');
    }
    return null;
  }

  /// Force an immediate sweep on the native side — used by the test screen
  /// so the user can verify blocking without waiting up to 2 s for the
  /// monitor timer to tick.
  Future<void> kickNow() async {
    if (!Platform.isMacOS) return;
    try {
      await _channel.invokeMethod<bool>('kickNow');
    } catch (_) {/* best-effort diagnostic */}
  }
}
