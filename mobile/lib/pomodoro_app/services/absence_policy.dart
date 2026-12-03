/// Whether a continuous away interval already covers the rest required by
/// the active timer. This is independent of strict/forced lock policy.
bool shouldResetAfterAbsence({
  required bool isIdle,
  required Duration absence,
  required Duration effectiveBreak,
}) => !isIdle && effectiveBreak > Duration.zero && absence >= effectiveBreak;
