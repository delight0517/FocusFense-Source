/// A pure temporal tracker for user absence in Pomodoro sessions.
/// Does not perform I/O, timers, or state management; purely calculates 
/// presence states based on observed hardware/peer inputs.
class FocusAbsenceSample {
  final bool isAway;
  final Duration? completedAbsence;

  const FocusAbsenceSample({
    required this.isAway,
    this.completedAbsence,
  });
}

class FocusAbsenceTracker {
  final Duration awayThreshold;
  final Duration maxObservationGap;

  DateTime? _lastInputAt;
  DateTime? _lastObservedAt;

  bool? _previousPeerKnown;
  bool? _previousRemote;

  FocusAbsenceTracker({
    this.awayThreshold = const Duration(milliseconds: 300000),
    this.maxObservationGap = const Duration(milliseconds: 20000),
  }) {
    if (awayThreshold <= Duration.zero || maxObservationGap <= Duration.zero) {
      throw ArgumentError('Durations must be positive');
    }
  }

  void reset() {
    _lastInputAt = null;
    _lastObservedAt = null;

    _previousPeerKnown = null;
    _previousRemote = null;
  }

  FocusAbsenceSample observe({
    required DateTime now,
    required int? localIdleMs,
    int? peerIdleMs,
    bool eligible = true,
    bool remoteMirrored = false,
  }) {
    // 1. Eligibility validation
    if (localIdleMs == null || localIdleMs < 0 || !eligible) {
      reset();
      return const FocusAbsenceSample(isAway: false);
    }

    final bool peerKnown = peerIdleMs != null && peerIdleMs >= 0;

    // 2. Baseline reset conditions
    if (_lastObservedAt == null ||
        now.isBefore(_lastObservedAt!) ||
        now.difference(_lastObservedAt!).abs() > maxObservationGap ||
        (_previousPeerKnown != null && _previousPeerKnown != peerKnown) ||
        (_previousRemote != null && _previousRemote != remoteMirrored)) {
      _lastInputAt = now;
      _lastObservedAt = now;
  
      _previousPeerKnown = peerKnown;
      _previousRemote = remoteMirrored;
      return const FocusAbsenceSample(isAway: false);
    }

    if (remoteMirrored && !peerKnown) {
      reset();
      return const FocusAbsenceSample(isAway: false);
    }

    // 3. Effective Idle calculation
    final int effectiveIdle = peerKnown ? (localIdleMs < peerIdleMs ? localIdleMs : peerIdleMs) : localIdleMs;

    // 4. Duration safety check
    final Duration idleDuration = Duration(milliseconds: effectiveIdle);
    if (idleDuration.inMilliseconds != effectiveIdle) {
      reset();
      return const FocusAbsenceSample(isAway: false);
    }

    DateTime candidateInputAt;
    try {
      candidateInputAt = now.subtract(idleDuration);
    } catch (_) {
      reset();
      return const FocusAbsenceSample(isAway: false);
    }

    // 5. Baseline update and absence credit
    Duration? completed;
    if (_lastInputAt == null || candidateInputAt.isAfter(_lastInputAt!)) {
      if (!remoteMirrored) {
        final Duration absence = candidateInputAt.difference(_lastInputAt!);
        if (absence >= awayThreshold) {
          completed = absence;
        }
      }
      _lastInputAt = candidateInputAt;
    }

    // 6. Final State output
    final bool isAway = now.difference(_lastInputAt!) >= awayThreshold;

    _lastObservedAt = now;
    _previousPeerKnown = peerKnown;
    _previousRemote = remoteMirrored;

    return FocusAbsenceSample(
      isAway: isAway,
      completedAbsence: completed,
    );
  }
}
