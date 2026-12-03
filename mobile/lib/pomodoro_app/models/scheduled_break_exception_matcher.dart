import 'scheduled_break_rule.dart';

/// Identifies the exact locally-started scheduled occurrence a one-date skip
/// is allowed to cancel. It cannot match a mirrored/manual break or a
/// different date, rule label, duration, or scheduled start.
bool matchesScheduledBreakExceptionOccurrence({
  required ScheduledBreakRule rule,
  required DateTime exceptionDate,
  required String? activeLabel,
  required DateTime? activeStartedAt,
  required int activeDurationSec,
  required bool remoteMirrored,
}) {
  if (!rule.enabled ||
      remoteMirrored ||
      activeLabel == null ||
      activeLabel != rule.label ||
      activeStartedAt == null ||
      activeDurationSec != rule.durationMin * 60) {
    return false;
  }
  final DateTime localStart = activeStartedAt.toLocal();
  if (localStart.year != exceptionDate.year ||
      localStart.month != exceptionDate.month ||
      localStart.day != exceptionDate.day) {
    return false;
  }
  for (final int startMinute in rule.occurrenceStartMinutes()) {
    final DateTime expected = DateTime(
      exceptionDate.year,
      exceptionDate.month,
      exceptionDate.day,
      startMinute ~/ 60,
      startMinute % 60,
    );
    if (localStart.difference(expected).abs() <= const Duration(minutes: 2)) {
      return true;
    }
  }
  return false;
}
