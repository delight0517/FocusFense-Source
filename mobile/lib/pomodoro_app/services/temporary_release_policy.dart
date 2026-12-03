/// Reinstall strict input blocking only when the exact break that issued the
/// release lease is still active and policy still requires a lock.
Future<bool> shouldReinstallStrictLockAfterTemporaryRelease({
  required String? releasedSessionId,
  required String? currentSessionId,
  required bool phaseIsBreak,
  required bool isPaused,
  required int remainingSec,
  required Future<bool> Function() policyStillRequiresLock,
}) async {
  if (releasedSessionId == null ||
      !phaseIsBreak ||
      isPaused ||
      remainingSec <= 0 ||
      currentSessionId != releasedSessionId) {
    return false;
  }
  return policyStillRequiresLock();
}

enum RestoredTemporaryReleaseAction {
  restoreLease,
  installStrictLock,
  leaveUnlocked,
}

/// Choose lease restoration before asking the normal lock policy. The policy
/// intentionally returns false while a persisted lease is active, so calling
/// it first would skip registering the lease expiry after process restart.
Future<RestoredTemporaryReleaseAction> resolveRestoredTemporaryReleaseAction({
  required int untilMs,
  required int nowMs,
  required Future<bool> Function() policyRequiresLock,
}) async {
  if (untilMs > nowMs) return RestoredTemporaryReleaseAction.restoreLease;
  return await policyRequiresLock()
      ? RestoredTemporaryReleaseAction.installStrictLock
      : RestoredTemporaryReleaseAction.leaveUnlocked;
}
