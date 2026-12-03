import 'dart:async';

import '../models/duration_override_rule.dart';
import 'app_logger.dart';
import 'duration_override_service.dart';
import 'notification_service.dart';

/// Polls once every 20s for a [DurationOverrideRule] whose [DurationOverrideRule.autoStart]
/// is on and whose window just began — fires [onShouldStartFocus] exactly
/// once per (rule, day) if the app is currently idle. 2026-07-29 user
/// request: "학원 스케줄 16:00~19:00, 50분 집중/10분 휴식을 16:00에 자동으로
/// 시작" — the window's own focus/break minutes (already read every time a
/// session starts via [TimerEngine._effectiveFocusDurationSec]) then drive
/// the normal focus->break->focus cascade through the rest of the window
/// with no further special-casing: a 3-hour window at 50/10 naturally
/// produces exactly 3 reps, ending exactly at the window's close.
///
/// Deliberately does NOT auto-start if a session is already running (never
/// interrupts real progress just because a schedule window opened) and
/// never auto-STOPS anything at the window's end either — the in-flight
/// session (or break) simply finishes on its own normal duration, and
/// whatever starts next reads the normal 일반 모드 default once the window
/// has closed. Same plain-singleton shape as [ScheduledBreakWatcher]/
/// [AutoTimerService], wired straight from main.dart.
class DurationOverrideAutoStartWatcher {
  DurationOverrideAutoStartWatcher._();
  static final DurationOverrideAutoStartWatcher instance = DurationOverrideAutoStartWatcher._();

  static const Duration kPollInterval = Duration(seconds: 20);

  Timer? _pollTimer;
  void Function()? _onShouldStartFocus;
  bool Function()? _isIdle;
  final Set<String> _firedThisRun = <String>{};
  String? _prunedDateKey;

  void start({
    required void Function() onShouldStartFocus,
    required bool Function() isIdle,
  }) {
    _onShouldStartFocus = onShouldStartFocus;
    _isIdle = isIdle;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(kPollInterval, (_) => _tick());
  }

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _tick() async {
    final void Function()? onShouldStartFocus = _onShouldStartFocus;
    final bool Function()? isIdle = _isIdle;
    if (onShouldStartFocus == null || isIdle == null) return;
    if (!isIdle()) return; // never interrupt an already-running session

    final DateTime now = DateTime.now();
    _pruneIfNewDay(now);

    final List<DurationOverrideRule> rules = await DurationOverrideService.readRulesStatic();
    final int today = now.weekday - 1; // 1=Mon..7=Sun -> 0=Mon..6=Sun
    final int nowMin = now.hour * 60 + now.minute;

    for (final DurationOverrideRule rule in rules) {
      // rule.day == null means "every day" (2026-08-07, day-agnostic rules).
      if (!rule.autoStart || (rule.day != null && rule.day != today)) continue;
      // A short window (poll-interval-sized) right at startMinute — matches
      // ScheduledBreakWatcher's own occurrence-catch approach.
      if (nowMin < rule.startMinute || nowMin > rule.startMinute + 1) continue;
      final String key = '${rule.id}_${_dateKey(now)}';
      if (_firedThisRun.contains(key)) continue;
      _firedThisRun.add(key);
      AppLogger.instance.info(
        'duration_override_autostart: firing rule ${rule.id} (day=$today, startMinute=${rule.startMinute}, '
        'focusMin=${rule.focusMin}, breakMin=${rule.breakMin})',
      );
      NotificationService.instance.show(
        '스케줄 시작 · ${rule.focusMin}분 집중',
        '${_fmtTime(rule.startMinute)}~${_fmtTime(rule.endMinute)} 동안 ${rule.focusMin}분/${rule.breakMin}분으로 자동 진행됩니다',
      );
      onShouldStartFocus();
      return; // one trigger per tick is enough even if multiple rules overlap
    }
  }

  String _fmtTime(int m) {
    final int hh = (m == 1440 ? 24 : m ~/ 60);
    final int mm = m == 1440 ? 0 : m % 60;
    return '${hh.toString().padLeft(2, '0')}:${mm.toString().padLeft(2, '0')}';
  }

  void _pruneIfNewDay(DateTime now) {
    final String key = _dateKey(now);
    if (_prunedDateKey == key) return;
    _prunedDateKey = key;
    _firedThisRun.removeWhere((String k) => !k.endsWith('_$key'));
  }

  String _dateKey(DateTime d) => '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';
}
