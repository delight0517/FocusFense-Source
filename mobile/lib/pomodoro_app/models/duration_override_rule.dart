/// One recurring weekly time window where the focus/break durations differ
/// from the normal "일반 모드" default (e.g. "저녁 8시~11시엔 50분 집중/10분
/// 휴식으로" while every other time stays 25/5). Same day/startMinute/
/// endMinute shape as [NoLockSlot] so the two schedule concepts (and their
/// editors) stay directly comparable.
class DurationOverrideRule {
  const DurationOverrideRule({
    required this.id,
    required this.day,
    required this.startMinute,
    required this.endMinute,
    required this.focusMin,
    required this.breakMin,
    this.autoStart = false,
    this.source = 'local',
  });

  final String id;
  /// 0=Mon..6=Sun, or `null` meaning "every day" (2026-08-07, added ahead of
  /// Mac's `timeOverrides` request — Mac's own override slots have no
  /// day-of-week concept, they just always apply daily. Backward compatible:
  /// every existing rule already has a concrete `day`, so this is additive —
  /// `null` only shows up for rules explicitly created as day-agnostic).
  final int? day;
  final int startMinute; // 0..1440
  final int endMinute; // 0..1440 (1440 = end of day; end < start means overnight)
  final int focusMin;
  final int breakMin;
  /// 'local': created on this device. 'remote': pulled from the other
  /// device's sync snapshot (2026-07-29 user request: "스케줄은 둘 다 완전히
  /// 동기화가 되어야 돼" — a schedule set up on one device should show up on
  /// the other too). Same [ScheduledBreakRule.source] convention — lets
  /// [DurationOverrideService.applyFromSync] replace only the remote-tagged
  /// subset on each sync, never touching rules the user created locally on
  /// THIS device.
  final String source;
  /// "16:00에 자동으로 집중 시작" (2026-07-29 user request: 학원 스케줄처럼
  /// 창 시작 시각에 맞춰 첫 집중 세션이 저절로 시작되길 원함). Only fires when
  /// currently idle — see [DurationOverrideAutoStartWatcher]. The window's
  /// OWN focus/break minutes (this rule's [focusMin]/[breakMin]) then take
  /// over the normal focus->break->focus cascade for the rest of the window
  /// with no further special-casing needed — a 3-hour window with 50/10
  /// naturally produces exactly 3 reps.
  final bool autoStart;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'day': day,
        'startMinute': startMinute,
        'endMinute': endMinute,
        'focusMin': focusMin,
        'breakMin': breakMin,
        'autoStart': autoStart,
        'source': source,
      };

  // Defense-in-depth clamp (2026-07-28, "대낮에 8시간 블락" incident follow-up):
  // this had NO ceiling at all before — unlike ScheduledBreakRule's
  // equivalent guard, a corrupted breakMin here would parse straight
  // through unchecked. TimerEngine._sanitizeBreakDurationSec already
  // catches an insane value at the runtime choke point (casual breaks
  // capped at 1h there), but the data layer shouldn't rely solely on the
  // runtime check either — same reasoning as ScheduledBreakRule. Focus
  // sessions aren't "locks" in the same sense, so given a generous but
  // still sane ceiling (4h) rather than reusing the break ceilings.
  static const int _kMaxFocusMin = 4 * 60;
  static const int _kMaxBreakMin = 60;

  static DurationOverrideRule? fromJson(Object? v) {
    if (v is! Map) return null;
    final Object? id = v['id'];
    final Object? day = v['day']; // null (or absent) = every day, see field doc
    final Object? start = v['startMinute'];
    final Object? end = v['endMinute'];
    final Object? focusMin = v['focusMin'];
    final Object? breakMin = v['breakMin'];
    if (id is! String ||
        (day != null && day is! int) ||
        start is! int ||
        end is! int ||
        focusMin is! int ||
        breakMin is! int) {
      return null;
    }
    return DurationOverrideRule(
      id: id,
      day: day as int?,
      startMinute: start.clamp(0, 1440),
      endMinute: end.clamp(0, 1440),
      focusMin: focusMin.clamp(1, _kMaxFocusMin),
      breakMin: breakMin.clamp(1, _kMaxBreakMin),
      autoStart: v['autoStart'] == true, // missing (old rules) -> false, backward compatible
      source: v['source'] as String? ?? 'local',
    );
  }
}
