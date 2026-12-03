import 'shared_presence_policy.dart';

/// Returns whether an asynchronous idle-pause decision still belongs to the
/// same local focus session after its awaits have completed.
bool shouldCommitIdlePause({
  required bool isFocusRunning,
  required String? currentSessionId,
  required String? expectedSessionId,
  required bool isPaused,
  required bool remoteMirrored,
  bool remoteIdleConfirmed = false,
}) =>
    isFocusRunning &&
    currentSessionId != null &&
    currentSessionId == expectedSessionId &&
    !isPaused &&
    (!remoteMirrored || remoteIdleConfirmed);

/// A mirrored session represents active Pomodoro use on a paired device and
/// must never be abandoned by this device's presence guard. Local inactivity
/// alone is expected while the user works on the peer device.
bool shouldCommitIdleAbandon({
  required bool isFocusRunning,
  required String? currentSessionId,
  required String? expectedSessionId,
  required bool remoteMirrored,
  required int localIdleMs,
  required int? peerIdleMs,
  required int thresholdMs,
}) {
  if (!isFocusRunning ||
      currentSessionId == null ||
      currentSessionId != expectedSessionId ||
      thresholdMs <= 0) {
    return false;
  }
  if (remoteMirrored) return false;
  return SharedPresencePolicy.effectiveIdleMs(
        localIdleMs: localIdleMs,
        peerIdleMs: peerIdleMs,
      ) >=
      thresholdMs;
}
