import 'scheduled_break_exception_policy.dart';

/// A recurring "정기 쉬는 시간" — an auto-break that fires at a fixed time of
/// day (and optionally repeats every N hours through the rest of the day),
/// independent of the normal focus/break Pomodoro cycle. e.g. "1시부터
/// 10분간 쉬고, 3시간마다 반복" -> startMinute=60 (01:00), durationMin=10,
/// repeatEveryMin=180 -> fires at 01:00, 04:00, 07:00, 10:00, ... through
/// the day, on every selected weekday.
class ScheduledBreakRule {
  static const String kNightlySafeModeRuleId = 'nightly_safe_mode_v1';

  const ScheduledBreakRule({
    required this.id,
    required this.days,
    required this.startMinute,
    required this.durationMin,
    required this.repeatEveryMin,
    this.enabled = true,
    this.label,
    this.strictLock = false,
    this.silentBreak = false,
    this.syncToSixVpn = false,
    this.source = 'local',
    this.skipDates = const <String>{},
  });

  final String id;

  /// 0=Mon..6=Sun (matches [NoLockSlot]'s day convention).
  final Set<int> days;
  final int startMinute;
  final int durationMin;

  /// 0 means "just once a day, at startMinute" — no repetition.
  final int repeatEveryMin;
  final bool enabled;

  /// Custom display label shown in [BreakView] instead of "쉬는 시간입니다" —
  /// used for "컴퓨터 사용 금지 시간" rules so the fullscreen block reads as a
  /// deliberate lockout, not a generic Pomodoro break. Null for a normal
  /// scheduled break.
  final String? label;

  /// Forces [KeyboardBlockService] strict lock for this occurrence
  /// regardless of the user's global `kBreakStrictLockEnabled` setting —
  /// "컴퓨터 사용 금지 시간" rules are meant to actually stick.
  final bool strictLock;

  /// "학원/공부 스케줄엔 빨간 잠금 화면 대신 조용히 쉬게 해달라" (2026-08-05 user
  /// request) — when true, occurrences of this rule skip the fullscreen red
  /// [BreakView] overlay entirely (the window stays in whatever mode it was
  /// in, just like a normal idle moment) and never install
  /// [KeyboardBlockService]'s strict lock, REGARDLESS of [strictLock] — a
  /// silent break has nothing to show a lock screen for. The break session
  /// itself (timer, stats, optional break music) still runs exactly as
  /// before; only the intrusive visual/keyboard-block is suppressed.
  final bool silentBreak;

  /// When true, this rule is pushed to the sibling 6VPN app so it also
  /// blocks (see SixVpnBridgeService.pushComputerBlockSchedule) — only
  /// offered in the UI when 6VPN is detected running.
  final bool syncToSixVpn;

  /// 'local': created in this app (may be pushed to 6VPN if syncToSixVpn).
  /// 'sixvpn': pulled from 6VPN (created there via chat) — read-only here,
  /// re-fetched on every sync rather than locally edited.
  final String source;

  /// Local calendar dates (`YYYY-MM-DD`) for which this recurring occurrence
  /// is skipped. This is additive to the recurring rule and syncs as data.
  final Set<String> skipDates;

  bool isSkippedOn(DateTime date) {
    final String key =
        '${date.year.toString().padLeft(4, '0')}-'
        '${date.month.toString().padLeft(2, '0')}-'
        '${date.day.toString().padLeft(2, '0')}';
    return skipDates.contains(key);
  }

  ScheduledBreakRule copyWith({
    bool? enabled,
    String? label,
    bool? strictLock,
    bool? silentBreak,
    bool? syncToSixVpn,
    String? source,
    Set<String>? skipDates,
  }) => ScheduledBreakRule(
    id: id,
    days: days,
    startMinute: startMinute,
    durationMin: durationMin,
    repeatEveryMin: repeatEveryMin,
    enabled: enabled ?? this.enabled,
    label: label ?? this.label,
    strictLock: strictLock ?? this.strictLock,
    silentBreak: silentBreak ?? this.silentBreak,
    syncToSixVpn: syncToSixVpn ?? this.syncToSixVpn,
    source: source ?? this.source,
    skipDates: skipDates ?? this.skipDates,
  );

  /// Every occurrence's start-minute (0-1439) on a day this rule is active,
  /// expanding [repeatEveryMin] from [startMinute] through the rest of the
  /// day. A single-element list when [repeatEveryMin] is 0.
  List<int> occurrenceStartMinutes() {
    if (repeatEveryMin <= 0) return <int>[startMinute];
    final List<int> out = <int>[];
    int m = startMinute;
    while (m < 1440) {
      out.add(m);
      m += repeatEveryMin;
    }
    return out;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'days': days.toList(),
    'startMinute': startMinute,
    'durationMin': durationMin,
    'repeatEveryMin': repeatEveryMin,
    'enabled': enabled,
    'label': label,
    'strictLock': strictLock,
    'silentBreak': silentBreak,
    'syncToSixVpn': syncToSixVpn,
    'source': source,
    'skipDates': skipDates.toList()..sort(),
  };

  /// Same reasoning as [TimerEngine.kMaxScheduledLockDurationSec]
  /// (2026-07-28 user report of a "1180시간" block, later tightened after a
  /// second "대낮에 8시간 블락" report) but at the data layer: a corrupted or
  /// badly-synced (e.g. from 6VPN) rule should never even be able to PARSE
  /// into an insane duration in the first place, rather than relying
  /// solely on the runtime choke point to catch it later. Kept in sync
  /// with TimerEngine's 7h scheduled-lock ceiling (was 8h, tightened to
  /// match exactly — a rule that parses successfully should never need the
  /// runtime check to further correct it).
  static const int _kMaxDurationMin = 7 * 60;

  static ScheduledBreakRule? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      final Object? daysRaw = raw['days'];
      if (daysRaw is! List) return null;
      final int rawDurationMin = (raw['durationMin'] as num).toInt();
      final int rawRepeatEveryMin =
          (raw['repeatEveryMin'] as num?)?.toInt() ?? 0;
      final int rawStartMinute = (raw['startMinute'] as num).toInt();
      return ScheduledBreakRule(
        id: raw['id'] as String,
        days: daysRaw.map((Object? e) => (e as num).toInt()).toSet(),
        startMinute: rawStartMinute.clamp(0, 1439),
        durationMin: rawDurationMin.clamp(1, _kMaxDurationMin),
        repeatEveryMin: rawRepeatEveryMin.clamp(0, 1440),
        enabled: raw['enabled'] as bool? ?? true,
        label: raw['label'] as String?,
        strictLock: raw['strictLock'] as bool? ?? false,
        silentBreak: raw['silentBreak'] as bool? ?? false,
        syncToSixVpn: raw['syncToSixVpn'] as bool? ?? false,
        source: raw['source'] as String? ?? 'local',
        skipDates: (raw['skipDates'] is List)
            ? (raw['skipDates'] as List)
                  .whereType<String>()
                  .where(
                    (String value) => parseScheduledBreakDate(value) != null,
                  )
                  .toSet()
            : const <String>{},
      );
    } catch (_) {
      return null;
    }
  }
}
