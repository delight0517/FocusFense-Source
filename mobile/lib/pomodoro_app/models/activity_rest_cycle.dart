/// A real rest begins with observed activity and keeps its original deadline

/// after that activity ends. This is separate from measured game usage.

class ActivityRestCycle {

  String? owner;

  int? startedAtMs;

  int? endsAtMs;

  int? observedAtMs;

  int? activeStartedAtMs;

  bool wasActive = false;



  int remainingSeconds(DateTime now) {

    final delta = (endsAtMs ?? 0) - now.millisecondsSinceEpoch;

    return delta > 0 ? (delta + 999) ~/ 1000 : 0;

  }



  void clear() {

    owner = null;

    startedAtMs = endsAtMs = observedAtMs = null;

    wasActive = false;

  }



  void observe({

    required bool active,

    required String account,

    required int requiredSeconds,

    required DateTime now,

  }) {

    final stamp = now.millisecondsSinceEpoch;

    if (owner != account || (startedAtMs != null && stamp < startedAtMs!))

      clear();

    if (active && !wasActive && remainingSeconds(now) == 0) clear();

    if (active &&

        startedAtMs == null &&

        requiredSeconds > 0 &&

        requiredSeconds <= 86400) {

      owner = account;

      startedAtMs = stamp;

      endsAtMs = stamp + requiredSeconds * 1000;

      activeStartedAtMs = stamp;

    }

    // False-start protection: if game was active for under 120s and then closed,

    // do not burn the user's rest period. Clear immediately.

    if (!active && wasActive) {

      final activeDurMs = activeStartedAtMs != null ? (stamp - activeStartedAtMs!) : 0;

      if (activeDurMs < 120000) {

        clear();

        return;

      }

    }

    if (!active && remainingSeconds(now) == 0) {

      clear();

      return;

    }

    observedAtMs = stamp;

    wasActive = active;

  }



  Map<String, Object?> toJson() => {

    'schemaVersion': 1,

    'owner': owner,

    'startedAtMs': startedAtMs,

    'endsAtMs': endsAtMs,

    'observedAtMs': observedAtMs,

    'wasActive': wasActive,

  };



  void restore(Object? raw, String account, DateTime now) {

    clear();

    if (raw is! Map || raw['schemaVersion'] != 1 || raw['owner'] != account)

      return;

    final start = raw['startedAtMs'],

        end = raw['endsAtMs'],

        observed = raw['observedAtMs'];

    if (start is! int ||

        end is! int ||

        observed is! int ||

        end <= start ||

        end - start > 86400000 ||

        now.millisecondsSinceEpoch < start ||

        observed < start)

      return;

    final gap = now.millisecondsSinceEpoch - observed;

    if (gap < 0) return;

    // A brief app restart during a completed ongoing game is not a new rest.

    final freshOngoing = raw['wasActive'] == true && gap <= 15000;

    if (end <= now.millisecondsSinceEpoch && !freshOngoing) return;

    owner = account;

    startedAtMs = start;

    endsAtMs = end;

    observedAtMs = observed;

    wasActive = raw['wasActive'] == true;

  }

}

