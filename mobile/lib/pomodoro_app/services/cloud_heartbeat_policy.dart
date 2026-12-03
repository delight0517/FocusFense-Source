/// Whether a periodic cloud heartbeat may be sent without exceeding its
/// minimum interval. The first heartbeat is always allowed.
bool cloudHeartbeatIsDue({
  required DateTime? lastAttemptAt,
  required DateTime now,
  required Duration interval,
}) => lastAttemptAt == null || now.difference(lastAttemptAt) >= interval;

/// Activity belongs to the authenticated session in which it was observed.
/// Neither a running countdown nor an unavailable/injected-input fallback is
/// evidence that somebody is awake. Keep the existing presence wire shape.
Map<String, Object?> cloudPresenceForAccount({
  required Object? rawPresence,
  required int notBeforeEpochMs,
}) {
  if (rawPresence is Map) {
    final source = rawPresence['source'];
    final at = rawPresence['lastHumanInputAt'];
    if ((source == 'physical-input' || source == 'controller-input') &&
        at is num &&
        at.isFinite &&
        at % 1 == 0 &&
        at > 0 &&
        at >= notBeforeEpochMs) {
      return <String, Object?>{
        'source': source,
        'lastHumanInputAt': at.toInt(),
      };
    }
  }
  return <String, Object?>{'source': 'unavailable'};
}

/// Reuse the normal sync loop, but publish new human activity promptly in
/// every timer phase. Event time must be fresh; packet time cannot refresh it.
bool cloudActivityRefreshIsDue({
  required Object? rawPresence,
  required int? lastPublishedHumanInputAtMs,
  required DateTime? lastAttemptAt,
  required DateTime now,
  required Duration interval,
}) {
  final presence = cloudPresenceForAccount(
    rawPresence: rawPresence,
    notBeforeEpochMs: 0,
  );
  final at = presence['lastHumanInputAt'];
  if (at is! int ||
      at > now.millisecondsSinceEpoch ||
      now.millisecondsSinceEpoch - at >
          const Duration(minutes: 2).inMilliseconds ||
      (lastPublishedHumanInputAtMs != null &&
          at <= lastPublishedHumanInputAtMs)) {
    return false;
  }
  return cloudHeartbeatIsDue(
    lastAttemptAt: lastAttemptAt,
    now: now,
    interval: interval,
  );
}
