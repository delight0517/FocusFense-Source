import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

bool shouldPurgeDiagnosticFile({
  required DateTime modifiedAt,
  required DateTime now,
  int retentionDays = 15,
}) => modifiedAt.isBefore(now.subtract(Duration(days: retentionDays)));

/// Simple singleton logger: writes timestamped lines to an in-memory ring
/// buffer (for the diagnostics tab) and to a daily log file under the app's
/// support directory (`logs/app-YYYY-MM-DD.log`).
///
/// Files roll over at local midnight and anything older than
/// [_kRetentionDays] is deleted on startup — bounded (15 days, not the old
/// single truncated-at-2MB file, and not unbounded either) so a "why did the
/// timer do X" report can always be answered from the log file alone. See
/// @incident 2026-07-23b (auto-timer clobbering a restored focus session)
/// for the motivating case: that took cross-referencing several
/// session-restart boundaries in the log to diagnose.
class AppLogger {
  AppLogger._();
  static final AppLogger instance = AppLogger._();

  // 15-day diagnostics retention requested 2026-10-30.
  static const int _kRetentionDays = 15;

  final List<String> _ring = <String>[];
  Directory? _dir;
  File? _file;
  String? _fileDateKey;
  Future<void>? _initFuture;

  // @incident 2026-07-25 (diagnosing the strict-lock keyboard-block
  // investigation): _append used to open/write/close the file independently
  // on every single call. Under bursty logging (many calls within the same
  // few milliseconds — e.g. mac_sync retrying every second while a timer
  // phase transition also logs several lines back to back), two of those
  // open/write/close cycles could overlap, and one write would silently
  // vanish — no error, no warning, just a missing line. That made several
  // log lines from KeyboardBlockService.install() disappear entirely,
  // which looked exactly like "install() was never called" and sent the
  // investigation down the wrong path before this was found. Serializing
  // every write through one queue (each write awaits the previous one)
  // makes this the same append-only guarantee a single persistent file
  // handle would give, without needing to keep a handle open for the
  // process's whole lifetime.
  Future<void> _writeQueue = Future<void>.value();

  List<String> get recentLines => List<String>.unmodifiable(_ring);

  /// Waits until every log write queued before this call has finished.
  /// Useful when an isolated runtime is being disposed or its support folder
  /// is about to be removed.
  Future<void> flushPendingWrites() => _writeQueue;

  Future<String?> get logFilePath async {
    await _ensureInit();
    return _file?.path;
  }

  Future<Directory?> get logDirectory async {
    await _ensureInit();
    return _dir;
  }

  Future<void> _ensureInit() => _initFuture ??= _init();

  Future<void> _init() async {
    try {
      final Directory base = await getApplicationSupportDirectory();
      final Directory dir = Directory(p.join(base.path, 'logs'));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _dir = dir;
      await _purgeOldFiles();
      await _rollToTodayIfNeeded();
    } catch (e) {
      stderr.writeln('[AppLogger] init failed: $e');
    }
  }

  String _dateKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _rollToTodayIfNeeded() async {
    final Directory? dir = _dir;
    if (dir == null) return;
    final String todayKey = _dateKey(DateTime.now());
    if (_fileDateKey == todayKey && _file != null) return;
    _fileDateKey = todayKey;
    _file = File(p.join(dir.path, 'app-$todayKey.log'));
    if (!await _file!.exists()) {
      await _file!.create();
    }
  }

  Future<void> _purgeOldFiles() async {
    final Directory? dir = _dir;
    if (dir == null) return;
    final DateTime now = DateTime.now();
    try {
      await for (final FileSystemEntity entity in dir.list()) {
        if (entity is! File) continue;
        final String name = p.basename(entity.path);
        if (!name.startsWith('app-') || !name.endsWith('.log')) continue;
        final FileStat stat = await entity.stat();
        if (shouldPurgeDiagnosticFile(
          modifiedAt: stat.modified,
          now: now,
          retentionDays: _kRetentionDays,
        )) {
          await entity.delete();
        }
      }
    } catch (_) {
      /* best-effort */
    }
  }

  String _push(String level, String message) {
    final String ts = DateTime.now().toIso8601String();
    final String line = '[$ts] ${level.padRight(7)} $message';
    _ring.add(line);
    if (_ring.length > 2000) {
      _ring.removeRange(0, _ring.length - 2000);
    }
    // ignore: avoid_print
    print(line);
    unawaited(_append(line));
    return line;
  }

  Future<void> _append(String line) {
    // Chain onto the queue rather than firing an independent
    // open/write/close — see the doc comment on _writeQueue.
    final Future<void> next = _writeQueue.then((_) => _appendNow(line));
    _writeQueue = next.catchError(
      (_) {},
    ); // never let one failed write break the chain
    return next;
  }

  Future<void> _appendNow(String line) async {
    await _ensureInit();
    await _rollToTodayIfNeeded();
    // Purging is cheap (a directory listing) and running it once per rolled
    // day, right after the roll, is enough to keep retention honest across
    // an app instance that stays open for many days.
    final File? f = _file;
    if (f == null) return;
    try {
      await f.writeAsString('$line\n', mode: FileMode.append, flush: false);
    } catch (_) {
      /* best-effort */
    }
  }

  void info(String message) => _push('INFO', message);
  void warn(String message) => _push('WARN', message);
  void error(String message, {Object? error, StackTrace? stack}) {
    final StringBuffer sb = StringBuffer(message);
    if (error != null) sb.write(' | error: $error');
    if (stack != null) sb.write('\n$stack');
    _push('ERROR', sb.toString());
  }

  // "예측 밖의 스캔, 이상한 활동" (2026-08-01 user request) — a distinct
  // channel from ordinary INFO/WARN/ERROR noise, specifically for behavior
  // that's outside the app's normal, expected pattern (a network scan
  // firing far more often than it should, a lock triggering with no
  // legitimate trigger behind it, a crash-loop). Kept in its own ring so a
  // future "뭔가 이상해" investigation (by a person or a future Claude
  // session) doesn't have to grep thousands of routine lines to find the
  // handful that actually matter — see AnomalyGuardService, which is what
  // actually decides when to call this.
  final List<String> _anomalyRing = <String>[];

  List<String> get recentAnomalies => List<String>.unmodifiable(_anomalyRing);

  void anomaly(String message) {
    final String line = _push('ANOMALY', message);
    _anomalyRing.add(line);
    if (_anomalyRing.length > 200) {
      _anomalyRing.removeRange(0, _anomalyRing.length - 200);
    }
  }

  Future<void> openLogFolder() async {
    final Directory? dir = await logDirectory;
    if (dir == null) return;
    try {
      await Process.run('explorer.exe', <String>[dir.path]);
    } catch (e) {
      warn('failed to open log folder: $e');
    }
  }
}
