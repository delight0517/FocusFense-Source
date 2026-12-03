import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/duration_override_rule.dart';
import 'app_logger.dart';
import 'cloud_account_service.dart';
import 'mac_sync_service.dart';
import 'module_update_guard.dart';
import 'schedule_audit_service.dart';
import 'settings_service.dart';

const Uuid _uuid = Uuid();

/// "시간대별 커스텀 집중/휴식 시간" — recurring weekly windows where the focus/
/// break durations differ from the normal default (설정 tab's 25분/5분
/// sliders). e.g. 저녁엔 더 긴 집중 시간을 쓰고 싶을 때. Same
/// StateNotifier-for-UI + static-direct-read-for-non-widget-callers shape as
/// [NoLockScheduleService].
class DurationOverrideService
    extends StateNotifier<List<DurationOverrideRule>> {
  DurationOverrideService() : super(const <DurationOverrideRule>[]) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    state = await _readRules();
  }

  Future<List<DurationOverrideRule>> _readRules() async {
    final String? raw = await _settings.getString(
      SettingsService.kDurationOverrideRulesJson,
    );
    if (raw == null || raw.isEmpty) return const <DurationOverrideRule>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <DurationOverrideRule>[];
      return decoded
          .map(DurationOverrideRule.fromJson)
          .whereType<DurationOverrideRule>()
          .toList();
    } catch (_) {
      return const <DurationOverrideRule>[];
    }
  }

  Future<void> _save(
    List<DurationOverrideRule> rules, {
    bool notifyDeviceSync = true,
    int? updatedAtMs,
    String sourceLabel = 'local_settings',
  }) async {
    final List<Map<String, Object?>> before = state
        .map((DurationOverrideRule r) => r.toJson())
        .toList();
    final List<Map<String, Object?>> requested = rules
        .map((DurationOverrideRule r) => r.toJson())
        .toList();
    final String source = notifyDeviceSync ? sourceLabel : 'remote_sync';
    await ScheduleAuditService.instance.record(
      action: 'duration_override_save_requested',
      source: source,
      before: before,
      requested: requested,
      outcome: 'pending',
      detail: 'updatedAtMs=$updatedAtMs',
    );
    try {
      state = rules;
      await _settings.setString(
        SettingsService.kDurationOverrideRulesJson,
        jsonEncode(rules.map((DurationOverrideRule r) => r.toJson()).toList()),
      );
      await _settings.setInt(
        SettingsService.kDurationOverrideRulesUpdatedAt,
        updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      );
      // "스케줄은 둘 다 완전히 동기화가 되어야 돼" (2026-07-29 user request) — push this
      // rule set to the other device too, same as ScheduledBreakRuleService.
      // Skipped when this save IS an incoming remote sync (avoid echo-back).
      if (notifyDeviceSync) {
        CloudAccountService.instance.schedulePush();
      }
      await ScheduleAuditService.instance.record(
        action: 'duration_override_save_completed',
        source: source,
        before: before,
        requested: requested,
        outcome: notifyDeviceSync
            ? 'saved_local_cloud_push_queued'
            : 'saved_from_remote_sync',
        detail: notifyDeviceSync
            ? 'local DB saved; cloud push queued'
            : 'local DB saved from remote sync',
      );
    } catch (error) {
      state = await _readRules();
      await ScheduleAuditService.instance.record(
        action: 'duration_override_save_failed',
        source: source,
        before: before,
        requested: requested,
        outcome: 'failed',
        detail: error.toString(),
      );
      rethrow;
    }
  }

  Future<void> addBulk({
    required List<int> days,
    required int startMinute,
    required int endMinute,
    required int focusMin,
    required int breakMin,
    bool replaceExisting = false,
    bool autoStart = false,
    String source = 'settings_editor',
  }) async {
    // Read current persisted rules before a delayed UI/provider write so this
    // addition cannot overwrite a concurrent edit or race initial load.
    final List<DurationOverrideRule> currentRules = await _readRules();
    final List<Map<String, Object?>> before = currentRules
        .map((DurationOverrideRule r) => r.toJson())
        .toList();
    await ScheduleAuditService.instance.record(
      action: 'duration_override_command',
      source: source,
      before: before,
      requested: <String, Object?>{
        'command': 'addBulk',
        'days': days,
        'startMinute': startMinute,
        'endMinute': endMinute,
        'focusMin': focusMin,
        'breakMin': breakMin,
        'replaceExisting': replaceExisting,
        'autoStart': autoStart,
      },
      outcome: 'accepted',
    );
    List<DurationOverrideRule> next = currentRules;
    if (replaceExisting) {
      final Set<int> daySet = days.toSet();
      next = next
          .where(
            (DurationOverrideRule r) =>
                r.day == null || !daySet.contains(r.day),
          )
          .toList();
    }
    next = <DurationOverrideRule>[
      ...next,
      for (final int d in days)
        DurationOverrideRule(
          id: _uuid.v4(),
          day: d,
          startMinute: startMinute,
          endMinute: endMinute,
          focusMin: focusMin,
          breakMin: breakMin,
          autoStart: autoStart,
        ),
    ];
    await _save(next);
  }

  Future<void> removeRule(String id) async {
    final List<Map<String, Object?>> before = state
        .map((DurationOverrideRule r) => r.toJson())
        .toList();
    await ScheduleAuditService.instance.record(
      action: 'duration_override_command',
      source: 'settings_editor',
      before: before,
      requested: <String, Object?>{'command': 'removeRule', 'ruleId': id},
      outcome: 'accepted',
    );
    await _save(state.where((DurationOverrideRule r) => r.id != id).toList());
  }

  /// Applies an AI-proposed whole-set replacement only if no rule changed
  /// between the preview and the user's confirmation.
  Future<void> replaceRulesFromAi({
    required List<DurationOverrideRule> expectedRules,
    required List<DurationOverrideRule> updatedRules,
  }) => ModuleUpdateGuard.instance.runGuarded<void>('ai-schedule-save', () async {
    final List<DurationOverrideRule> current = await _readRules();
    String fingerprint(List<DurationOverrideRule> rules) => jsonEncode(
      rules.map((DurationOverrideRule rule) => rule.toJson()).toList(),
    );
    if (fingerprint(current) != fingerprint(expectedRules)) {
      throw StateError(
        'Schedules changed after the preview. Refresh and review the new list before applying.',
      );
    }
    state = current;
    await _save(updatedRules, sourceLabel: 'ai_chat');
  });

  /// Replaces only the `source: 'remote'` subset with [remoteRules] (the
  /// CALLER must construct these with `source: 'remote'` already set — see
  /// [MacSyncService._applyRemoteDurationOverrideRules]), leaving every
  /// `'local'` rule this device created untouched. Gated by [updatedAtMs]
  /// vs the local marker so a stale remote snapshot can't clobber a newer
  /// local edit. Same shape as [ScheduledBreakRuleService.applyFromSync].
  Future<void> applyFromSync(
    List<DurationOverrideRule> remoteRules, {
    required int updatedAtMs,
  }) async {
    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kDurationOverrideRulesUpdatedAt,
      0,
    );
    if (updatedAtMs <= localUpdatedAt) {
      await ScheduleAuditService.instance.record(
        action: 'duration_override_sync_rejected',
        source: 'remote_sync',
        before: state.map((DurationOverrideRule r) => r.toJson()).toList(),
        requested: <String, Object?>{
          'rules': remoteRules
              .map((DurationOverrideRule r) => r.toJson())
              .toList(),
          'updatedAtMs': updatedAtMs,
        },
        outcome: 'rejected_stale',
        detail: 'localUpdatedAt=$localUpdatedAt',
      );
      return;
    }
    final List<DurationOverrideRule> keep = state
        .where((DurationOverrideRule r) => r.source != 'remote')
        .toList();
    final List<Map<String, Object?>> before = state
        .map((DurationOverrideRule r) => r.toJson())
        .toList();
    await _save(
      <DurationOverrideRule>[...keep, ...remoteRules],
      notifyDeviceSync: false,
      updatedAtMs: updatedAtMs,
    );
    await ScheduleAuditService.instance.record(
      action: 'duration_override_sync_applied',
      source: 'remote_sync',
      before: before,
      requested: <String, Object?>{
        'rules': remoteRules
            .map((DurationOverrideRule r) => r.toJson())
            .toList(),
        'updatedAtMs': updatedAtMs,
      },
      outcome: 'applied',
    );
    AppLogger.instance.info(
      'duration_override: applied ${remoteRules.length} rule(s) from remote sync (updatedAt=$updatedAtMs)',
    );
  }

  /// Static, Riverpod-independent lookup — used by [TimerEngine], which
  /// (like the rest of this app's non-widget services) reads settings
  /// directly. Returns the first rule active at [now] (default: current
  /// wall-clock time), or null if none applies (meaning "use the normal
  /// 일반 모드 default").
  static Future<DurationOverrideRule?> activeRuleAt([DateTime? now]) async {
    final List<DurationOverrideRule> rules = await readRulesStatic();
    return ruleCoveringNow(rules, now ?? DateTime.now());
  }

  /// Static, Riverpod-independent read of every rule — used by
  /// [DurationOverrideAutoStartWatcher], which (unlike [activeRuleAt]) needs
  /// to scan all rules for one whose window is just about to open, not just
  /// whichever one is active right now.
  static Future<List<DurationOverrideRule>> readRulesStatic() async {
    final DurationOverrideService tmp = DurationOverrideService._raw();
    return tmp._readRules();
  }

  DurationOverrideService._raw() : super(const <DurationOverrideRule>[]);
}

/// Same overnight-wrap logic as [slotsCoverNow] in no_lock_schedule_service.
DurationOverrideRule? ruleCoveringNow(
  List<DurationOverrideRule> rules,
  DateTime now,
) {
  final int nowMin = now.hour * 60 + now.minute;
  final int today = now.weekday - 1;
  final int yesterday = (today + 6) % 7;

  for (final DurationOverrideRule r in rules) {
    // r.day == null means "every day" (2026-08-07, day-agnostic rules) —
    // matches today/yesterday same as a concrete day would.
    final bool matchesToday = r.day == null || r.day == today;
    final bool matchesYesterday = r.day == null || r.day == yesterday;
    if (r.startMinute <= r.endMinute) {
      if (matchesToday && nowMin >= r.startMinute && nowMin < r.endMinute) {
        return r;
      }
    } else {
      if (matchesToday && nowMin >= r.startMinute) return r;
      if (matchesYesterday && nowMin < r.endMinute) return r;
    }
  }
  return null;
}

final StateNotifierProvider<DurationOverrideService, List<DurationOverrideRule>>
durationOverrideRulesProvider =
    StateNotifierProvider<DurationOverrideService, List<DurationOverrideRule>>(
      (Ref ref) => DurationOverrideService(),
    );
