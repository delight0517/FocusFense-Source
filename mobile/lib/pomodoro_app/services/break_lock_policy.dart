/// Resolves whether a break should install the strict keyboard lock.
/// A resolved Everytime Reminder class interval always wins over a scheduled
/// break's force-lock override; cancelled classes are absent from that cache.
bool shouldEngageStrictLockForBreak({
  required bool silentBreak,
  required bool duringClass,
  required bool forceStrictLockOverride,
  required bool normalStrictLockAllowed,
}) {
  return !silentBreak &&
      !duringClass &&
      (forceStrictLockOverride || normalStrictLockAllowed);
}

/// New per-course break-lock exemptions apply to ordinary breaks and wake locks
/// during active class intervals/preparation. Keep named scheduled locks
/// above this newer exemption contract unless specifically exempted.
bool shouldApplyExplicitClassBreakLockExemption({
  required bool hasExplicitIntervals,
  required bool intervalActive,
  required bool forcedScheduledLock,
  required bool forcedWakeLock,
}) =>
    intervalActive &&
    (!hasExplicitIntervals || !forcedScheduledLock);

/// An async lock-policy check may finish after the break that started it has
/// ended or been replaced. Only reinstall the keyboard hook if that exact
/// break is still running with time left.
bool shouldReinstallBreakLock({
  required String? expectedSessionId,
  required String? currentSessionId,
  required bool breakRunning,
  required bool paused,
  required int remainingSec,
}) =>
    expectedSessionId != null &&
    currentSessionId == expectedSessionId &&
    breakRunning &&
    !paused &&
    remainingSec > 0;
