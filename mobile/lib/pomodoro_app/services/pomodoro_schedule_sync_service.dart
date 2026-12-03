import 'dart:convert';

import '../models/pomodoro_schedule.dart';
import 'settings_service.dart';

/// Local persistence and additive merge for the cross-platform schedule set.
/// The caller owns the authenticated snapshot/CAS; this service never performs
/// network requests or changes the running timer.
class PomodoroScheduleSyncService {
  PomodoroScheduleSyncService._();
  static final PomodoroScheduleSyncService instance =
      PomodoroScheduleSyncService._();

  final SettingsService _settings = SettingsService.instance;

  String _key(String accountScope) =>
      '${SettingsService.kPomodoroSchedulesJson}.${Uri.encodeComponent(accountScope.trim().toLowerCase())}';

  Future<PomodoroScheduleSet> readSet({required String accountScope}) async {
    final String? raw = await _settings.getString(
      _key(accountScope),
    );
    if (raw == null || raw.isEmpty) return const PomodoroScheduleSet();
    try {
      final PomodoroScheduleSet? parsed =
          PomodoroScheduleSet.fromJson(jsonDecode(raw));
      if (parsed == null) {
        throw const FormatException('Unsupported local pomodoro schedule data');
      }
      return parsed;
    } on FormatException {
      rethrow;
    } catch (error) {
      throw FormatException('Malformed local pomodoro schedule data: $error');
    }
  }

  Future<Map<String, Object?>> buildSnapshot({required String accountScope}) async =>
      (await readSet(accountScope: accountScope)).toJson();

  /// Merges only a recognized v1 payload. Missing, null, malformed or future
  /// schema values do not erase local records.
  Future<bool> applyRemote(Object? raw, {required String accountScope}) async {
    if (raw == null) return false;
    final PomodoroScheduleSet? remote = PomodoroScheduleSet.fromJson(raw);
    if (remote == null) {
      throw const FormatException('Unsupported pomodoroSchedules schema');
    }
    final PomodoroScheduleSet before = await readSet(accountScope: accountScope);
    final PomodoroScheduleSet after = PomodoroScheduleSet.merge(before, remote);
    if (jsonEncode(before.toJson()) == jsonEncode(after.toJson())) return false;
    await _persist(after, accountScope: accountScope);
    return true;
  }

  Future<void> initializeIfMissing({required String accountScope}) async {
    final String? raw = await _settings.getString(_key(accountScope));
    if (raw != null && raw.isNotEmpty) return;
    await _persist(const PomodoroScheduleSet(), accountScope: accountScope);
  }

  Future<void> saveLocal(
    PomodoroSchedule schedule, {
    required String accountScope,
  }) async {
    final PomodoroScheduleSet current = await readSet(accountScope: accountScope);
    final List<PomodoroSchedule> next = current.schedules
        .where((PomodoroSchedule item) => item.id != schedule.id)
        .toList()
      ..add(schedule);
    await _persist(PomodoroScheduleSet(
      schedules: List<PomodoroSchedule>.unmodifiable(next),
      conflicts: current.conflicts
          .where((PomodoroScheduleConflict conflict) => conflict.id != schedule.id)
          .toList(growable: false),
    ), accountScope: accountScope);
  }

  Future<void> deleteLocal(
    String id, {
    required String deviceId,
    required String accountScope,
  }) async {
    final PomodoroScheduleSet current = await readSet(accountScope: accountScope);
    final int now = DateTime.now().millisecondsSinceEpoch;
    PomodoroSchedule? existing;
    for (final PomodoroSchedule item in current.schedules) {
      if (item.id == id) {
        existing = item;
        break;
      }
    }
    if (existing == null) return;
    final PomodoroSchedule tombstone = PomodoroSchedule(
      id: existing.id,
      name: existing.name,
      timeZone: existing.timeZone,
      recurrence: existing.recurrence,
      startLocalTime: existing.startLocalTime,
      focusMinutes: existing.focusMinutes,
      breakMinutes: existing.breakMinutes,
      longBreakMinutes: existing.longBreakMinutes,
      enabled: false,
      updatedAt: now,
      updatedByDeviceId: deviceId,
      deletedAt: now,
    );
    await saveLocal(tombstone, accountScope: accountScope);
  }

  Future<void> _persist(
    PomodoroScheduleSet value, {
    required String accountScope,
  }) => _settings.setString(
    _key(accountScope),
    jsonEncode(value.toJson()),
  );
}
