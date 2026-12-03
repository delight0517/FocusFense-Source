/// Whether a duration has entered its final one-seventh window.
///
/// Use integer multiplication so durations not divisible by seven have a
/// deterministic boundary. For a 25-minute session, the window starts with
/// 214 seconds remaining (1500 / 7 rounded down).
bool isFinalOneSeventhWindow({
  required int totalSec,
  required int remainingSec,
}) => totalSec > 0 && remainingSec > 0 && remainingSec * 7 <= totalSec;

/// Whether the engine should retry a final-focus protection check.
///
/// Lock eligibility can be temporarily false (for example during a saved
/// input-release grace or selected-rest exemption). A false result must not
/// permanently mark the session as checked, or a later eligible state would
/// never latch the protected end window.
bool shouldRecheckFinalFocusProtection({
  required String? sessionId,
  required String? lastAttemptSessionId,
  required DateTime? lastAttemptAt,
  required DateTime now,
  required Duration retryInterval,
  bool force = false,
}) {
  if (force || sessionId != lastAttemptSessionId || lastAttemptAt == null) {
    return true;
  }
  final Duration elapsed = now.difference(lastAttemptAt);
  return elapsed.isNegative || elapsed >= retryInterval;
}

/// A manual action is blocked in the final-focus window or an active enforced
/// break handoff. System stops remain unaffected by this manual-action guard.
bool shouldBlockManualForcedLockAction({
  required bool userRequested,
  required bool protectionActive,
}) => userRequested && protectionActive;
