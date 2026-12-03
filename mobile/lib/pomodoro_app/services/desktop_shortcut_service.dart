import 'dart:io';
import 'dart:convert';

import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'hidden_process_launcher.dart';

class DesktopShortcutService {
  DesktopShortcutService._();
  static final DesktopShortcutService instance = DesktopShortcutService._();

  static const String _shortcutName = 'FocusFence.lnk';
  static const String _canonicalExeName = 'vintage_pomodoro.exe';

  Future<void> ensureSingleShortcut() async {
    if (Platform.isWindows) return;
    try {
      final String desktop = Platform.environment['USERPROFILE'] != null
          ? p.join(Platform.environment['USERPROFILE']!, 'Desktop')
          : p.join(
              Platform.environment['HOMEDRIVE'] ?? 'C:',
              Platform.environment['HOMEPATH'] ?? r'\Users\delig',
              'Desktop',
            );
      final Directory desktopDir = Directory(desktop);
      if (!await desktopDir.exists()) return;

      final String canonicalExe = _canonicalExecutablePath();
      final String shortcutPath = p.join(desktopDir.path, _shortcutName);

      for (final FileSystemEntity entity in desktopDir.listSync(
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final String name = p.basename(entity.path).toLowerCase();
        if (name.endsWith('.lnk') &&
            (name.contains('pomodoro') || name == 'focusfence.lnk') &&
            name != _shortcutName.toLowerCase()) {
          try {
            await entity.delete();
            AppLogger.instance.info(
              'desktop: removed stale shortcut ${entity.path}',
            );
          } catch (e) {
            AppLogger.instance.warn(
              'desktop: could not remove stale shortcut ${entity.path}: $e',
            );
          }
        }
      }

      await _writeShortcut(shortcutPath, canonicalExe);
      AppLogger.instance.info(
        'desktop: ensured single shortcut -> $canonicalExe',
      );
    } catch (e) {
      AppLogger.instance.warn('desktop: ensureSingleShortcut failed: $e');
    }
  }

  /// Resolves to the Release exe even when running from a Debug build
  /// (see [AutostartService], which shares this to avoid registering a
  /// debug binary that may not exist on the next run).
  String canonicalExecutablePath() => _canonicalExecutablePath();

  String _canonicalExecutablePath() {
    final localData = Platform.environment['LOCALAPPDATA'];
    if (localData != null) {
      final installRoot = p.join(localData, 'Programs', 'VintagePomodoro');
      try {
        final state = jsonDecode(
          File(
            p.join(installRoot, 'safe-install-state.json'),
          ).readAsStringSync(),
        );
        final target = state['currentShortcutTarget'];
        if (target is String &&
            p.isWithin(p.join(installRoot, 'versions'), target) &&
            p.basename(target) == _canonicalExeName &&
            File(target).existsSync()) {
          return target;
        }
      } catch (_) {
        /* No versioned installation yet. */
      }
    }
    final String resolved = Platform.resolvedExecutable;
    final String normalized = p.normalize(resolved);
    if (normalized.toLowerCase().contains(
      '${p.separator}debug${p.separator}',
    )) {
      final Directory exeDir = File(resolved).parent;
      final Directory buildDir = exeDir.parent;
      final Directory releaseDir = Directory(p.join(buildDir.path, 'Release'));
      final String candidate = p.join(releaseDir.path, _canonicalExeName);
      final File debugExe = File(normalized);
      final File releaseExe = File(candidate);
      // A Debug rebuild must not keep registering a stale Release binary for
      // Windows logon. Prefer Release only when it was built at least as
      // recently as the Debug executable; otherwise the stable Debug path is
      // the current build and is refreshed in place by build_and_relaunch.ps1.
      if (releaseExe.existsSync() &&
          releaseExe.lastModifiedSync().compareTo(
                debugExe.lastModifiedSync(),
              ) >=
              0) {
        return candidate;
      }
    }
    return resolved;
  }

  Future<void> _writeShortcut(String shortcutPath, String targetPath) async {
    final String escapedShortcut = shortcutPath.replaceAll("'", "''");
    final String escapedTarget = targetPath.replaceAll("'", "''");
    final String escapedWorkDir = p.dirname(targetPath).replaceAll("'", "''");
    final String script =
        '''
\$ws = New-Object -ComObject WScript.Shell
\$lnk = \$ws.CreateShortcut('$escapedShortcut')
\$lnk.TargetPath = '$escapedTarget'
\$lnk.WorkingDirectory = '$escapedWorkDir'
\$lnk.IconLocation = '$escapedTarget,0'
\$lnk.Description = 'Vintage Pomodoro'
\$lnk.Save()
''';
    // @incident 2026-07-29 ("컴퓨터를 키자 계속 푸른색 터미널이 떠서"): this used to
    // be `Process.run('powershell.exe', [..., '-WindowStyle', 'Hidden', ...])`
    // — [ensureSingleShortcut] runs on EVERY app launch (not just once), so
    // that flashed a console on every single startup, most noticeably right
    // after boot. `-WindowStyle Hidden` only ASKS the OS/terminal host to
    // hide the window (already proven unreliable on this class of machine,
    // see icon_extraction_service.dart's 2026-07-24 incident) — the same
    // `CREATE_NO_WINDOW`-based fix from there is reused here via
    // [runHiddenNoWindow] rather than duplicated.
    final File tmp = File(
      p.join(
        Directory.systemTemp.path,
        'vp_write_shortcut_${DateTime.now().microsecondsSinceEpoch}.ps1',
      ),
    );
    await tmp.writeAsString(script);
    try {
      final String commandLine =
          'powershell.exe -NoProfile -ExecutionPolicy Bypass '
          '-WindowStyle Hidden -File "${tmp.path}"';
      final bool ok = await runHiddenNoWindow(
        commandLine,
        timeout: const Duration(seconds: 8),
      );
      if (!ok) {
        AppLogger.instance.warn(
          'desktop: shortcut-writer process failed or timed out',
        );
      }
    } finally {
      try {
        await tmp.delete();
      } catch (_) {
        /* best-effort cleanup */
      }
    }
  }
}
