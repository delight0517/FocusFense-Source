import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_logger.dart';
import 'hidden_process_launcher.dart';

/// Extracts an app's real .ico into a cached PNG so the log/설정 tabs can
/// show "which app you actually used" instead of a generic icon — reuses
/// the OS's own icon-association APIs via a one-line PowerShell call
/// (`System.Drawing.Icon.ExtractAssociatedIcon`) rather than hand-rolling
/// HICON->pixel conversion over Win32 FFI.
/// Each exe is extracted at most once per app-support lifetime (cached to
/// disk), so the PowerShell cost (a few hundred ms) is paid once per app,
/// not per render.
///
/// @incident 2026-07-24 (b then c): `powershell -WindowStyle Hidden` and
/// even the wscript.exe `WScript.Shell.Run(cmd, 0, True)` wrapper BOTH
/// still visibly flash a console on this machine — confirmed live with
/// SetWinEventHook capture (a plain blue `conhost.exe`/`ConsoleWindowClass`
/// window, `visible=True`, for the wscript path). Neither technique is a
/// real fix: they ask the OS to hide the window, but this PC's default
/// terminal-hosting app can override/race that request. The only reliable
/// fix is to never let a console window get created in the first place —
/// spawning directly via `CreateProcessW` with the `CREATE_NO_WINDOW`
/// creation flag does that at the OS process-creation level, before any
/// terminal host (Windows Terminal, conhost, whatever) ever gets involved.
class IconExtractionService {
  IconExtractionService._();
  static final IconExtractionService instance = IconExtractionService._();

  final Map<String, Future<String?>> _inFlight = <String, Future<String?>>{};

  Future<Directory> _cacheDir() async {
    final Directory base = await getApplicationSupportDirectory();
    final Directory dir = Directory(p.join(base.path, 'app_icons'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _cacheKey(String exePath) {
    // Filesystem-safe cache filename derived from the exe name — collisions
    // across different install paths of the "same" app are fine here (same
    // icon either way); this is a display cache, not an identity key.
    final String base = p.basenameWithoutExtension(exePath).toLowerCase();
    return base.replaceAll(RegExp(r'[^a-z0-9_.-]'), '_');
  }

  /// Returns a PNG file path for [exePath]'s icon, extracting+caching it on
  /// first request. Returns null if extraction fails for any reason (not
  /// Windows, PowerShell unavailable, exe path invalid, etc.) — callers
  /// should fall back to a generic icon.
  Future<String?> iconPngPathFor(String exePath) {
    if (!Platform.isWindows) return Future<String?>.value();
    final String key = _cacheKey(exePath);
    return _inFlight.putIfAbsent(key, () => _extract(exePath, key));
  }

  Future<String?> _extract(String exePath, String key) async {
    File? ps1;
    try {
      final Directory dir = await _cacheDir();
      final File out = File(p.join(dir.path, '$key.png'));
      if (await out.exists() && await out.length() > 0) {
        return out.path;
      }
      if (!await File(exePath).exists()) return null;

      final String escapedExe = exePath.replaceAll("'", "''");
      final String escapedOut = out.path.replaceAll("'", "''");
      final String script = "Add-Type -AssemblyName System.Drawing; "
          "\$ico = [System.Drawing.Icon]::ExtractAssociatedIcon('$escapedExe'); "
          "if (\$ico -ne \$null) { \$bmp = \$ico.ToBitmap(); "
          "\$bmp.Save('$escapedOut', [System.Drawing.Imaging.ImageFormat]::Png) }";

      ps1 = File(p.join(dir.path, '_extract_$key.ps1'));
      await ps1.writeAsString(script);

      final String commandLine = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass '
          '-WindowStyle Hidden -File "${ps1.path}"';
      final bool ok = await runHiddenNoWindow(commandLine, timeout: const Duration(seconds: 8));

      if (!ok || !await out.exists()) {
        AppLogger.instance.warn('icon_extraction: failed for $exePath (process did not produce output)');
        return null;
      }
      return out.path;
    } catch (e) {
      AppLogger.instance.warn('icon_extraction: error for $exePath: $e');
      return null;
    } finally {
      try {
        await ps1?.delete();
      } catch (_) {
        /* best-effort cleanup */
      }
    }
  }
}
