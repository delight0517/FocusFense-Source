import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'app_logger.dart';

/// Owns the single SQLite database file for sessions/tags/settings.
/// Desktop requires the FFI-backed sqflite factory; `databaseFactoryFfi`
/// must be assigned before this (or any DB use) runs — done in main().
class DatabaseService {
  DatabaseService._();
  static final DatabaseService instance = DatabaseService._();

  Database? _db;
  String? _dbPath;

  Database get db {
    final Database? d = _db;
    if (d == null) {
      throw StateError('DatabaseService.init() has not completed yet');
    }
    return d;
  }

  Future<String> get dbFilePath async {
    if (_dbPath != null) return _dbPath!;
    final Directory base = await getApplicationSupportDirectory();
    return p.join(base.path, 'vintage_pomodoro.db');
  }

  Future<int> get dbFileSizeBytes async {
    try {
      final File f = File(await dbFilePath);
      if (!await f.exists()) return 0;
      return await f.length();
    } catch (_) {
      return 0;
    }
  }

  Future<void> init() async {
    final Directory base = await getApplicationSupportDirectory();
    if (!await base.exists()) {
      await base.create(recursive: true);
    }
    _dbPath = p.join(base.path, 'vintage_pomodoro.db');
    AppLogger.instance.info('db: opening $_dbPath');

    _db = await databaseFactoryFfi.openDatabase(
      _dbPath!,
      options: OpenDatabaseOptions(
        version: 6,
        onConfigure: (Database db) async {
          // The Windows watchdog reads the same Pomodoro database from a
          // separate process. Wait briefly for another writer, then use WAL
          // so those snapshots do not block settings/session commits.
          await db.rawQuery('PRAGMA busy_timeout = 2500');
          try {
            await db.rawQuery('PRAGMA journal_mode = WAL');
          } catch (_) {
            // Keep the app usable if a concurrent client temporarily
            // prevents changing journal mode; busy_timeout still applies.
            AppLogger.instance.warn('db: WAL journaling not enabled');
          }
        },
        onCreate: (Database db, int version) async {
          await _createSchema(db);
        },
        onUpgrade: (Database db, int oldVersion, int newVersion) async {
          if (oldVersion < 2) {
            await _createAppUsageSchema(db);
          }
          if (oldVersion < 3) {
            await _createTagCompositionSchema(db);
          }
          if (oldVersion < 4) {
            await _addBlockReasonLabelColumn(db);
          }
          if (oldVersion < 5) {
            await _addAppExePathColumn(db);
          }
          if (oldVersion < 6) {
            await _createScheduleAuditSchema(db);
          }
        },
      ),
    );

    await _integrityCheck();
    await _pruneScheduleAudit();
    await _recoverInterruptedSessions();
  }

  Future<void> _pruneScheduleAudit() async {
    try {
      await _db!.delete(
        'schedule_audit',
        where: 'occurred_at < ?',
        whereArgs: <Object?>[
          DateTime.now().subtract(const Duration(days: 15)).toIso8601String(),
        ],
      );
    } catch (error) {
      AppLogger.instance.warn(
        'schedule_audit: retention cleanup failed: $error',
      );
    }
  }

  Future<void> _createSchema(Database db) async {
    await db.execute('''
      CREATE TABLE sessions (
        id TEXT PRIMARY KEY,
        type TEXT NOT NULL,
        started_at TEXT NOT NULL,
        ended_at TEXT,
        planned_duration_sec INTEGER NOT NULL,
        actual_duration_sec INTEGER NOT NULL DEFAULT 0,
        was_skipped INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'in_progress',
        six_vpn_distraction_sec INTEGER,
        block_reason_label TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE tags (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        last_used_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE session_tags (
        session_id TEXT NOT NULL REFERENCES sessions(id),
        tag_id TEXT NOT NULL REFERENCES tags(id),
        weight_pct REAL NOT NULL DEFAULT 100.0,
        PRIMARY KEY (session_id, tag_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await _createAppUsageSchema(db);
    await _createTagCompositionSchema(db);
    await _createScheduleAuditSchema(db);
  }

  Future<void> _createScheduleAuditSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS schedule_audit (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        occurred_at TEXT NOT NULL,
        action TEXT NOT NULL,
        source TEXT NOT NULL,
        before_json TEXT,
        requested_json TEXT,
        outcome TEXT NOT NULL,
        detail TEXT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_schedule_audit_occurred_at ON schedule_audit(occurred_at)',
    );
  }

  /// v3: dual/split tagging support.
  /// `tag_links` lets one tag be defined as a weighted composition of other
  /// tags (e.g. "노션" = 50% "글쓰기" + 50% "코딩") — resolved by
  /// [SessionRepository.addWeightedTagsToSession] at tagging time, so a
  /// single click auto-splits into its components instead of always landing
  /// on one bucket. `tag_goals` overrides the default 10,000-hour mastery
  /// target per tag with a user-chosen hour goal and/or target date.
  /// `session_tags.weight_pct` (added via ALTER for existing installs) is
  /// what percentage of that session's time counts toward that tag, so one
  /// session can be split across multiple tags summing to 100%.
  Future<void> _createTagCompositionSchema(Database db) async {
    final List<Map<String, Object?>> cols = await db.rawQuery(
      'PRAGMA table_info(session_tags)',
    );
    final bool hasWeight = cols.any(
      (Map<String, Object?> c) => c['name'] == 'weight_pct',
    );
    if (!hasWeight) {
      await db.execute(
        'ALTER TABLE session_tags ADD COLUMN weight_pct REAL NOT NULL DEFAULT 100.0',
      );
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tag_links (
        parent_tag TEXT NOT NULL,
        child_tag TEXT NOT NULL,
        weight_pct REAL NOT NULL,
        PRIMARY KEY (parent_tag, child_tag)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tag_goals (
        tag TEXT PRIMARY KEY,
        target_hours REAL,
        target_date TEXT
      )
    ''');
  }

  /// App-usage foreground-window sampling (see [AppUsageTrackingService]):
  /// `app_usage` is a raw log of ~3-minute samples per session/app, and
  /// `app_tag_rules` is the (auto-guessed or user-edited) app -> genre-tag
  /// mapping used to auto-attach a tag to the running session. Split out
  /// from [_createSchema] so it can also run as a v1 -> v2 migration for
  /// existing installs (see [init]'s onUpgrade).
  Future<void> _createAppUsageSchema(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_usage (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL REFERENCES sessions(id),
        app_exe TEXT NOT NULL,
        sampled_at TEXT NOT NULL,
        seconds INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_tag_rules (
        app_exe TEXT PRIMARY KEY,
        tag TEXT,
        enabled INTEGER NOT NULL DEFAULT 1,
        auto_guessed INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL,
        exe_path TEXT
      )
    ''');
  }

  /// v5: persist each app's full exe path locally (2026-08-04, "대부분의
  /// 앱이 안 보여" — icons). This used to live ONLY in an in-memory map that
  /// was wiped on every restart (deliberately, to avoid persisting a path —
  /// see AppUsageTrackingService's old doc comment), which meant an app
  /// sampled in an earlier run today (e.g. before any of the day's several
  /// rebuild/relaunch cycles) had no way to resolve an icon anymore. A path
  /// is no more sensitive than the app names/tags already stored in this
  /// same local-only DB, and it is still never included in any mac_sync/
  /// icloud_sync payload — this stays strictly local.
  Future<void> _addAppExePathColumn(Database db) async {
    final List<Map<String, Object?>> cols = await db.rawQuery(
      'PRAGMA table_info(app_tag_rules)',
    );
    final bool hasCol = cols.any(
      (Map<String, Object?> c) => c['name'] == 'exe_path',
    );
    if (!hasCol) {
      await db.execute('ALTER TABLE app_tag_rules ADD COLUMN exe_path TEXT');
    }
  }

  /// v4: persist [Session.blockReasonLabel] — see that field's doc for why
  /// (restore couldn't tell a scheduled/labeled lock apart from a casual
  /// break before this, so the restore-time and per-tick sanity ceilings
  /// could disagree on the very same session).
  Future<void> _addBlockReasonLabelColumn(Database db) async {
    final List<Map<String, Object?>> cols = await db.rawQuery(
      'PRAGMA table_info(sessions)',
    );
    final bool hasCol = cols.any(
      (Map<String, Object?> c) => c['name'] == 'block_reason_label',
    );
    if (!hasCol) {
      await db.execute(
        'ALTER TABLE sessions ADD COLUMN block_reason_label TEXT',
      );
    }
  }

  /// Runs `PRAGMA integrity_check` on startup. If the file is corrupt, this
  /// first build has no backup infra (see BLUEPRINT.md TODO / CHANGELOG) —
  /// per the build brief we log a warning and start fresh: rename the
  /// corrupt file aside and recreate an empty schema, rather than risk
  /// operating on a damaged database.
  Future<void> _integrityCheck() async {
    try {
      final List<Map<String, Object?>> rows = await _db!.rawQuery(
        'PRAGMA integrity_check',
      );
      final String result = rows.isNotEmpty
          ? '${rows.first.values.first}'
          : 'unknown';
      if (result != 'ok') {
        AppLogger.instance.warn(
          'db: integrity_check failed: $result — starting fresh (corrupt file renamed aside)',
        );
        await _startFreshAfterCorruption();
      } else {
        AppLogger.instance.info('db: integrity_check ok');
      }
    } catch (e) {
      AppLogger.instance.warn(
        'db: integrity_check error: $e — starting fresh (corrupt file renamed aside)',
      );
      await _startFreshAfterCorruption();
    }
  }

  Future<void> _startFreshAfterCorruption() async {
    try {
      await _db?.close();
      final File corrupt = File(_dbPath!);
      if (await corrupt.exists()) {
        final String backupPath =
            '${_dbPath!}.corrupt_${DateTime.now().millisecondsSinceEpoch}';
        await corrupt.rename(backupPath);
        AppLogger.instance.warn('db: corrupt file moved to $backupPath');
      }
      _db = await databaseFactoryFfi.openDatabase(
        _dbPath!,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (Database db, int version) async {
            await _createSchema(db);
          },
        ),
      );
    } catch (e) {
      AppLogger.instance.error(
        'db: failed to start fresh after corruption',
        error: e,
      );
    }
  }

  /// Crash recovery: any STRAY session left `in_progress` from a previous
  /// run (app was killed / crashed / power loss) gets marked `interrupted`
  /// so it shows honestly in the log instead of vanishing or looking
  /// active forever.
  ///
  /// The single MOST RECENT in-progress session is deliberately left
  /// alone here — that's the one `TimerEngine._restoreRunningSessionIfAny`
  /// picks up right after this and resumes from wall-clock elapsed time
  /// (or auto-completes it if its planned duration already passed while
  /// the app was closed). This method used to mark ALL in-progress
  /// sessions as interrupted unconditionally, which raced with that
  /// restore — every relaunch (e.g. after a rebuild) saw its own
  /// still-running session already flipped to `interrupted` by the time
  /// TimerEngine looked for it, so the timer appeared to reset to idle
  /// instead of resuming.
  // Mirrors TimerEngine's own ceilings — duplicated here (not imported)
  // deliberately: DatabaseService.init() runs before TimerEngine exists,
  // and this check exists specifically so a corrupted/externally-written
  // row never even reaches TimerEngine's restore path in the first place.
  // Keep these three literals in sync with TimerEngine.
  // kMaxScheduledLockDurationSec/kMaxCasualBreakDurationSec/
  // kMaxSaneFocusDurationSec if those ever change.
  static const int _kMaxScheduledLockSec = 7 * 60 * 60;
  static const int _kMaxCasualBreakSec = 60 * 60;
  static const int _kMaxFocusSec = 3 * 60 * 60;

  /// @incident 2026-07-28 (deep-dive on the recurring "00:00 표기" report):
  /// audited every code path that can create a session (mac_sync, icloud
  /// sync, the loopback lock-exception API, scheduled break rules,
  /// duration-override rules) and none of them can currently produce the
  /// exact insane durations (18000s/28800s) seen in the DB — the evidence
  /// points to something writing directly into the SQLite file outside
  /// this app's own code (an external test/fuzz process, going by the
  /// suspicious mac_sync device IDs "adversarial-test-device"/
  /// "test-injector" seen in the log around the same time, though that
  /// specific network path was ruled out as the actual writer). Since the
  /// origin can't be fully closed off from inside the app (any process
  /// with file access can write to a SQLite file — that's not something
  /// application code can prevent), the correct defense is to make sure
  /// NO durably-bad row survives more than a moment inside the app,
  /// regardless of how it got there. TimerEngine._onTick already self-
  /// heals within ~1s of restore, but this check goes one step earlier:
  /// if the "most recent in-progress" row about to be handed to
  /// TimerEngine for restore is already insane, correct/interrupt it
  /// RIGHT HERE, before TimerEngine (and the break-fullscreen UI) ever
  /// sees it at all — closing the brief visual flash the user reported.
  Future<void> _sanitizeMostRecentInProgress(String id) async {
    final List<Map<String, Object?>> rows = await _db!.query(
      'sessions',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final Map<String, Object?> row = rows.first;
    final String type = row['type'] as String? ?? 'break';
    final int plannedSec = (row['planned_duration_sec'] as int?) ?? 0;
    final String? label = row['block_reason_label'] as String?;
    final int ceiling = type == 'focus'
        ? _kMaxFocusSec
        : (label != null ? _kMaxScheduledLockSec : _kMaxCasualBreakSec);
    if (plannedSec > 0 && plannedSec <= ceiling) return;

    final int corrected = plannedSec <= 0 ? 60 : ceiling;
    AppLogger.instance.error(
      'db: pre-restore sanity check caught an insane in-progress session $id '
      '(type=$type, plannedSec=$plannedSec, label=$label, ceiling=$ceiling) — correcting to ${corrected}s '
      'before TimerEngine ever sees it.',
    );
    await _db!.update(
      'sessions',
      <String, Object?>{'planned_duration_sec': corrected},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> _recoverInterruptedSessions() async {
    final List<Map<String, Object?>> latest = await _db!.query(
      'sessions',
      where: "status = 'in_progress'",
      orderBy: 'started_at DESC',
      limit: 1,
    );
    final String? keepId = latest.isEmpty ? null : latest.first['id'] as String;
    if (keepId != null) {
      await _sanitizeMostRecentInProgress(keepId);
    }

    final String now = DateTime.now().toIso8601String();
    final int count = await _db!.update(
      'sessions',
      <String, Object?>{'status': 'interrupted', 'ended_at': now},
      where: keepId == null
          ? "status = 'in_progress'"
          : "status = 'in_progress' AND id != ?",
      whereArgs: keepId == null ? null : <Object?>[keepId],
    );
    if (count > 0) {
      AppLogger.instance.warn(
        'db: recovered $count interrupted session(s) from a previous run',
      );
    }
  }
}
