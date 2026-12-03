import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../pomodoro_app/models/scheduled_break_rule.dart';
import '../pomodoro_app/pomodoro_bootstrap.dart';
import '../pomodoro_app/services/scheduled_lock_controller.dart';
import '../pomodoro_app/services/settings_service.dart';
import 'app_logger.dart';
import 'block_sync_service.dart';
import 'detox_slowdown_sync_service.dart';
import 'extension_rules_snapshot_service.dart';
import 'universal_browser_block_service.dart';

/// Pure policy and live local projection for Pomodoro's sleep lock (`00:00–07:00`)
/// and its 1.5-hour pre-sleep Slow Down window (`22:30–00:00`).
final class BedtimeSlowdownStatus {
  const BedtimeSlowdownStatus({
    required this.bedtimeSlowdownActive,
    required this.preSleepSlowdownActive,
    required this.sleepLockActive,
    required this.phase,
    required this.leadMinutes,
    this.ruleId,
    this.label,
    this.slowdownStart,
    this.sleepStart,
    this.sleepEnd,
    this.remainingSeconds = 0,
  });

  final bool bedtimeSlowdownActive;
  final bool preSleepSlowdownActive;
  final bool sleepLockActive;

  /// `'inactive'`, `'pre_sleep_slowdown'`, or `'sleep_lock'`.
  final String phase;
  final int leadMinutes;
  final String? ruleId;
  final String? label;
  final DateTime? slowdownStart;
  final DateTime? sleepStart;
  final DateTime? sleepEnd;
  final int remainingSeconds;

  static const BedtimeSlowdownStatus inactive = BedtimeSlowdownStatus(
    bedtimeSlowdownActive: false,
    preSleepSlowdownActive: false,
    sleepLockActive: false,
    phase: 'inactive',
    leadMinutes: BedtimeSlowdownPolicy.kLeadMinutes,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'bedtimeSlowdownActive': bedtimeSlowdownActive,
    'preSleepSlowdownActive': preSleepSlowdownActive,
    'sleepLockActive': sleepLockActive,
    'phase': phase,
    'leadMinutes': leadMinutes,
    'ruleId': ruleId,
    'label': label,
    'slowdownStartIso': slowdownStart?.toUtc().toIso8601String(),
    'sleepStartIso': sleepStart?.toUtc().toIso8601String(),
    'sleepEndIso': sleepEnd?.toUtc().toIso8601String(),
    'remainingSeconds': remainingSeconds,
  };
}

abstract final class BedtimeSlowdownPolicy {
  static const int kLeadMinutes = 90;

  static const List<String> webtoonDomains = <String>[
    'comic.naver.com',
    'm.comic.naver.com',
    'series.naver.com',
    'webtoon.kakao.com',
    'page.kakao.com',
    'kakaopage.com',
    'webtoons.com',
    'lezhin.com',
    'bomtoon.com',
    'toptoon.com',
    'toomics.com',
    'toomics.kr',
    'mrblue.com',
  ];

  static const List<String> webtoonKeywords = <String>[
    '웹툰',
    'webtoon',
    '네이버 웹툰',
    '카카오웹툰',
  ];

  static final ScheduledBreakRule defaultNightlyRule = ScheduledBreakRule(
    id: ScheduledBreakRule.kNightlySafeModeRuleId,
    days: const <int>{0, 1, 2, 3, 4, 5, 6},
    startMinute: 0,
    durationMin: 420,
    repeatEveryMin: 0,
    enabled: true,
    label: '야간 안전모드 · 컴퓨터 사용 금지 시간 (00:00~07:00)',
    strictLock: true,
    syncToSixVpn: true,
  );

  static bool isSleepRule(ScheduledBreakRule rule) {
    if (!rule.enabled || !rule.strictLock || rule.silentBreak) return false;
    if (rule.durationMin <= 0) return false;
    if (rule.id == ScheduledBreakRule.kNightlySafeModeRuleId) return true;
    if (rule.durationMin >= 180) return true;
    final String lower = (rule.label ?? '').toLowerCase();
    return lower.contains('수면') ||
        lower.contains('야간') ||
        lower.contains('취침') ||
        lower.contains('안전모드') ||
        lower.contains('금지') ||
        lower.contains('sleep') ||
        lower.contains('night');
  }

  static List<ScheduledBreakRule> parseRulesJson(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return <ScheduledBreakRule>[defaultNightlyRule];
    }
    try {
      final Object? decoded = jsonDecode(rawJson);
      if (decoded is! List) return <ScheduledBreakRule>[defaultNightlyRule];
      final List<ScheduledBreakRule> parsed = decoded
          .map(ScheduledBreakRule.fromJson)
          .whereType<ScheduledBreakRule>()
          .toList();
      return parsed.isEmpty ? <ScheduledBreakRule>[defaultNightlyRule] : parsed;
    } catch (_) {
      return <ScheduledBreakRule>[defaultNightlyRule];
    }
  }

  /// Evaluates whether [now] falls inside an active sleep lock (`00:00–07:00`)
  /// or its 1.5-hour (`90`-minute) pre-sleep Slow Down window (`22:30–00:00`).
  static BedtimeSlowdownStatus evaluate({
    required List<ScheduledBreakRule> rules,
    required DateTime now,
    bool lockFeatureDisabled = false,
    ScheduledLockState? liveScheduledLock,
    int leadMinutes = kLeadMinutes,
  }) {
    if (lockFeatureDisabled) {
      return BedtimeSlowdownStatus.inactive;
    }

    if (liveScheduledLock != null &&
        liveScheduledLock.isEnforced &&
        liveScheduledLock.endsAt != null &&
        liveScheduledLock.endsAt!.isAfter(now)) {
      final DateTime sleepStart = liveScheduledLock.startedAt ?? now;
      final DateTime sleepEnd = liveScheduledLock.endsAt!;
      final int rem = sleepEnd.difference(now).inSeconds.clamp(0, 24 * 3600);
      return BedtimeSlowdownStatus(
        bedtimeSlowdownActive: true,
        preSleepSlowdownActive: false,
        sleepLockActive: true,
        phase: 'sleep_lock',
        leadMinutes: leadMinutes,
        ruleId:
            liveScheduledLock.ruleId ??
            ScheduledBreakRule.kNightlySafeModeRuleId,
        label: liveScheduledLock.label ?? defaultNightlyRule.label,
        slowdownStart: sleepStart.subtract(Duration(minutes: leadMinutes)),
        sleepStart: sleepStart,
        sleepEnd: sleepEnd,
        remainingSeconds: rem,
      );
    }

    BedtimeSlowdownStatus? preSleepMatch;

    for (final ScheduledBreakRule rule in rules) {
      if (!isSleepRule(rule)) continue;
      for (int dayOffset = -1; dayOffset <= 1; dayOffset++) {
        final DateTime occDay = DateTime(
          now.year,
          now.month,
          now.day + dayOffset,
        );
        final int weekdayZeroMon = occDay.weekday - 1;
        if (!rule.days.contains(weekdayZeroMon)) continue;
        if (rule.isSkippedOn(occDay)) continue;

        for (final int occStartMinute in rule.occurrenceStartMinutes()) {
          final DateTime sleepStart = DateTime(
            occDay.year,
            occDay.month,
            occDay.day,
          ).add(Duration(minutes: occStartMinute));
          final DateTime sleepEnd = sleepStart.add(
            Duration(minutes: rule.durationMin),
          );
          final DateTime slowdownStart = sleepStart.subtract(
            Duration(minutes: leadMinutes),
          );

          final bool isTemporarilyExempted =
              liveScheduledLock != null &&
              liveScheduledLock.isActive &&
              liveScheduledLock.temporaryRelease &&
              liveScheduledLock.ruleId == rule.id &&
              liveScheduledLock.startedAt == sleepStart &&
              liveScheduledLock.endsAt == sleepEnd;

          if (!now.isBefore(sleepStart) && now.isBefore(sleepEnd)) {
            if (!isTemporarilyExempted) {
              return BedtimeSlowdownStatus(
                bedtimeSlowdownActive: true,
                preSleepSlowdownActive: false,
                sleepLockActive: true,
                phase: 'sleep_lock',
                leadMinutes: leadMinutes,
                ruleId: rule.id,
                label: rule.label,
                slowdownStart: slowdownStart,
                sleepStart: sleepStart,
                sleepEnd: sleepEnd,
                remainingSeconds: sleepEnd
                    .difference(now)
                    .inSeconds
                    .clamp(0, 24 * 3600),
              );
            }
          } else if (!now.isBefore(slowdownStart) && now.isBefore(sleepStart)) {
            preSleepMatch ??= BedtimeSlowdownStatus(
              bedtimeSlowdownActive: true,
              preSleepSlowdownActive: true,
              sleepLockActive: false,
              phase: 'pre_sleep_slowdown',
              leadMinutes: leadMinutes,
              ruleId: rule.id,
              label: rule.label,
              slowdownStart: slowdownStart,
              sleepStart: sleepStart,
              sleepEnd: sleepEnd,
              remainingSeconds: sleepStart
                  .difference(now)
                  .inSeconds
                  .clamp(0, 24 * 3600),
            );
          }
        }
      }
    }

    return preSleepMatch ?? BedtimeSlowdownStatus.inactive;
  }

  /// Describes active or next upcoming sleep rule for Detox / cross-device sync.
  static Map<String, Object?> summarizeSleepSchedule(
    List<ScheduledBreakRule> rules, {
    int leadMinutes = kLeadMinutes,
  }) {
    final List<ScheduledBreakRule> sleepRules = rules
        .where(isSleepRule)
        .toList();
    if (sleepRules.isEmpty) {
      return <String, Object?>{
        'enabled': false,
        'leadMinutes': leadMinutes,
        'rules': const <Object?>[],
      };
    }
    return <String, Object?>{
      'enabled': true,
      'leadMinutes': leadMinutes,
      'rules': sleepRules.map((ScheduledBreakRule r) {
        final int slowdownStartMin = (r.startMinute - leadMinutes) % 1440;
        final int normalizedSlowdownStart = slowdownStartMin < 0
            ? slowdownStartMin + 1440
            : slowdownStartMin;
        return <String, Object?>{
          'id': r.id,
          'label': r.label,
          'days': r.days.toList()..sort(),
          'sleepStartMinute': r.startMinute,
          'sleepDurationMin': r.durationMin,
          'slowdownStartMinute': normalizedSlowdownStart,
          'slowdownLeadMinutes': leadMinutes,
          'strictLock': r.strictLock,
          'skipDates': r.skipDates.toList()..sort(),
        };
      }).toList(),
    };
  }
}

/// Runtime cache, projection writer, and transition notifier for bedtime Slow Down
/// and Pomodoro nightly sleep lock.
final class BedtimeSlowdownService {
  BedtimeSlowdownService._();
  static final BedtimeSlowdownService instance = BedtimeSlowdownService._();

  BedtimeSlowdownStatus _lastStatus = BedtimeSlowdownStatus.inactive;
  List<ScheduledBreakRule> _lastRules = <ScheduledBreakRule>[
    BedtimeSlowdownPolicy.defaultNightlyRule,
  ];
  DateTime? _lastProjectionWriteAt;
  bool _hasProjectedOnce = false;
  Future<void> _serial = Future<void>.value();

  BedtimeSlowdownStatus get currentStatus => _lastStatus;
  List<ScheduledBreakRule> get currentRules =>
      List<ScheduledBreakRule>.unmodifiable(_lastRules);

  Future<List<ScheduledBreakRule>> readSleepRules() async {
    if (!PomodoroBootstrap.isDbReady) {
      return _lastRules;
    }
    try {
      final String? raw = await SettingsService.instance.getString(
        SettingsService.kScheduledBreakRulesJson,
      );
      final List<ScheduledBreakRule> parsed =
          BedtimeSlowdownPolicy.parseRulesJson(raw);
      _lastRules = parsed;
      return parsed;
    } catch (_) {
      return _lastRules;
    }
  }

  Future<BedtimeSlowdownStatus> evaluateNow({
    DateTime? at,
    ScheduledLockState? scheduledLock,
    bool projectFiles = true,
  }) async {
    final DateTime now = at ?? DateTime.now();
    bool disabled = false;
    if (PomodoroBootstrap.isDbReady) {
      try {
        disabled = await SettingsService.instance.getBool(
          SettingsService.kLockFeatureDisabled,
          false,
        );
      } catch (_) {}
    }
    final List<ScheduledBreakRule> rules = await readSleepRules();
    final BedtimeSlowdownStatus next = BedtimeSlowdownPolicy.evaluate(
      rules: rules,
      now: now,
      lockFeatureDisabled: disabled,
      liveScheduledLock: scheduledLock,
    );
    await _recordAndNotifyIfChanged(
      next,
      now: now,
      projectFiles: projectFiles,
    );
    return next;
  }

  Future<void> publishFromPomodoro({
    required ScheduledLockState scheduledLock,
    required String timerPhase,
    required int timerRemainingSec,
    required bool timerPaused,
  }) async {
    final DateTime now = DateTime.now();
    bool disabled = false;
    if (PomodoroBootstrap.isDbReady) {
      try {
        disabled = await SettingsService.instance.getBool(
          SettingsService.kLockFeatureDisabled,
          false,
        );
      } catch (_) {}
    }
    final List<ScheduledBreakRule> rules = await readSleepRules();
    final BedtimeSlowdownStatus next = BedtimeSlowdownPolicy.evaluate(
      rules: rules,
      now: now,
      lockFeatureDisabled: disabled,
      liveScheduledLock: scheduledLock,
    );
    await _recordAndNotifyIfChanged(
      next,
      now: now,
      projectFiles: true,
      timerPhase: timerPhase,
      timerRemainingSec: timerRemainingSec,
      timerPaused: timerPaused,
    );
  }

  Future<void> _recordAndNotifyIfChanged(
    BedtimeSlowdownStatus next, {
    required DateTime now,
    required bool projectFiles,
    String timerPhase = 'idle',
    int timerRemainingSec = 0,
    bool timerPaused = false,
  }) async {
    final bool changed =
        !_hasProjectedOnce ||
        _lastStatus.bedtimeSlowdownActive != next.bedtimeSlowdownActive ||
        _lastStatus.sleepLockActive != next.sleepLockActive ||
        _lastStatus.phase != next.phase;
    _lastStatus = next;

    if (projectFiles &&
        Platform.isWindows &&
        (changed ||
            _lastProjectionWriteAt == null ||
            now.difference(_lastProjectionWriteAt!) >=
                const Duration(seconds: 5))) {
      _lastProjectionWriteAt = now;
      _hasProjectedOnce = true;
      await _writeProjectionsSerialized(
        next,
        now: now,
        timerPhase: timerPhase,
        timerRemainingSec: timerRemainingSec,
        timerPaused: timerPaused,
      );
    }

    if (changed) {
      AppLogger.instance.info(
        'bedtime_slowdown: phase=${next.phase} '
        'slowdown=${next.bedtimeSlowdownActive} '
        'sleepLock=${next.sleepLockActive} rule=${next.ruleId}',
      );
      if (Platform.isWindows) {
        BlockSyncService.instance.syncAppTargetsNow();
        UniversalBrowserBlockService.instance.scheduleSync(
          reason: 'bedtime_slowdown_transition',
        );
        ExtensionRulesSnapshotService.instance.scheduleWriteToChromePayload();
        unawaited(
          DetoxSlowdownSyncService.instance.syncNow(force: true),
        );
      }
    }
  }

  Future<void> _writeProjectionsSerialized(
    BedtimeSlowdownStatus status, {
    required DateTime now,
    required String timerPhase,
    required int timerRemainingSec,
    required bool timerPaused,
  }) {
    _serial = _serial.then((_) async {
      final String? localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.isEmpty) return;
      final String dir = p.join(localAppData, 'SixVPNBlocker');
      await Directory(dir).create(recursive: true);
      final int nowMs = now.toUtc().millisecondsSinceEpoch;

      final Map<String, Object?> nightLock = <String, Object?>{
        'authority': 'focusfense',
        'active': status.sleepLockActive,
        'ruleId': status.ruleId,
        'label': status.label,
        'phase': status.phase,
        'remainingSeconds': status.remainingSeconds,
        'bedtimeSlowdownActive': status.bedtimeSlowdownActive,
        'preSleepSlowdownActive': status.preSleepSlowdownActive,
        'slowdownStartIso': status.slowdownStart?.toUtc().toIso8601String(),
        'sleepStartIso': status.sleepStart?.toUtc().toIso8601String(),
        'sleepEndIso': status.sleepEnd?.toUtc().toIso8601String(),
        'nightLockEnforcedByFf': status.sleepLockActive,
        'updatedAtMs': nowMs,
      };
      await _writeAtomicJson(
        File(p.join(dir, 'pomodoro_night_lock_active.json')),
        nightLock,
      );

      final Map<String, Object?> unified = <String, Object?>{
        'authority': 'focusfense',
        'focusfenseConnected': true,
        'focusfenseProtectionEnabled': true,
        'pomodoroConnected': true,
        'phase': timerPhase,
        'paused': timerPaused,
        'remainingSeconds': timerRemainingSec,
        'scheduledLockActive': status.sleepLockActive,
        'scheduledLockRuleId': status.ruleId,
        'scheduledLockRemainingSeconds': status.remainingSeconds,
        'bedtimeSlowdownActive': status.bedtimeSlowdownActive,
        'preSleepSlowdownActive': status.preSleepSlowdownActive,
        'bedtimeSlowdownPhase': status.phase,
        'nightLockEnforcedByFf': status.sleepLockActive,
        'updatedAtMs': nowMs,
      };
      await _writeAtomicJson(
        File(p.join(dir, 'pomodoro_unified_state.json')),
        unified,
      );
    });
    return _serial;
  }

  static Future<void> _writeAtomicJson(
    File target,
    Map<String, Object?> payload,
  ) async {
    try {
      final File tmp = File('${target.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
        flush: true,
      );
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    } catch (_) {}
  }
}
