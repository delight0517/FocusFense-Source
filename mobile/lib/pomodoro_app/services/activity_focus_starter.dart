/// Reconciles the peer before committing an input-qualified local start.
/// Concurrent input callbacks cannot create duplicate sessions.
bool activityInputIsVerified({
  required bool hooksInstalled,
  required bool hasObservedGenuineInput,
  required String inputSource,
}) =>
    hasObservedGenuineInput &&
    (hooksInstalled || inputSource == 'controller-input');

/// Ambiguous peer state cannot veto a start qualified by verified local input.
/// A current peer session is reconciled first and makes [timerIdle] false.
bool localActivityMayStartFocus({
  required bool timerIdle,
  required bool autoStartSuppressed,
}) =>
    timerIdle && !autoStartSuppressed;

class ActivityFocusStarter {
  bool _starting = false;

  Future<bool> start({
    required Future<void> Function() reconcileBeforeStart,
    required bool Function() canStart,
    required Future<void> Function() startFocus,
    required void Function() publish,
  }) async {
    if (_starting) return false;
    _starting = true;
    try {
      await reconcileBeforeStart();
      if (!canStart()) return false;
      await startFocus();
      publish();
      return true;
    } finally {
      _starting = false;
    }
  }
}

/// Logical transition clocks persist across restarts and do not advance when
/// the peer merely sends a heartbeat. Packet arrival and session start times
/// must not replace this ordering.
bool localFocusTransitionIsNewer({
  required int localChangedAtMs,
  required int remoteChangedAtMs,
}) =>
    localChangedAtMs > 0 &&
    remoteChangedAtMs > 0 &&
    localChangedAtMs > remoteChangedAtMs;
