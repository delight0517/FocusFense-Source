/// Combines the last user activity observed by this device and its paired
/// device. A fresh activity signal from either side means the shared user is
/// active; missing, malformed, or implausibly future peer timestamps do not.
class SharedPresencePolicy {
  const SharedPresencePolicy._();

  /// Allow small clock skew, but reject timestamps that are too far ahead to
  /// be a credible activity event. Normal sync should use corrected UTC time.
  static const int maxFutureSkewMs = 2 * 60 * 1000;

  static int? peerIdleMs({
    required Object? rawPresence,
    required int nowEpochMs,
    required String localDeviceId,
    required String? peerDeviceId,
  }) {
    if (peerDeviceId == null ||
        peerDeviceId.isEmpty ||
        peerDeviceId == localDeviceId) {
      return null;
    }
    if (rawPresence is! Map) return null;
    final Object? source = rawPresence['source'];
    if (source != 'physical-input' &&
        source != 'controller-input' &&
        !(source == 'pomodoro-app-use' &&
            rawPresence['userInitiated'] == true)) {
      return null;
    }
    final Object? rawAt = rawPresence['lastHumanInputAt'];
    if (rawAt is! num) return null;
    final int lastActivityAt = rawAt.toInt();
    if (lastActivityAt <= 0 || lastActivityAt > nowEpochMs + maxFutureSkewMs) {
      return null;
    }
    return (nowEpochMs - lastActivityAt).clamp(0, 1 << 62);
  }

  /// The shared idle duration is the younger (smaller) of the two devices'
  /// inactivity durations. `null` means the peer has no usable activity
  /// sample and therefore cannot keep the shared timer alive.
  static int effectiveIdleMs({
    required int localIdleMs,
    required int? peerIdleMs,
  }) {
    final int safeLocalIdleMs = localIdleMs < 0 ? 0 : localIdleMs;
    if (peerIdleMs == null || peerIdleMs < 0) return safeLocalIdleMs;
    return safeLocalIdleMs < peerIdleMs ? safeLocalIdleMs : peerIdleMs;
  }

  static bool anyDeviceActive({
    required int localIdleMs,
    required int? peerIdleMs,
    required int thresholdMs,
  }) =>
      effectiveIdleMs(localIdleMs: localIdleMs, peerIdleMs: peerIdleMs) <
      thresholdMs;

  /// Only a positively identified user Stop is unconditional. Missing and
  /// unknown reasons from older peers are ambiguous and must not stop a timer.
  static bool shouldApplyRemoteIdle({
    required String? stopReason,
    required int localIdleMs,
    required int? peerIdleMs,
    required int autoIdleThresholdMs,
  }) {
    if (stopReason == 'user') return true;
    if (stopReason != 'auto-idle' && stopReason != 'automatic') return false;
    return effectiveIdleMs(localIdleMs: localIdleMs, peerIdleMs: peerIdleMs) >=
        autoIdleThresholdMs;
  }
}

/// Tracks XInput packet numbers independently for each controller slot.
/// The initial neutral sample is only a baseline; a connected controller
/// already held/deflected on first sample counts as activity.
class XInputPacketTracker {
  final Map<int, int> _lastPacketByController = <int, int>{};

  bool observe({
    required int controllerIndex,
    required int? packetNumber,
    required bool hasActiveState,
  }) {
    if (packetNumber == null) {
      _lastPacketByController.remove(controllerIndex);
      return false;
    }
    final int? previous = _lastPacketByController[controllerIndex];
    _lastPacketByController[controllerIndex] = packetNumber;
    return previous == null ? hasActiveState : previous != packetNumber;
  }

  void reset() => _lastPacketByController.clear();
}
