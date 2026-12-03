/// Count only adjacent, fresh foreground observations. Sleep/offline time is
/// never invented as rest, and a restart cannot replay an old rest interval.
class RestActivityClock {
  RestActivityClock();
  String? owner;
  DateTime? lastObserved;
  int elapsedMs = 0;
  int get elapsedSec => elapsedMs ~/ 1000;
  void observe({
    required bool active,
    required String? account,
    required DateTime now,
  }) {
    if (!active || account == null) {
      owner = null;
      lastObserved = null;
      elapsedMs = 0;
      return;
    }
    final gap = lastObserved == null
        ? -1
        : now.difference(lastObserved!).inMilliseconds;
    if (owner != account || gap < 0 || gap > 15000) {
      elapsedMs = 0;
    } else {
      elapsedMs += gap;
    }
    owner = account;
    lastObserved = now;
  }

  Map<String, Object?> toJson() => {
    'owner': owner,
    'observedAt': lastObserved?.toUtc().toIso8601String(),
    'elapsedMs': elapsedMs,
  };
  void restore(Object? raw, String? account, DateTime now) {
    if (raw is! Map || account == null || raw['owner'] != account) return;
    final at = DateTime.tryParse('${raw['observedAt']}');
    final elapsed = raw['elapsedMs'];
    if (at == null || elapsed is! int || elapsed < 0 || elapsed > 86400000)
      return;
    final gap = now.difference(at).inMilliseconds;
    if (gap < 0 || gap > 15000) return;
    owner = account;
    lastObserved = at;
    elapsedMs = elapsed;
  }
}
