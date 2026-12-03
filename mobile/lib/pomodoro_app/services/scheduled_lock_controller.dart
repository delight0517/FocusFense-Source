import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_logger.dart';
import 'call_exemption_service.dart';
import 'class_lock_preparation_service.dart';
import 'keyboard_block_service.dart';
import 'lock_exception_api_server.dart';
import 'lock_exception_service.dart';
import 'settings_service.dart';
import 'scheduled_break_service.dart';
import '../models/scheduled_break_rule.dart';

bool scheduledLockSnapshotMatches(
  String? raw, {
  required String ruleId,
  required DateTime startedAt,
  required DateTime endsAt,
}) {
  if (raw == null || raw.isEmpty) return false;
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is Map &&
        decoded['ruleId'] == ruleId &&
        (decoded['startedAtMs'] as num?)?.toInt() ==
            startedAt.millisecondsSinceEpoch &&
        (decoded['endsAtMs'] as num?)?.toInt() == endsAt.millisecondsSinceEpoch;
  } catch (_) {
    return false;
  }
}

bool shouldExemptStrictScheduledLock({
  required bool classExempt,
  required bool lockExceptionSuspended,
  required bool inCall,
}) => classExempt || lockExceptionSuspended || inCall;

bool isNightLockAiBypassBlocked({
  required ScheduledLockState scheduledLock,
  required String ruleId,
  required DateTime? exceptionDate,
  required DateTime now,
  List<ScheduledBreakRule> rules = const <ScheduledBreakRule>[],
  bool isFullNightShiftSkip = false,
}) {
  if (ruleId != ScheduledBreakRule.kNightlySafeModeRuleId) {
    return false;
  }
  final bool liveStateActive =
      scheduledLock.isActive &&
      scheduledLock.ruleId == ScheduledBreakRule.kNightlySafeModeRuleId;
  DateTime? occurrenceDate = scheduledLock.startedAt;
  bool ruleWindowActive = false;
  for (final ScheduledBreakRule rule in rules) {
    if (rule.id != ScheduledBreakRule.kNightlySafeModeRuleId) continue;
    final DateTime? start = activeStrictScheduledLockStart(
      rule: rule,
      now: now,
    );
    if (start != null) {
      ruleWindowActive = true;
      occurrenceDate ??= start;
      break;
    }
  }
  if (!liveStateActive && !ruleWindowActive) {
    return false;
  }
  if (isFullNightShiftSkip) {
    return true;
  }
  if (exceptionDate == null) return false;
  final DateTime referenceDate = occurrenceDate ?? now;
  return exceptionDate.year == referenceDate.year &&
      exceptionDate.month == referenceDate.month &&
      exceptionDate.day == referenceDate.day;
}

const String kScheduledLockActiveSetting = 'scheduled_lock_active_v1';

class ScheduledLockState {
  const ScheduledLockState({
    this.ruleId,
    this.label,
    this.startedAt,
    this.endsAt,
    this.remainingSec = 0,
    this.temporaryRelease = false,
  });

  final String? ruleId;
  final String? label;
  final DateTime? startedAt;
  final DateTime? endsAt;
  final int remainingSec;
  final bool temporaryRelease;

  bool get isActive => endsAt != null && DateTime.now().isBefore(endsAt!);
  bool get isEnforced => isActive && !temporaryRelease;
  String? get generation => ruleId == null || startedAt == null
      ? null
      : '$ruleId:${startedAt!.millisecondsSinceEpoch}';

  ScheduledLockState copyWith({bool? temporaryRelease}) => ScheduledLockState(
    ruleId: ruleId,
    label: label,
    startedAt: startedAt,
    endsAt: endsAt,
    remainingSec: remainingSec,
    temporaryRelease: temporaryRelease ?? this.temporaryRelease,
  );
}

class ScheduledLockController extends StateNotifier<ScheduledLockState> {
  ScheduledLockController() : super(const ScheduledLockState());

  Timer? _ticker;
  int _generation = 0;
  bool _lockFeatureDisabled = false;
  String? _occurrenceKey;
  ScheduledLockState get currentSnapshot => state;
  void Function()? onChanged;

  void _publish(ScheduledLockState next) {
    state = next;
    LockExceptionApiServer.instance.setScheduledLockProjection(
      active: next.isEnforced,
      ruleId: next.ruleId,
      label: next.label,
      startedAt: next.startedAt,
      endsAt: next.endsAt,
    );
    onChanged?.call();
  }

  Future<void> activate({
    required String ruleId,
    required String? label,
    required DateTime startedAt,
    required DateTime endsAt,
    String? occurrenceKey,
  }) async {
    if (state.isActive && state.ruleId != ruleId) {
      return;
    }
    if (state.isActive &&
        state.ruleId == ruleId &&
        state.startedAt == startedAt &&
        state.endsAt == endsAt &&
        state.temporaryRelease) {
      return;
    }
    final DateTime now = DateTime.now();
    if (!endsAt.isAfter(now)) return;
    final int generation = ++_generation;
    if (await SettingsService.instance.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    )) {
      clear(reason: 'master switch disabled');
      return;
    }
    final bool classExempt =
        await ClassLockPreparationService.shouldExemptBreakLockNow(
          forcedScheduledLock: true,
          forcedWakeLock: false,
        );
    final bool lockExceptionSuspended = await LockExceptionService.instance
        .isSuspendedNow(ruleId: ruleId);
    final bool inCall = await CallExemptionService.instance.isInCallNow();
    final bool exempt = shouldExemptStrictScheduledLock(
      classExempt: classExempt,
      lockExceptionSuspended: lockExceptionSuspended,
      inCall: inCall,
    );
    if (generation != _generation) return;
    final String serializedOccurrence = jsonEncode(<String, Object?>{
      'ruleId': ruleId,
      'label': label,
      'startedAtMs': startedAt.millisecondsSinceEpoch,
      'endsAtMs': endsAt.millisecondsSinceEpoch,
      'occurrenceKey': occurrenceKey,
    });
    if (exempt) {
      _occurrenceKey = occurrenceKey;
      await SettingsService.instance.setString(
        'scheduled_lock_occurrence_v1',
        serializedOccurrence,
      );
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'true',
      );
      if (generation != _generation) return;
      _publish(
        ScheduledLockState(
          ruleId: ruleId,
          label: label,
          startedAt: startedAt,
          endsAt: endsAt,
          remainingSec: endsAt
              .difference(DateTime.now())
              .inSeconds
              .clamp(1, 7 * 3600),
          temporaryRelease: true,
        ),
      );
      _ticker?.cancel();
      _ticker = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_tick(generation)),
      );
      return;
    }

    _lockFeatureDisabled = false;
    _occurrenceKey = occurrenceKey;
    _ticker?.cancel();
    await SettingsService.instance.setInt(
      SettingsService.kTemporaryInputReleaseUntilMs,
      0,
    );
    await SettingsService.instance.setString(
      'scheduled_lock_occurrence_v1',
      serializedOccurrence,
    );
    await SettingsService.instance.setString(
      kScheduledLockActiveSetting,
      'true',
    );
    if (generation != _generation) return;
    _publish(
      ScheduledLockState(
        ruleId: ruleId,
        label: label,
        startedAt: startedAt,
        endsAt: endsAt,
        remainingSec: endsAt
            .difference(DateTime.now())
            .inSeconds
            .clamp(1, 7 * 3600),
      ),
    );
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_tick(generation));
    });
    _enforce(generation);
    AppLogger.instance.info(
      'scheduled_lock: active independently of Pomodoro phase '
      '(rule=$ruleId until=$endsAt generation=$generation)',
    );
  }

  Future<void> _tick(int generation) async {
    if (generation != _generation || state.ruleId == null) return;
    if (!state.isActive) {
      clear(reason: 'occurrence expired');
      return;
    }
    final DateTime now = DateTime.now();
    if (await SettingsService.instance.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    )) {
      _lockFeatureDisabled = true;
      clear(reason: 'master switch disabled during occurrence');
      return;
    }
    final bool classExempt =
        await ClassLockPreparationService.shouldExemptBreakLockNow(
          forcedScheduledLock: true,
          forcedWakeLock: false,
        );
    final bool lockExceptionSuspended = await LockExceptionService.instance
        .isSuspendedNow(ruleId: state.ruleId);
    final bool inCall = await CallExemptionService.instance.isInCallNow();
    final bool exempt = shouldExemptStrictScheduledLock(
      classExempt: classExempt,
      lockExceptionSuspended: lockExceptionSuspended,
      inCall: inCall,
    );
    if (generation != _generation || !state.isActive) return;
    if (await SettingsService.instance.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    )) {
      _lockFeatureDisabled = true;
      clear(reason: 'master switch disabled during occurrence');
      return;
    }
    if (exempt) {
      if (!state.temporaryRelease) _uninstall();
      _publish(state.copyWith(temporaryRelease: true));
    } else if (state.temporaryRelease) {
      _publish(state.copyWith(temporaryRelease: false));
      _enforce(generation);
    }
    final int remaining = state.endsAt!.difference(now).inSeconds;
    if (remaining <= 0) {
      clear(reason: 'occurrence expired');
      return;
    }
    _publish(
      ScheduledLockState(
        ruleId: state.ruleId,
        label: state.label,
        startedAt: state.startedAt,
        endsAt: state.endsAt,
        remainingSec: remaining,
        temporaryRelease: state.temporaryRelease,
      ),
    );
    if (!_lockFeatureDisabled && !state.temporaryRelease) _enforce(generation);
  }

  void _enforce(int generation) {
    if (generation != _generation || !state.isEnforced) {
      return;
    }
    LockExceptionApiServer.instance.setMediaLockActive(true);
    final KeyboardBlockService keyboard = KeyboardBlockService.instance;
    if (keyboard.isSaveGraceActive ||
        keyboard.isEmergencyDesktopAccessActive ||
        keyboard.isAiWorkDesktopAccessActive) {
      return;
    }
    keyboard.install(
      maxDuration:
          Duration(seconds: state.remainingSec) + const Duration(minutes: 1),
    );
  }

  Future<void> reconcileNow() async {
    if (!state.isEnforced) return;
    await _tick(_generation);
  }

  void clear({required String reason}) {
    final bool ownsInstalledLock = state.ruleId != null;
    if (!ownsInstalledLock) return;
    ++_generation;
    final String? occurrenceKey = _occurrenceKey;
    _occurrenceKey = null;
    if (occurrenceKey != null) {
      ScheduledBreakWatcher.instance.endStrictOccurrence(occurrenceKey);
    }
    _ticker?.cancel();
    _ticker = null;
    _uninstall();
    unawaited(
      SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      ),
    );
    unawaited(
      SettingsService.instance.setString('scheduled_lock_occurrence_v1', ''),
    );
    unawaited(
      SettingsService.instance.setInt(
        SettingsService.kTemporaryInputReleaseUntilMs,
        0,
      ),
    );
    _publish(const ScheduledLockState());
    AppLogger.instance.info('scheduled_lock: cleared ($reason)');
  }

  void _uninstall() {
    LockExceptionApiServer.instance.setMediaLockActive(false);
    KeyboardBlockService.instance.uninstall(forBreakEnd: true);
  }

  void restoreActiveOccurrence({
    required String ruleId,
    required String? label,
    required DateTime startedAt,
    required DateTime endsAt,
    required bool ruleEnabled,
    String? occurrenceKey,
  }) {
    final int generation = ++_generation;
    final DateTime now = DateTime.now();
    if (!endsAt.isAfter(now)) return;
    if (!ruleEnabled) return;
    _occurrenceKey = occurrenceKey;
    _ticker?.cancel();
    final int remaining = endsAt.difference(now).inSeconds.clamp(1, 7 * 3600);
    // Discard a persisted legacy 15-minute unlock before restoring a lock.
    unawaited(
      SettingsService.instance.setInt(
        SettingsService.kTemporaryInputReleaseUntilMs,
        0,
      ),
    );
    unawaited(
      SettingsService.instance.setString(kScheduledLockActiveSetting, 'true'),
    );
    _publish(
      ScheduledLockState(
        ruleId: ruleId,
        label: label,
        startedAt: startedAt,
        endsAt: endsAt,
        remainingSec: remaining,
        temporaryRelease: false,
      ),
    );
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_tick(generation));
    });
    _enforce(generation);
  }

  Future<void> restoreFromSettings() async {
    if (await SettingsService.instance.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    )) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    final String rulesJson =
        await SettingsService.instance.getString(
          SettingsService.kScheduledBreakRulesJson,
          '[]',
        ) ??
        '[]';
    final List<ScheduledBreakRule> rules;
    try {
      final Object? parsed = jsonDecode(rulesJson);
      rules = parsed is List
          ? parsed
                .map(ScheduledBreakRule.fromJson)
                .whereType<ScheduledBreakRule>()
                .toList()
          : const <ScheduledBreakRule>[];
    } catch (_) {
      return;
    }

    final String? raw = await SettingsService.instance.getString(
      'scheduled_lock_occurrence_v1',
    );
    String? storedRuleId;
    if (raw != null && raw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          storedRuleId = decoded['ruleId'] as String?;
        }
      } catch (_) {}
    }

    final DateTime now = DateTime.now();
    ScheduledBreakRule? liveRule;
    DateTime? liveStart;
    DateTime? liveEnd;
    for (final ScheduledBreakRule rule in rules) {
      final DateTime? start = activeStrictScheduledLockStart(
        rule: rule,
        now: now,
      );
      if (start == null) continue;
      final DateTime end = start.add(Duration(minutes: rule.durationMin));
      if (liveEnd == null ||
          rule.id == storedRuleId ||
          end.isAfter(liveEnd)) {
        liveRule = rule;
        liveStart = start;
        liveEnd = end;
      }
    }
    if (liveRule != null && liveStart != null && liveEnd != null) {
      final String dateKey =
          '${liveStart.year}${liveStart.month.toString().padLeft(2, '0')}${liveStart.day.toString().padLeft(2, '0')}';
      final String occurrenceKey =
          '${liveRule.id}_${dateKey}_${liveStart.hour * 60 + liveStart.minute}';
      await activate(
        ruleId: liveRule.id,
        label: liveRule.label,
        startedAt: liveStart,
        endsAt: liveEnd,
        occurrenceKey: occurrenceKey,
      );
      return;
    }

    if (raw == null || raw.isEmpty) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    if (decoded is! Map) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    final int? startMs = (decoded['startedAtMs'] as num?)?.toInt();
    final int? endMs = (decoded['endsAtMs'] as num?)?.toInt();
    if (startMs == null || endMs == null) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    final String? ruleId = decoded['ruleId'] as String?;
    if (ruleId == null) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    final String? label = decoded['label'] as String?;
    final String? occurrenceKey = decoded['occurrenceKey'] as String?;
    final Iterable<ScheduledBreakRule> matchingRules = rules.where(
      (candidate) =>
          candidate.id == ruleId &&
          candidate.enabled &&
          candidate.strictLock &&
          !candidate.silentBreak &&
          !candidate.isSkippedOn(DateTime.fromMillisecondsSinceEpoch(startMs)),
    );
    final DateTime endsAt = DateTime.fromMillisecondsSinceEpoch(endMs);
    if (!endsAt.isAfter(now) || matchingRules.isEmpty) {
      await SettingsService.instance.setString(
        kScheduledLockActiveSetting,
        'false',
      );
      return;
    }
    await SettingsService.instance.setString(
      kScheduledLockActiveSetting,
      'true',
    );
    restoreActiveOccurrence(
      ruleId: ruleId,
      label: label,
      startedAt: DateTime.fromMillisecondsSinceEpoch(startMs),
      endsAt: endsAt,
      ruleEnabled: true,
      occurrenceKey: occurrenceKey,
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}

final StateNotifierProvider<ScheduledLockController, ScheduledLockState>
scheduledLockProvider =
    StateNotifierProvider<ScheduledLockController, ScheduledLockState>(
      (ref) => ScheduledLockController(),
    );
