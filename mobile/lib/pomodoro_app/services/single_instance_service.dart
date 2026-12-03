import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';

class SingleInstanceService {
  SingleInstanceService._();
  static final SingleInstanceService instance = SingleInstanceService._();

  RandomAccessFile? _lockFile;
  Timer? _showRequestWatcher;
  String? _lockDirPath;

  static const String _kShowRequestFileName = 'show_request';

  Future<Directory> _lockDir() async {
    final Directory base = await getApplicationSupportDirectory();
    final Directory lockDir = Directory(p.join(base.path, 'locks'));
    if (!await lockDir.exists()) {
      await lockDir.create(recursive: true);
    }
    _lockDirPath = lockDir.path;
    return lockDir;
  }

  Future<bool> acquire({String windowTitle = 'FocusFence'}) async {
    try {
      final Directory lockDir = await _lockDir();
      final File file = File(p.join(lockDir.path, 'single_instance.lock'));
      _lockFile = await file.open(mode: FileMode.append);
      try {
        await _lockFile!.lock(FileLock.exclusive);
        AppLogger.instance.info('single-instance: lock acquired');
        return true;
      } catch (e) {
        AppLogger.instance.warn(
          'single-instance: lock busy, another instance is already running: $e',
        );
        // @incident 2026-07-22: double-clicking the desktop shortcut while a
        // (hidden, idle-auto-hidden) instance was already running appeared to
        // "do nothing". FindWindow by title alone is fragile (the window
        // title was never explicitly set, and a hidden window can't always be
        // found/foregrounded reliably), so we ALSO drop a show_request file
        // that the running instance polls every 2s — belt and suspenders.
        // Either path makes the existing window reappear.
        try {
          await File(
            p.join(lockDir.path, _kShowRequestFileName),
          ).writeAsString('${DateTime.now().toIso8601String()}\n');
          AppLogger.instance.info(
            'single-instance: wrote show_request for running instance',
          );
        } catch (e2) {
          AppLogger.instance.warn(
            'single-instance: could not write show_request: $e2',
          );
        }
        _bringExistingWindowToFront(windowTitle);
        await _lockFile?.close();
        _lockFile = null;
        return false;
      }
    } catch (e) {
      AppLogger.instance.warn('single-instance: acquire failed: $e');
      return true;
    }
  }

  /// Called by the OWNING instance after startup: polls for show_request
  /// files dropped by later launch attempts (desktop shortcut, autostart
  /// double-fire, etc.) and invokes [onShowRequested] so the app can
  /// re-show its (possibly hidden) window.
  void startShowRequestWatcher(void Function() onShowRequested) {
    _showRequestWatcher?.cancel();
    _showRequestWatcher = Timer.periodic(const Duration(seconds: 2), (_) {
      final String? dir = _lockDirPath;
      if (dir == null) return;
      final File f = File(p.join(dir, _kShowRequestFileName));
      try {
        if (f.existsSync()) {
          f.deleteSync();
          AppLogger.instance.info(
            'single-instance: show_request received — re-showing window',
          );
          onShowRequested();
        }
      } catch (e) {
        AppLogger.instance.warn(
          'single-instance: show_request watch failed: $e',
        );
      }
    });
  }

  Future<void> release() async {
    _showRequestWatcher?.cancel();
    _showRequestWatcher = null;
    try {
      await _lockFile?.unlock();
    } catch (_) {
      /* best-effort */
    }
    try {
      await _lockFile?.close();
    } catch (_) {
      /* best-effort */
    }
    _lockFile = null;
  }

  void _bringExistingWindowToFront(String windowTitle) {
    try {
      final int hwnd = FindWindow(nullptr, TEXT(windowTitle));
      if (hwnd == 0) {
        AppLogger.instance.warn(
          'single-instance: could not find existing window to focus',
        );
        return;
      }
      ShowWindow(hwnd, SW_RESTORE);
      SetForegroundWindow(hwnd);
      BringWindowToTop(hwnd);
      AppLogger.instance.info('single-instance: focused existing window');
    } catch (e) {
      AppLogger.instance.warn(
        'single-instance: focus existing window failed: $e',
      );
    }
  }
}
