import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../models/session.dart';
import 'app_logger.dart';
import 'app_tag_heuristics.dart';
import 'database_service.dart';
import 'module_update_guard.dart';

const Uuid _uuid = Uuid();

/// "한 앱에 여러 태그를 붙일 수 있게 해줘" (2026-08-04 user request) —
/// `app_tag_rules.tag`는 스키마 변경 없이 쉼표로 구분한 여러 태그를 담을 수 있게
/// 재해석됨(이 저장소 전반에 이미 있는 CSV 리스트 관례와 동일 — 예:
/// `CallExemptionService`의 통화 앱 목록). 단일 태그였던 기존 값도 그대로
/// 호환(쉼표 하나만 있는 CSV일 뿐).
List<String> parseAppTagsCsv(String? raw) => (raw ?? '')
    .split(',')
    .map((String s) => s.trim())
    .where((String s) => s.isNotEmpty)
    .toList();

String joinAppTagsCsv(List<String> tags) => tags.join(',');

/// CRUD + aggregate-query layer over the `sessions`/`tags`/`session_tags`
/// tables. Kept free of Riverpod so it can be unit-tested / used from
/// background services (e.g. the periodic 3s persistence tick) directly.
class SessionRepository {
  SessionRepository._();
  static final SessionRepository instance = SessionRepository._();

  Database get _db => DatabaseService.instance.db;

  Future<T> _guardWrite<T>(Future<T> Function() write) =>
      ModuleUpdateGuard.instance.runGuarded<T>('database-write', write);

  Future<Session> createSession({
    required SessionType type,
    required DateTime startedAt,
    required int plannedDurationSec,
    String? blockReasonLabel,
  }) async {
    final Session s = Session(
      id: _uuid.v4(),
      type: type,
      startedAt: startedAt,
      plannedDurationSec: plannedDurationSec,
      status: SessionStatus.inProgress,
      blockReasonLabel: blockReasonLabel,
    );
    return _guardWrite<Session>(() async {
      await _db.insert('sessions', s.toDbMap());
      return s;
    });
  }

  /// Crash-safe periodic write: called every ~3s while a session runs.
  Future<void> updateProgress(
    String sessionId, {
    required int actualDurationSec,
    int? sixVpnDistractionSec,
  }) async {
    await _guardWrite<void>(() async {
      final Map<String, Object?> values = <String, Object?>{
        'actual_duration_sec': actualDurationSec,
      };
      if (sixVpnDistractionSec != null) {
        values['six_vpn_distraction_sec'] = sixVpnDistractionSec;
      }
      await _db.update(
        'sessions',
        values,
        where: 'id = ?',
        whereArgs: <Object?>[sessionId],
      );
    });
  }

  /// Live mid-session duration change (StudyModeService's app-detected
  /// extension, or a manual user overwrite) — separate from
  /// [updateProgress] because `planned_duration_sec` is the TOTAL length,
  /// not the elapsed-so-far progress. Restore-after-crash reads this same
  /// column, so persisting it immediately means an extension survives an
  /// app restart instead of silently reverting to the original length.
  Future<void> updatePlannedDuration(
    String sessionId,
    int plannedDurationSec,
  ) async {
    await _guardWrite<void>(() async {
      await _db.update(
        'sessions',
        <String, Object?>{'planned_duration_sec': plannedDurationSec},
        where: 'id = ?',
        whereArgs: <Object?>[sessionId],
      );
    });
  }

  Future<void> updateStartedAt(String sessionId, DateTime startedAt) async {
    await _guardWrite<void>(() async {
      await _db.update(
        'sessions',
        <String, Object?>{'started_at': startedAt.toIso8601String()},
        where: 'id = ?',
        whereArgs: <Object?>[sessionId],
      );
    });
  }

  Future<void> finishSession(
    String sessionId, {
    required SessionStatus status,
    required int actualDurationSec,
    bool wasSkipped = false,
  }) async {
    await _guardWrite<void>(() async {
      await _db.update(
        'sessions',
        <String, Object?>{
          'status': status.dbValue,
          'ended_at': DateTime.now().toIso8601String(),
          'actual_duration_sec': actualDurationSec,
          'was_skipped': wasSkipped ? 1 : 0,
        },
        where: 'id = ?',
        whereArgs: <Object?>[sessionId],
      );
    });
  }

  Future<List<Session>> sessionsForDay(DateTime day) async {
    final DateTime start = DateTime(day.year, day.month, day.day);
    final DateTime end = start.add(const Duration(days: 1));
    final List<Map<String, Object?>> rows = await _db.query(
      'sessions',
      where: 'started_at >= ? AND started_at < ?',
      whereArgs: <Object?>[start.toIso8601String(), end.toIso8601String()],
      orderBy: 'started_at DESC',
    );
    return _attachTags(rows);
  }

  Future<List<Session>> recentSessions({int limit = 200}) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'sessions',
      orderBy: 'started_at DESC',
      limit: limit,
    );
    return _attachTags(rows);
  }

  Future<Session?> latestInProgressSession() async {
    final List<Map<String, Object?>> rows = await _db.query(
      'sessions',
      where: "status = 'in_progress'",
      orderBy: 'started_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final List<Session> withTags = await _attachTags(rows);
    return withTags.first;
  }

  Future<List<Session>> _attachTags(List<Map<String, Object?>> rows) async {
    final List<Session> out = <Session>[];
    for (final Map<String, Object?> r in rows) {
      final List<Map<String, Object?>> tagRows = await _db.rawQuery(
        '''
        SELECT t.name AS name, st.weight_pct AS weight_pct FROM tags t
        INNER JOIN session_tags st ON st.tag_id = t.id
        WHERE st.session_id = ?
        ORDER BY t.last_used_at DESC
      ''',
        <Object?>[r['id']],
      );
      out.add(
        Session.fromDbMap(
          r,
          tags: tagRows
              .map((Map<String, Object?> e) => e['name'] as String)
              .toList(),
          tagWeights: <String, double>{
            for (final Map<String, Object?> e in tagRows)
              e['name'] as String: (e['weight_pct'] as num).toDouble(),
          },
        ),
      );
    }
    return out;
  }

  // ---- Tags ----

  Future<List<String>> allTags() async {
    final List<Map<String, Object?>> rows = await _db.query(
      'tags',
      orderBy: 'last_used_at DESC',
    );
    return rows.map((Map<String, Object?> e) => e['name'] as String).toList();
  }

  Future<String> _ensureTagId(String name) async {
    final String now = DateTime.now().toIso8601String();
    final List<Map<String, Object?>> existing = await _db.query(
      'tags',
      where: 'name = ?',
      whereArgs: <Object?>[name],
    );
    if (existing.isEmpty) {
      final String tagId = _uuid.v4();
      await _db.insert('tags', <String, Object?>{
        'id': tagId,
        'name': name,
        'last_used_at': now,
      });
      return tagId;
    }
    final String tagId = existing.first['id'] as String;
    await _db.update(
      'tags',
      <String, Object?>{'last_used_at': now},
      where: 'id = ?',
      whereArgs: <Object?>[tagId],
    );
    return tagId;
  }

  Future<void> addTagToSession(
    String sessionId,
    String tagName, {
    double weightPct = 100.0,
  }) async {
    final String name = tagName.trim();
    if (name.isEmpty) return;
    await _guardWrite<void>(() async {
      final String tagId = await _ensureTagId(name);
      await _db.insert('session_tags', <String, Object?>{
        'session_id': sessionId,
        'tag_id': tagId,
        'weight_pct': weightPct,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      AppLogger.instance.info(
        'tag "$name" ($weightPct%) attached to session $sessionId',
      );
    });
  }

  /// Attaches multiple tags to one session with an explicit percentage
  /// split (e.g. {"글쓰기": 50, "코딩": 50}) — the dual/multi-tag entry
  /// point used by the tag picker and manual log-tab editing. Any tag in
  /// [tagWeights] that has a composition defined via [setTagLinks] (e.g.
  /// "노션" -> 50% "글쓰기" + 50% "코딩") is expanded into its component tags
  /// instead of being stored as-is, so a single pick auto-splits. Weights
  /// from multiple sources landing on the same resolved tag are summed.
  Future<void> addWeightedTagsToSession(
    String sessionId,
    Map<String, double> tagWeights,
  ) async {
    await _guardWrite<void>(() async {
      final Map<String, double> resolved = <String, double>{};
      for (final MapEntry<String, double> e in tagWeights.entries) {
        final String name = e.key.trim();
        if (name.isEmpty || e.value <= 0) continue;
        final Map<String, double> links = await getTagLinks(name);
        if (links.isEmpty) {
          resolved[name] = (resolved[name] ?? 0) + e.value;
        } else {
          for (final MapEntry<String, double> child in links.entries) {
            resolved[child.key] =
                (resolved[child.key] ?? 0) + (e.value * child.value / 100.0);
          }
        }
      }
      for (final MapEntry<String, double> e in resolved.entries) {
        await addTagToSession(sessionId, e.key, weightPct: e.value);
      }
    });
  }

  Future<void> removeTagFromSession(String sessionId, String tagName) async {
    await _guardWrite<void>(() async {
      final List<Map<String, Object?>> existing = await _db.query(
        'tags',
        where: 'name = ?',
        whereArgs: <Object?>[tagName],
      );
      if (existing.isEmpty) return;
      final String tagId = existing.first['id'] as String;
      await _db.delete(
        'session_tags',
        where: 'session_id = ? AND tag_id = ?',
        whereArgs: <Object?>[sessionId, tagId],
      );
    });
  }

  // ---- Tag composition (dual/split tags) ----

  /// Child tags a [parentTag] auto-expands into, as tag name -> percentage
  /// (e.g. "노션" -> {"글쓰기": 50, "코딩": 50}). Empty if [parentTag] has no
  /// composition defined, meaning it's tagged as itself.
  Future<Map<String, double>> getTagLinks(String parentTag) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'tag_links',
      where: 'parent_tag = ?',
      whereArgs: <Object?>[parentTag],
    );
    return <String, double>{
      for (final Map<String, Object?> r in rows)
        r['child_tag'] as String: (r['weight_pct'] as num).toDouble(),
    };
  }

  /// Replaces [parentTag]'s composition entirely with [children] (tag name
  /// -> percentage). Pass an empty map to clear the composition so the tag
  /// goes back to being tagged as itself.
  Future<void> setTagLinks(
    String parentTag,
    Map<String, double> children,
  ) async {
    await _guardWrite<void>(() async {
      await _db.delete(
        'tag_links',
        where: 'parent_tag = ?',
        whereArgs: <Object?>[parentTag],
      );
      for (final MapEntry<String, double> e in children.entries) {
        await _db.insert('tag_links', <String, Object?>{
          'parent_tag': parentTag,
          'child_tag': e.key,
          'weight_pct': e.value,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  /// All tags that currently have a composition defined, for showing a
  /// "연결됨" indicator in the tag picker.
  Future<Set<String>> tagsWithLinks() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT DISTINCT parent_tag FROM tag_links',
    );
    return rows
        .map((Map<String, Object?> r) => r['parent_tag'] as String)
        .toSet();
  }

  // ---- Per-tag goals (defaults to the 10,000-hour rule) ----

  /// {targetHours: double?, targetDate: DateTime?} — both null means "use
  /// the default 10,000-hour goal with no fixed deadline".
  Future<Map<String, Object?>> getTagGoal(String tag) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'tag_goals',
      where: 'tag = ?',
      whereArgs: <Object?>[tag],
    );
    if (rows.isEmpty)
      return <String, Object?>{'targetHours': null, 'targetDate': null};
    final Map<String, Object?> r = rows.first;
    return <String, Object?>{
      'targetHours': (r['target_hours'] as num?)?.toDouble(),
      'targetDate': r['target_date'] == null
          ? null
          : DateTime.parse(r['target_date'] as String),
    };
  }

  Future<void> setTagGoal(
    String tag, {
    double? targetHours,
    DateTime? targetDate,
  }) async {
    await _guardWrite<void>(() async {
      await _db.insert('tag_goals', <String, Object?>{
        'tag': tag,
        'target_hours': targetHours,
        'target_date': targetDate?.toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// Every tag's goal, keyed by tag name — feeds the Mac/Wi-Fi sync snapshot
  /// (see [MacSyncService]) so goals set on Windows aren't stuck local-only.
  /// Only tags with a row in `tag_goals` (i.e. non-default) are included.
  Future<Map<String, Map<String, Object?>>> allTagGoals() async {
    final List<Map<String, Object?>> rows = await _db.query('tag_goals');
    return <String, Map<String, Object?>>{
      for (final Map<String, Object?> r in rows)
        r['tag'] as String: <String, Object?>{
          'targetHours': (r['target_hours'] as num?)?.toDouble(),
          'targetDate': r['target_date'] as String?,
        },
    };
  }

  /// Every tag composition, keyed by parent tag name -> {child: pct} —
  /// same sync purpose as [allTagGoals].
  Future<Map<String, Map<String, double>>> allTagLinks() async {
    final List<Map<String, Object?>> rows = await _db.query('tag_links');
    final Map<String, Map<String, double>> out =
        <String, Map<String, double>>{};
    for (final Map<String, Object?> r in rows) {
      final String parent = r['parent_tag'] as String;
      out.putIfAbsent(parent, () => <String, double>{})[r['child_tag']
          as String] = (r['weight_pct'] as num)
          .toDouble();
    }
    return out;
  }

  // ---- Stats aggregates ----

  Future<int> totalFocusSecondsSince(DateTime since) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(actual_duration_sec), 0) AS total
      FROM sessions
      WHERE type = 'focus' AND status IN ('completed', 'interrupted') AND started_at >= ?
    ''',
      <Object?>[since.toIso8601String()],
    );
    return (rows.first['total'] as num).toInt();
  }

  Future<Map<DateTime, int>> dailyFocusSecondsForRange(
    DateTime start,
    DateTime end,
  ) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT started_at, actual_duration_sec FROM sessions
      WHERE type = 'focus' AND status IN ('completed', 'interrupted')
        AND started_at >= ? AND started_at < ?
    ''',
      <Object?>[start.toIso8601String(), end.toIso8601String()],
    );
    final Map<DateTime, int> out = <DateTime, int>{};
    for (final Map<String, Object?> r in rows) {
      final DateTime dt = DateTime.parse(r['started_at'] as String);
      final DateTime day = DateTime(dt.year, dt.month, dt.day);
      out[day] = (out[day] ?? 0) + (r['actual_duration_sec'] as int);
    }
    return out;
  }

  Future<int> totalFocusSecondsAllTime() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT COALESCE(SUM(actual_duration_sec), 0) AS total
      FROM sessions
      WHERE type = 'focus' AND status IN ('completed', 'interrupted')
    ''');
    return (rows.first['total'] as num).toInt();
  }

  /// Start of the very first focus session ever recorded, or null if none.
  /// Used to compute an all-time daily average pace.
  Future<DateTime?> firstFocusSessionDate() async {
    final List<Map<String, Object?>> rows = await _db.query(
      'sessions',
      columns: <String>['started_at'],
      where: "type = 'focus' AND status IN ('completed', 'interrupted')",
      orderBy: 'started_at ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DateTime.parse(rows.first['started_at'] as String);
  }

  /// Start of the very first focus session recorded under [tag], or null —
  /// same idea as [firstFocusSessionDate] but scoped per tag, so each tag's
  /// own 10,000-hour pace is measured from when that specific skill was
  /// first practiced, not from the account's overall first session.
  Future<DateTime?> firstFocusSessionDateForTag(String tag) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT s.started_at AS started_at
      FROM sessions s
      INNER JOIN session_tags st ON st.session_id = s.id
      INNER JOIN tags t ON t.id = st.tag_id
      WHERE s.type = 'focus' AND s.status IN ('completed','interrupted') AND t.name = ?
      ORDER BY s.started_at ASC
      LIMIT 1
    ''',
      <Object?>[tag],
    );
    if (rows.isEmpty) return null;
    return DateTime.parse(rows.first['started_at'] as String);
  }

  /// Focus seconds accumulated under one specific [tag] since [since] —
  /// backs the daily-goal feature: only sessions actually tagged with the
  /// goal's tag count toward it, so time spent on other tags/untagged work
  /// never silently pads the goal.
  /// Weighted by `session_tags.weight_pct` — a session split 50/50 between
  /// two tags contributes half its duration to each, not its full duration
  /// to both.
  Future<int> tagFocusSecondsSince(String tag, DateTime since) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(s.actual_duration_sec * st.weight_pct / 100.0), 0) AS total
      FROM sessions s
      INNER JOIN session_tags st ON st.session_id = s.id
      INNER JOIN tags t ON t.id = st.tag_id
      WHERE s.type = 'focus' AND s.status IN ('completed','interrupted')
        AND s.started_at >= ? AND t.name = ?
    ''',
      <Object?>[since.toIso8601String(), tag],
    );
    return (rows.first['total'] as num).round();
  }

  Future<Map<String, int>> tagTotalsSince(DateTime since) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT t.name AS name, COALESCE(SUM(s.actual_duration_sec * st.weight_pct / 100.0), 0) AS total
      FROM sessions s
      INNER JOIN session_tags st ON st.session_id = s.id
      INNER JOIN tags t ON t.id = st.tag_id
      WHERE s.type = 'focus' AND s.status IN ('completed','interrupted') AND s.started_at >= ?
      GROUP BY t.name
      ORDER BY total DESC
    ''',
      <Object?>[since.toIso8601String()],
    );
    return <String, int>{
      for (final Map<String, Object?> r in rows)
        r['name'] as String: (r['total'] as num).round(),
    };
  }

  // ---- App usage sampling + auto-tag rules ----

  /// Logs one ~3-minute foreground-app sample against [sessionId]. Purely
  /// additive/log-style — never mutates existing rows.
  Future<void> recordAppUsage({
    required String sessionId,
    required String appExe,
    required int seconds,
  }) async {
    await _guardWrite<void>(() async {
      await _db.insert('app_usage', <String, Object?>{
        'id': _uuid.v4(),
        'session_id': sessionId,
        'app_exe': appExe,
        'sampled_at': DateTime.now().toIso8601String(),
        'seconds': seconds,
      });
    });
  }

  Future<Map<String, Object?>?> getAppTagRule(String appExe) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'app_tag_rules',
      where: 'app_exe = ?',
      whereArgs: <Object?>[appExe],
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Called on every foreground-app sample. If [appExe] has never been seen
  /// before, seeds an `app_tag_rules` row from [guessTagForApp] (or a null
  /// tag if unknown) so it shows up in 설정 for the user to review. If an
  /// enabled rule with a tag exists, attaches that tag to [sessionId] —
  /// this is what makes "많이 쓴 앱 -> 자동 태그" actually stick to the session.
  /// A disabled rule (user turned off auto-tagging for that app) is a no-op.
  Future<void> autoTagFromApp({
    required String sessionId,
    required String appExe,
  }) async {
    await _guardWrite<void>(() async {
      Map<String, Object?>? rule = await getAppTagRule(appExe);
      if (rule == null) {
        final String? guess = guessTagForApp(appExe);
        await setAppTagRule(
          appExe: appExe,
          tag: guess,
          enabled: true,
          autoGuessed: true,
        );
        rule = await getAppTagRule(appExe);
      }
      if (rule == null) return;
      final bool enabled = (rule['enabled'] as int) == 1;
      final List<String> tags = parseAppTagsCsv(rule['tag'] as String?);
      if (!enabled || tags.isEmpty) return;
      final double weightEach = 100.0 / tags.length;
      for (final String tag in tags) {
        await addTagToSession(sessionId, tag, weightPct: weightEach);
      }
    });
  }

  /// Creates/overwrites the app -> tag mapping. Used both by the automatic
  /// first-seen guess and by the user editing it in 설정. Passing `tag: null`
  /// keeps the app tracked (still logged in `app_usage`) but not auto-tagged.
  Future<void> setAppTagRule({
    required String appExe,
    String? tag,
    required bool enabled,
    bool autoGuessed = false,
  }) async {
    await _guardWrite<void>(() async {
      await _db.insert('app_tag_rules', <String, Object?>{
        'app_exe': appExe,
        'tag': (tag == null || tag.trim().isEmpty) ? null : tag.trim(),
        'enabled': enabled ? 1 : 0,
        'auto_guessed': autoGuessed ? 1 : 0,
        'updated_at': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// One-shot correction for a heuristic guess that changed after it may
  /// have already auto-created a rule (e.g. `claude.exe` moved from "코딩"
  /// to "AI 앱 개발", 2026-07-23 user request). Only touches the row if it's
  /// still exactly [oldGuess] AND still marked `auto_guessed` — a value the
  /// user has since edited by hand is never overwritten. Safe to call every
  /// startup; a no-op once corrected or if the app was never seen.
  Future<void> reapplyAppTagGuessIfUnedited({
    required String appExe,
    required String oldGuess,
    required String newGuess,
  }) async {
    final Map<String, Object?>? rule = await getAppTagRule(appExe);
    if (rule == null) return;
    final bool autoGuessed = (rule['auto_guessed'] as int) == 1;
    final String? tag = rule['tag'] as String?;
    if (!autoGuessed || tag != oldGuess) return;
    await setAppTagRule(
      appExe: appExe,
      tag: newGuess,
      enabled: (rule['enabled'] as int) == 1,
      autoGuessed: true,
    );
    AppLogger.instance.info(
      'app_tag_rules: corrected guess for $appExe: "$oldGuess" -> "$newGuess"',
    );
  }

  /// "특정 앱의 액션 지정 해제" — forgets the mapping entirely (not just
  /// disables it), so the app is re-guessed from scratch next time it's seen.
  Future<void> removeAppTagRule(String appExe) async {
    await _guardWrite<void>(() async {
      await _db.delete(
        'app_tag_rules',
        where: 'app_exe = ?',
        whereArgs: <Object?>[appExe],
      );
    });
  }

  Future<List<Map<String, Object?>>> allAppTagRules() async {
    return _db.query('app_tag_rules', orderBy: 'updated_at DESC');
  }

  /// Persists [exePath] against [appExe] for icon lookup across restarts —
  /// see database_service.dart's v5 migration doc. The row must already
  /// exist (created by [autoTagFromApp] on first sight of the app), so this
  /// is a plain column update, never an insert — never clobbers `tag`/
  /// `enabled` the way a full replace-insert would.
  Future<void> updateAppExePath(String appExe, String exePath) async {
    await _guardWrite<void>(() async {
      await _db.update(
        'app_tag_rules',
        <String, Object?>{'exe_path': exePath},
        where: 'app_exe = ?',
        whereArgs: <Object?>[appExe],
      );
    });
  }

  Future<String?> getAppExePath(String appExe) async {
    final Map<String, Object?>? rule = await getAppTagRule(appExe);
    return rule?['exe_path'] as String?;
  }

  /// Per-app accumulated seconds across all logged samples — shown next to
  /// each rule in 설정 so the user can see which apps actually drove a guess.
  Future<Map<String, int>> appUsageTotals() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT app_exe, COALESCE(SUM(seconds), 0) AS total
      FROM app_usage
      GROUP BY app_exe
      ORDER BY total DESC
    ''');
    return <String, int>{
      for (final Map<String, Object?> r in rows)
        r['app_exe'] as String: (r['total'] as num).toInt(),
    };
  }

  /// Same as [appUsageTotals] but scoped to samples logged since [since] —
  /// backs the 로그 tab's "오늘 많이 쓴 앱" strip.
  Future<Map<String, int>> appUsageTotalsSince(DateTime since) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT app_exe, COALESCE(SUM(seconds), 0) AS total
      FROM app_usage
      WHERE sampled_at >= ?
      GROUP BY app_exe
      ORDER BY total DESC
    ''',
      <Object?>[since.toIso8601String()],
    );
    return <String, int>{
      for (final Map<String, Object?> r in rows)
        r['app_exe'] as String: (r['total'] as num).toInt(),
    };
  }

  // ---- Settings key/value ----

  Future<String?> getSetting(String key) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'settings',
      where: 'key = ?',
      whereArgs: <Object?>[key],
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String;
  }

  Future<void> setSetting(String key, String value) async {
    await _guardWrite<void>(() async {
      await _db.insert('settings', <String, Object?>{
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }
}
