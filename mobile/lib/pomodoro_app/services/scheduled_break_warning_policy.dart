import '../models/scheduled_break_rule.dart';

const int scheduledBreakMercyMinutes = 20;

/// Long scheduled rests and sleep/night blocks get a pre-boundary safe-time
/// window so users can adjust settings before lock enforcement starts.
bool scheduledBreakRequiresMercy(ScheduledBreakRule rule) {
  final String identity = '${rule.id} ${rule.label ?? ''}'.toLowerCase();
  final bool sleepOrNight =
      rule.id == ScheduledBreakRule.kNightlySafeModeRuleId ||
      RegExp(r'sleep|night|수면|취침|야간|밤').hasMatch(identity) ||
      rule.occurrenceStartMinutes().any(
        (int minute) => minute >= 22 * 60 || minute < 6 * 60,
      );
  return rule.durationMin >= 60 || sleepOrNight;
}

/// Starts the editable pre-lock window [scheduledBreakMercyMinutes] before
/// [occurrence] so strict scheduled locks begin immediately at [occurrence].
DateTime scheduledBreakSafeTimeStart(
  ScheduledBreakRule rule,
  DateTime occurrence,
) => scheduledBreakRequiresMercy(rule)
    ? occurrence.subtract(const Duration(minutes: scheduledBreakMercyMinutes))
    : occurrence;

/// Effective enforcement begins immediately at the rule's [occurrence]
/// (e.g. 00:00:00 for 00:00–07:00), with no post-boundary grace delay.
DateTime scheduledBreakEffectiveStart(
  ScheduledBreakRule rule,
  DateTime occurrence,
) => occurrence;

int scheduledBreakWarningLeadMinutes(ScheduledBreakRule rule) =>
    rule.strictLock ? 15 : 5;

/// Uses a one-minute window so the 20-second watcher can deliver one warning
/// even when a tick lands slightly late. Callers deduplicate by occurrence.
bool shouldWarnScheduledBreakNow({
  required DateTime now,
  required DateTime occurrence,
  required ScheduledBreakRule rule,
}) {
  final int leadMinutes = scheduledBreakWarningLeadMinutes(rule);
  final int remainingSeconds = occurrence.difference(now).inSeconds;
  return remainingSeconds >= (leadMinutes - 1) * 60 &&
      remainingSeconds <= leadMinutes * 60;
}
