/// Shared Mac/Windows wire clock. Heartbeat/generatedAt is never a transition.
class TimerLogicalClock {
  const TimerLogicalClock(this.updatedAtMs, this.updatedBy);
  final int updatedAtMs;
  final String updatedBy;

  factory TimerLogicalClock.fromSnapshot(Map<String, Object?> snapshot) {
    final raw = snapshot['timer'];
    final timer = raw is Map ? raw : snapshot;
    int positive(Object? value) {
      final number = value is num ? value : num.tryParse('$value');
      return number != null && number.isFinite && number > 0
          ? number.toInt()
          : 0;
    }
    final candidates = <(Object?, Object?)>[
      (snapshot['timerLogicalUpdatedAtMs'], snapshot['timerLogicalUpdatedBy']),
      (timer['timerLogicalUpdatedAtMs'], timer['timerLogicalUpdatedBy']),
      (snapshot['timerUpdatedAt'], snapshot['timerUpdatedBy']),
      (timer['updatedAt'], timer['updatedBy']),
    ];
    for (final (at, by) in candidates) {
      final timestamp = positive(at);
      if (timestamp > 0) {
        final author = by is String ? by.trim() : '';
        return TimerLogicalClock(timestamp,
            author.isNotEmpty ? author : '${snapshot['deviceId'] ?? ''}');
      }
    }
    return const TimerLogicalClock(0, '');
  }
}
