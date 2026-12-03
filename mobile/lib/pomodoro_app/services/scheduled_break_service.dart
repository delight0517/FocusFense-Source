import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/scheduled_break_rule.dart';
import '../models/scheduled_break_exception_policy.dart';
import 'app_logger.dart';
import 'cloud_account_service.dart';
import 'mac_sync_service.dart';
import 'notification_service.dart';
import 'scheduled_break_warning_policy.dart';
import 'settings_service.dart';
import 'six_vpn_bridge_service.dart';
import 'scheduled_lock_controller.dart';

const Uuid _uuid = Uuid();

/// CRUD storage for "정기 쉬는 시간" rules — mirrors [NoLockScheduleService]'s
/// shape (StateNotifier for UI reactivity + a settings-JSON-backed list).
/// The actual "is it time to fire a break right now" polling lives in
/// [ScheduledBreakWatcher] below, kept separate since that's a plain
/// Riverpod-independent singleton (like [AutoTimerService]/
/// [FocusIdleGuardService]) driven straight from main.dart.
class ScheduledBreakRuleService
    extends StateNotifier<List<ScheduledBreakRule>> {
  ScheduledBreakRuleService() : super(const <ScheduledBreakRule>[]) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;
  Timer? _sixVpnSyncTimer;

  /// Periodically pulls "컴퓨터 사용 금지" rules 6VPN created via chat (see
  /// [syncFromSixVpn]) — piggybacks the same 30s cadence
  /// SixVpnBridgeService's own connection probe uses. No-ops per-tick if
  /// 6VPN isn't connected (fetchComputerBlockSchedule returns null).
  void startPeriodicSixVpnSync() {
    _sixVpnSyncTimer?.cancel();
    unawaited(syncFromSixVpn());
    _sixVpnSyncTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(syncFromSixVpn()),
    );
  }

  @override
  void dispose() {
    _sixVpnSyncTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    state = await readRules();
  }

  Future<List<ScheduledBreakRule>> readRules() async {
    final String? raw = await _settings.getString(
      SettingsService.kScheduledBreakRulesJson,
    );
    if (raw == null || raw.isEmpty) return const <ScheduledBreakRule>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <ScheduledBreakRule>[];
      return decoded
          .map(ScheduledBreakRule.fromJson)
          .whereType<ScheduledBreakRule>()
          .toList();
    } catch (_) {
      return const <ScheduledBreakRule>[];
    }
  }

  Future<void> _save(
    List<ScheduledBreakRule> rules, {
    bool pushToSixVpn = true,
    bool notifyDeviceSync = true,
    int? updatedAtMs,
  }) async {
    state = rules;
    await _settings.setString(
      SettingsService.kScheduledBreakRulesJson,
      jsonEncode(rules.map((ScheduledBreakRule r) => r.toJson()).toList()),
    );
    await _settings.setInt(
      SettingsService.kScheduledBreakRulesUpdatedAt,
      updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
    if (pushToSixVpn) {
      final List<ScheduledBreakRule> synced = rules
          .where(
            (ScheduledBreakRule r) => r.source == 'local' && r.syncToSixVpn,
          )
          .toList();
      unawaited(SixVpnBridgeService.instance.pushComputerBlockSchedule(synced));
    }
    // "스케줄은 둘 다 완전히 동기화가 되어야 돼" (2026-07-29 user request) — push this
    // rule set to the other device (Wi-Fi + cloud folder) too, same as any
    // other local state change. Skipped when this save IS an incoming
    // remote sync (avoids echoing straight back).
    if (notifyDeviceSync) {
      CloudAccountService.instance.schedulePush();
    }
  }

  /// Replaces only the `source: 'remote'` subset with [remoteRules] (the
  /// CALLER is responsible for constructing these with `source: 'remote'`
  /// already set — see [MacSyncService._applyRemoteScheduledBreakRules]),
  /// leaving every `'local'`/`'sixvpn'` rule this device created untouched
  /// — same selective-merge shape as [syncFromSixVpn]. Gated by
  /// [updatedAtMs] vs the local marker so an older/stale remote snapshot
  /// can never clobber a newer local edit.
  Future<void> applyFromSync(
    List<ScheduledBreakRule> remoteRules, {
    required int updatedAtMs,
  }) async {
    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kScheduledBreakRulesUpdatedAt,
      0,
    );
    if (updatedAtMs <= localUpdatedAt) return;
    final List<ScheduledBreakRule> merged = mergeScheduledBreakRulesForSync(
      current: state,
      incomingRemote: remoteRules,
    );
    await _save(
      merged,
      pushToSixVpn: false,
      notifyDeviceSync: false,
      updatedAtMs: updatedAtMs,
    );
    AppLogger.instance.info(
      'scheduled_break: applied ${remoteRules.length} rule(s) from remote sync (updatedAt=$updatedAtMs)',
    );
  }

  Future<void> addRule({
    required Set<int> days,
    required int startMinute,
    required int durationMin,
    required int repeatEveryMin,
    String? label,
    bool strictLock = false,
    bool silentBreak = false,
    bool syncToSixVpn = false,
  }) async {
    final ScheduledBreakRule rule = ScheduledBreakRule(
      id: _uuid.v4(),
      days: days,
      startMinute: startMinute,
      durationMin: durationMin,
      repeatEveryMin: repeatEveryMin,
      label: label,
      strictLock: strictLock,
      silentBreak: silentBreak,
      syncToSixVpn: syncToSixVpn,
    );
    await _save(<ScheduledBreakRule>[...state, rule]);
  }

  /// Stable id (not a random uuid) so this bootstrap is idempotent across
  /// every app restart — see [ensureNightlySafeModeRule].
  static const String kNightlySafeModeRuleId =
      ScheduledBreakRule.kNightlySafeModeRuleId;

  /// "6VPN의 안전모드로 00:00~07:00은 컴퓨터를 못 쓰게" (2026-07-28 user request):
  /// creates the nightly lock rule once if it doesn't already exist yet
  /// (checked by [kNightlySafeModeRuleId], not by content, so a user who
  /// later edits/removes it via the 설정 UI never has it silently
  /// resurrected). `syncToSixVpn: true` also pushes it to 6VPN so both
  /// apps enforce the same overnight window; `strictLock: true` makes it a
  /// genuine keyboard-blocked lock regardless of the user's global
  /// strict-lock toggle, same as any other "컴퓨터 사용 금지 시간" rule.
  Future<void> ensureNightlySafeModeRule() async {
    final List<ScheduledBreakRule> current = await readRules();
    if (current.any((ScheduledBreakRule r) => r.id == kNightlySafeModeRuleId))
      return;
    final ScheduledBreakRule rule = ScheduledBreakRule(
      id: kNightlySafeModeRuleId,
      days: const <int>{0, 1, 2, 3, 4, 5, 6},
      startMinute: 0, // 00:00
      durationMin: 7 * 60, // -> 07:00
      repeatEveryMin: 0, // once per night, not repeating
      label: '야간 안전모드 · 컴퓨터 사용 금지 시간 (00:00~07:00)',
      strictLock: true,
      syncToSixVpn: true,
    );
    await _save(<ScheduledBreakRule>[...current, rule]);
    AppLogger.instance.info(
      'scheduled_break: nightly safe-mode rule created (00:00-07:00, strict lock, synced to 6VPN)',
    );
  }

  Future<void> removeRule(String id) async {
    await _save(state.where((ScheduledBreakRule r) => r.id != id).toList());
  }

  Future<void> setEnabled(String id, bool enabled) async {
    await _save(
      state
          .map(
            (ScheduledBreakRule r) =>
                r.id == id ? r.copyWith(enabled: enabled) : r,
          )
          .toList(),
    );
  }

  /// Adds one local-calendar skip date without disabling or rewriting the
  /// recurring rule. The updated rule list is persisted and sent through the
  /// same BlueCloud/6VPN paths as ordinary schedule edits.
  Future<ScheduledBreakRule> skipDate(String id, Object? rawDate) async {
    final String date = validateScheduledBreakSkipDate(rawDate);
    final List<ScheduledBreakRule> rules = await readRules();
    final int index = rules.indexWhere((ScheduledBreakRule r) => r.id == id);
    if (index < 0) throw StateError('scheduled_break_rule_not_found');
    final ScheduledBreakRule current = rules[index];
    if (current.source == 'sixvpn')
      throw StateError('sixvpn_rule_is_read_only');
    if (current.skipDates.contains(date)) return current;
    final ScheduledBreakRule updated = current.copyWith(
      skipDates: <String>{...current.skipDates, date},
    );
    final List<ScheduledBreakRule> next = List<ScheduledBreakRule>.of(rules);
    next[index] = updated;
    await _save(next);
    AppLogger.instance.info(
      'scheduled_break: one-date skip added rule=$id date=$date local-calendar',
    );
    return updated;
  }

  Future<ScheduledBreakRule> removeSkipDate(String id, Object? rawDate) async {
    final DateTime? parsed = parseScheduledBreakDate(rawDate);
    if (parsed == null)
      throw const FormatException('date must be a real YYYY-MM-DD local date');
    final String date = formatScheduledBreakDate(parsed);
    final List<ScheduledBreakRule> rules = await readRules();
    final int index = rules.indexWhere((ScheduledBreakRule r) => r.id == id);
    if (index < 0) throw StateError('scheduled_break_rule_not_found');
    final ScheduledBreakRule current = rules[index];
    if (current.source == 'sixvpn')
      throw StateError('sixvpn_rule_is_read_only');
    final Set<String> dates = Set<String>.of(current.skipDates)..remove(date);
    final ScheduledBreakRule updated = current.copyWith(skipDates: dates);
    final List<ScheduledBreakRule> next = List<ScheduledBreakRule>.of(rules);
    next[index] = updated;
    await _save(next);
    return updated;
  }

  Future<List<Map<String, Object?>>> readSkipDates() async {
    final List<ScheduledBreakRule> rules = await readRules();
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final ScheduledBreakRule rule in rules) {
      for (final String date in rule.skipDates.toList()..sort()) {
        out.add(<String, Object?>{
          'ruleId': rule.id,
          'label': rule.label,
          'date': date,
          'active': rule.enabled,
          'source': rule.source,
          'syncToSixVpn': rule.syncToSixVpn,
        });
      }
    }
    return out;
  }

  /// Pulls "컴퓨터 사용 금지" rules created via 6VPN's own chat interface and merges
  /// them into the local list as `source: 'sixvpn'` entries — replaces the
  /// previous sixvpn-sourced batch wholesale (6VPN is authoritative for its
  /// own rules), keeps every local AND remote-synced rule untouched. Never
  /// pushes back (that would just echo them straight back to 6VPN).
  ///
  /// @incident 2026-07-31: this used to keep only `source == 'local'` rules
  /// before merging in the fresh 6VPN batch — once `'remote'` (Mac-synced,
  /// see [applyFromSync]) became a third possible source, that silently
  /// DROPPED every Mac-synced schedule on this 30s-cadence sync, since
  /// anything not literally 'local' was discarded. Keep both non-6VPN
  /// sources now.
  Future<void> syncFromSixVpn() async {
    final List<ScheduledBreakRule>? fetched = await SixVpnBridgeService.instance
        .fetchComputerBlockSchedule();
    if (fetched == null)
      return; // 6VPN not connected / fetch failed — leave local state alone
    final List<ScheduledBreakRule> keep = state
        .where((ScheduledBreakRule r) => r.source != 'sixvpn')
        .toList();
    final List<ScheduledBreakRule> merged = <ScheduledBreakRule>[
      ...keep,
      ...fetched,
    ];
    await _save(merged, pushToSixVpn: false);
  }
}

final StateNotifierProvider<ScheduledBreakRuleService, List<ScheduledBreakRule>>
scheduledBreakRulesProvider =
    StateNotifierProvider<ScheduledBreakRuleService, List<ScheduledBreakRule>>(
      (Ref ref) => ScheduledBreakRuleService(),
    );

/// Returns the active start for a strict scheduled lock at [now]. An
/// occurrence may start on the previous calendar day and remain active after
/// midnight, so inspect both today's and yesterday's selected weekdays.
/// When repeating occurrences overlap, keep the one with the latest deadline
/// so a later occurrence does not shorten an already continuous lock window.
DateTime? activeStrictScheduledLockStart({
  required ScheduledBreakRule rule,
  required DateTime now,
}) {
  if (!rule.enabled || !rule.strictLock || rule.silentBreak) return null;

  final DateTime today = DateTime(now.year, now.month, now.day);
  DateTime? activeStart;
  DateTime? activeEnd;
  for (int dayOffset = -1; dayOffset <= 0; dayOffset++) {
    final DateTime occurrenceDay = today.add(Duration(days: dayOffset));
    if (!rule.days.contains(occurrenceDay.weekday - 1) ||
        rule.isSkippedOn(occurrenceDay)) {
      continue;
    }
    for (final int startMinute in rule.occurrenceStartMinutes()) {
      final DateTime scheduledStart = occurrenceDay.add(
        Duration(minutes: startMinute),
      );
      final DateTime start = scheduledBreakEffectiveStart(rule, scheduledStart);
      final DateTime end = start.add(Duration(minutes: rule.durationMin));
      if (now.isBefore(start) || !now.isBefore(end)) continue;
      if (activeEnd == null || end.isAfter(activeEnd)) {
        activeStart = start;
        activeEnd = end;
      }
    }
  }
  return activeStart;
}

bool hasActiveStrictScheduledLockRule({
  required List<ScheduledBreakRule> rules,
  required DateTime now,
}) => rules.any(
  (ScheduledBreakRule rule) =>
      activeStrictScheduledLockStart(rule: rule, now: now) != null,
);

/// Polls once a minute for a due [ScheduledBreakRule] occurrence and fires
/// Merge a synchronized rule set while preserving this device's local and
/// SixVPN-owned rules. Stable IDs identify one rule across devices; a remote
/// echo with a local ID must not become a second scheduled occurrence.
List<ScheduledBreakRule> mergeScheduledBreakRulesForSync({
  required Iterable<ScheduledBreakRule> current,
  required Iterable<ScheduledBreakRule> incomingRemote,
}) {
  final List<ScheduledBreakRule> merged = current
      .where((ScheduledBreakRule rule) => rule.source != 'remote')
      .toList();
  final Set<String> seenIds = merged
      .map((ScheduledBreakRule rule) => rule.id)
      .toSet();
  for (final ScheduledBreakRule rule in incomingRemote) {
    if (seenIds.add(rule.id)) merged.add(rule);
  }
  return merged;
}

/// [onShouldStartBreak] — plain singleton (no Riverpod dependency) wired
/// from main.dart, same shape as [AutoTimerService]/[FocusIdleGuardService].
///
/// Dedup: each occurrence is a (ruleId, day, occurrence-start-minute)
/// triple. Once fired, it's remembered in-memory for the rest of that
/// minute-window so a same-minute re-tick never double-fires; the set is
/// pruned once the wall-clock date rolls over (see [_prunedDateKey]).
class ScheduledBreakWatcher {
  ScheduledBreakWatcher._();
  static final ScheduledBreakWatcher instance = ScheduledBreakWatcher._();

  static const Duration kPollInterval = Duration(seconds: 20);

  final ScheduledBreakRuleService _rules = ScheduledBreakRuleService();
  Timer? _pollTimer;
  Future<void>? _inFlightTick;
  void Function(
    int durationSec, {
    String? label,
    bool strictLock,
    bool silentBreak,
    DateTime? occurrenceStartedAt,
    DateTime? occurrenceEndsAt,
    String? occurrenceKey,
    String? ruleId,
  })?
  _onShouldStartBreak;
  bool Function()? _isBreakRunning;
  final Set<String> _firedThisRun = <String>{};
  final Set<String> _warnedThisRun = <String>{};
  String? _prunedDateKey;
  static const String _mercyNoticeKeysSetting =
      'scheduled_break_mercy_notices_v1';

  Future<bool> _markMercyNoticeOnce(String occurrenceKey) async {
    final SettingsService settings = SettingsService.instance;
    final String raw =
        await settings.getString(_mercyNoticeKeysSetting, '[]') ?? '[]';
    List<String> keys;
    try {
      final Object? decoded = jsonDecode(raw);
      keys = decoded is List
          ? decoded.whereType<String>().toList()
          : <String>[];
    } catch (_) {
      keys = <String>[];
    }
    if (keys.contains(occurrenceKey)) return false;
    keys.add(occurrenceKey);
    if (keys.length > 120) keys = keys.sublist(keys.length - 120);
    await settings.setString(_mercyNoticeKeysSetting, jsonEncode(keys));
    return true;
  }

  void start({
    required void Function(
      int durationSec, {
      String? label,
      bool strictLock,
      bool silentBreak,
      DateTime? occurrenceStartedAt,
      DateTime? occurrenceEndsAt,
      String? occurrenceKey,
      String? ruleId,
    })
    onShouldStartBreak,
    required bool Function() isBreakRunning,
  }) {
    _onShouldStartBreak = onShouldStartBreak;
    _isBreakRunning = isBreakRunning;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(kPollInterval, (_) => unawaited(_tick()));
    unawaited(_tick());
  }

  Future<void> checkNow() => _tick();

  Future<void> _tick() =>
      _inFlightTick ??= _runTick().whenComplete(() => _inFlightTick = null);

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void endStrictOccurrence(String occurrenceKey) {
    _firedThisRun.remove(occurrenceKey);
  }

  Future<void> _runTick() async {
    final void Function(
      int durationSec, {
      String? label,
      bool strictLock,
      bool silentBreak,
      DateTime? occurrenceStartedAt,
      DateTime? occurrenceEndsAt,
      String? occurrenceKey,
      String? ruleId,
    })?
    onShouldStartBreak = _onShouldStartBreak;
    final bool Function()? isBreakRunning = _isBreakRunning;
    if (onShouldStartBreak == null || isBreakRunning == null) return;

    // Master switch (2026-07-28, "완전히 안정화되기 전까지는 꺼줘") — checked here
    // too (not just inside TimerEngine.startScheduledBreak) so a disabled
    // run doesn't even scan rules or emit firing logs, keeping the log
    // clean while the feature is intentionally off.
    if (await SettingsService.instance.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    )) {
      return;
    }

    final DateTime now = DateTime.now();
    _pruneIfNewDay(now);

    final List<ScheduledBreakRule> rules = await _rules.readRules();
    final int today = now.weekday - 1; // 1=Mon..7=Sun -> 0=Mon..6=Sun
    final int nowMin = now.hour * 60 + now.minute;

    for (final ScheduledBreakRule rule in rules) {
      if (!rule.enabled) continue;
      final bool independentStrictLock = rule.strictLock && !rule.silentBreak;
      if (!independentStrictLock && isBreakRunning()) continue;
      final DateTime? activeStrictStart = independentStrictLock
          ? activeStrictScheduledLockStart(rule: rule, now: now)
          : null;
      if (activeStrictStart != null) {
        final DateTime activeStrictEnd = activeStrictStart.add(
          Duration(minutes: rule.durationMin),
        );
        final String activeKey =
            '${rule.id}_${_dateKey(activeStrictStart)}_'
            '${activeStrictStart.hour * 60 + activeStrictStart.minute}';
        final String? storedOccurrence = await SettingsService.instance
            .getString('scheduled_lock_occurrence_v1');
        if (!_firedThisRun.contains(activeKey) ||
            !scheduledLockSnapshotMatches(
              storedOccurrence,
              ruleId: rule.id,
              startedAt: activeStrictStart,
              endsAt: activeStrictEnd,
            )) {
          _firedThisRun.add(activeKey);
          onShouldStartBreak(
            activeStrictEnd.difference(now).inSeconds.clamp(1, 24 * 3600),
            label: rule.label,
            strictLock: true,
            silentBreak: false,
            occurrenceStartedAt: activeStrictStart,
            occurrenceEndsAt: activeStrictEnd,
            occurrenceKey: activeKey,
            ruleId: rule.id,
          );
        }
      }
      // Warn for tomorrow's midnight occurrence too (e.g. the default
      // 00:00–07:00 strict nightly lock), even though the rule is keyed to
      // tomorrow's weekday. This lets a long scheduled lock notify before
      // its start instead of silently locking at midnight.
      for (int dayOffset = 0; dayOffset <= 1; dayOffset++) {
        final DateTime occurrenceDay = DateTime(
          now.year,
          now.month,
          now.day + dayOffset,
        );
        final int occurrenceWeekday = occurrenceDay.weekday - 1;
        if (!rule.days.contains(occurrenceWeekday)) continue;
        for (final int occStart in rule.occurrenceStartMinutes()) {
          final DateTime occurrence = DateTime(
            occurrenceDay.year,
            occurrenceDay.month,
            occurrenceDay.day,
          ).add(Duration(minutes: occStart));
          if (rule.isSkippedOn(occurrenceDay)) continue;
          final String occurrenceKey =
              '${rule.id}_${_dateKey(occurrence)}_$occStart';
          final bool requiresMercy = scheduledBreakRequiresMercy(rule);
          final DateTime effectiveStart = scheduledBreakEffectiveStart(
            rule,
            occurrence,
          );
          final DateTime safeTimeStart = scheduledBreakSafeTimeStart(
            rule,
            occurrence,
          );

          // Persist the pre-boundary safe-time notice so restarting the app
          // before midnight cannot repeat its record while locking strictly
          // at [occurrence].
          if (requiresMercy &&
              !now.isBefore(safeTimeStart) &&
              now.isBefore(occurrence) &&
              await _markMercyNoticeOnce('${occurrenceKey}_safe_time')) {
            AppLogger.instance.info(
              'scheduled_break: pre-boundary safe-time opened for ${rule.id} '
              '(safeTimeStart=$safeTimeStart, occurrence=$occurrence, minutes=$scheduledBreakMercyMinutes)',
            );
            NotificationService.instance.show(
              '${rule.label ?? "정기 휴식"}: 시작 전 설정 변경 가능 시간',
              '예정 시각까지 $scheduledBreakMercyMinutes분 전입니다. 지금 설정을 조정할 수 있으며, '
                  '예정 시각에 ${rule.durationMin}분 잠금이 바로 시작됩니다.',
            );
          }

          final int leadMin = scheduledBreakWarningLeadMinutes(rule);
          if (shouldWarnScheduledBreakNow(
                now: now,
                occurrence: occurrence,
                rule: rule,
              ) &&
              (dayOffset > 0 || nowMin < occStart)) {
            final String warnKey =
                '${rule.id}_${_dateKey(occurrence)}_${occStart}_warn';
            if (!_warnedThisRun.contains(warnKey) &&
                await _markMercyNoticeOnce(warnKey)) {
              _warnedThisRun.add(warnKey);
              AppLogger.instance.info(
                'scheduled_break: warning ${leadMin}m ahead of rule ${rule.id} '
                '(occurrence=$occurrence, duration=${rule.durationMin}m, strict=${rule.strictLock})',
              );
              NotificationService.instance.show(
                '${rule.label ?? "정기 휴식"} ${leadMin}분 후 시작',
                rule.strictLock
                    ? '${rule.durationMin}분간 잠금이 정시에 바로 시작됩니다 — 하던 작업은 지금 저장해두세요'
                    : '${rule.durationMin}분간 휴식이 시작됩니다 — 하던 작업은 지금 저장해두세요',
              );
            }
          }

          // Strict lock rules are enforced as their own deadline-bound state;
          // they never create or replace a Pomodoro break session.
          if (independentStrictLock) continue;

          // The ordinary scheduled break can only fire on its configured day.
          if (dayOffset != 0 || !rule.days.contains(today)) continue;
          // A short window (poll interval-sized) right at occStart — not a
          // full [occStart, occStart+duration) range, since we only need to
          // catch the moment it starts (the break itself then runs for
          // durationMin on its own via TimerEngine).
          if (now.isBefore(effectiveStart) ||
              !now.isBefore(effectiveStart.add(const Duration(minutes: 1)))) {
            continue;
          }
          final String key = occurrenceKey;
          if (_firedThisRun.contains(key)) continue;
          _firedThisRun.add(key);
          // Debugging aid (2026-07-28, "대낮에 8시간 블락" — need enough here to
          // tell whether a daytime firing is the RULE being misconfigured
          // (wrong startMinute/days) vs the occurrence MATH being wrong
          // (occStart computed incorrectly from a correct rule). Logging the
          // rule's raw config alongside the computed occurrence answers that
          // from the log alone.
          AppLogger.instance.info(
            'scheduled_break: firing rule ${rule.id} label=${rule.label} '
            'ruleStartMinute=${rule.startMinute} ruleDays=${rule.days} repeatEveryMin=${rule.repeatEveryMin} '
            'strictLock=${rule.strictLock} silentBreak=${rule.silentBreak} (day=$today, nowMin=$nowMin, '
            'occurrence=$occStart, duration=${rule.durationMin}m, now=$now)',
          );
          onShouldStartBreak(
            rule.durationMin * 60,
            label: rule.label,
            strictLock: rule.strictLock,
            silentBreak: rule.silentBreak,
            occurrenceStartedAt: effectiveStart,
            occurrenceEndsAt: effectiveStart.add(
              Duration(minutes: rule.durationMin),
            ),
            occurrenceKey: occurrenceKey,
          );
          return; // one trigger per tick is enough even if multiple rules overlap
        }
      }
    }
  }

  void _pruneIfNewDay(DateTime now) {
    final String key = _dateKey(now);
    if (_prunedDateKey == key) return;
    _prunedDateKey = key;
    _firedThisRun.removeWhere((String k) => !k.contains('_${key}_'));
    _warnedThisRun.removeWhere((String k) => !k.contains('_${key}_'));
  }

  String _dateKey(DateTime d) =>
      '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';
}
