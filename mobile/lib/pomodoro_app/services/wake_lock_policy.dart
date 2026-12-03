import 'dart:convert';

import 'wake_account_cycle.dart';

const wakeLockReconciledFirstUseSource = 'windows-first-use-reconciled';
const wakeLockTemporaryMorningBootSource = 'temporary-morning-boot';
const wakeLockTemporaryMorningResumeSource = 'temporary-morning-resume';
const wakeLockTemporaryMorningCrossDeviceSource =
    'temporary-morning-cross-device';

bool isTemporaryMorningWakeSource(String? source) =>
    source == wakeLockTemporaryMorningBootSource ||
    source == wakeLockTemporaryMorningResumeSource ||
    source == wakeLockTemporaryMorningCrossDeviceSource;

/// Legacy eligibility arithmetic retained for existing policy fixtures. The
/// production WakeLockService no longer treats boot/resume as wake authority.
bool qualifiesTemporaryMorningBoot({
  required int bootAtMs,
  required int nowMs,
}) {
  if (bootAtMs <= 0 || bootAtMs > nowMs) return false;
  final boot = DateTime.fromMillisecondsSinceEpoch(bootAtMs);
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  if (boot.year != now.year || boot.month != now.month || boot.day != now.day) {
    return false;
  }
  final minuteOfDay = boot.hour * 60 + boot.minute;
  return minuteOfDay >= 5 * 60 && minuteOfDay < 12 * 60;
}

bool qualifiesTemporaryMorningResume({
  required int resumeAtMs,
  required int nowMs,
}) => qualifiesTemporaryMorningBoot(bootAtMs: resumeAtMs, nowMs: nowMs);

bool canRearmAfterExpiredWakeLock({
  required int wakeAtMs,
  required int previousWakeAtMs,
  required int previousDeadlineMs,
  required int nowMs,
}) =>
    wakeAtMs > previousWakeAtMs &&
    previousDeadlineMs > 0 &&
    wakeAtMs > previousDeadlineMs &&
    previousDeadlineMs <= nowMs &&
    wakeLockDay(wakeAtMs) == wakeLockDay(nowMs);

int? temporaryMorningStartAt({
  required int? bootAtMs,
  required int? resumeAtMs,
  List<int> extraSignalAtMs = const <int>[],
  required int nowMs,
}) {
  final candidates = <int>[
    if (bootAtMs != null &&
        qualifiesTemporaryMorningBoot(bootAtMs: bootAtMs, nowMs: nowMs))
      bootAtMs,
    if (resumeAtMs != null &&
        qualifiesTemporaryMorningResume(resumeAtMs: resumeAtMs, nowMs: nowMs))
      resumeAtMs,
    for (final signalAtMs in extraSignalAtMs)
      if (qualifiesTemporaryMorningBoot(bootAtMs: signalAtMs, nowMs: nowMs))
        signalAtMs,
  ];
  if (candidates.isEmpty) return null;
  candidates.sort();
  return candidates.first;
}

bool shouldUseTemporaryMorningBootFallback({
  required bool wakeLockEnabled,
  required int? bootAtMs,
  int? resumeAtMs,
  required int nowMs,
}) =>
    wakeLockEnabled &&
    temporaryMorningStartAt(
          bootAtMs: bootAtMs,
          resumeAtMs: resumeAtMs,
          nowMs: nowMs,
        ) !=
        null;

bool riseSyncWakePolicyEnabled(Map<String, Object?>? document) {
  final settings = document?['wakeSettings'];
  return settings is Map && settings['enabled'] == true;
}

bool shouldDeferRiseSyncWakeDisable({
  required bool remoteEnabled,
  required bool localWakeEnabled,
  required bool qualifyingWakeStart,
  required bool fallbackPendingOrActive,
}) =>
    !remoteEnabled &&
    localWakeEnabled &&
    qualifyingWakeStart &&
    fallbackPendingOrActive;

int temporaryMorningBootDeadline(int bootAtMs, {int minutes = 120}) =>
    bootAtMs + Duration(minutes: minutes.clamp(1, 1440)).inMilliseconds;

String wakeLockDay(int at) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  return '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';
}

/// Legacy first-input discovery state retained for existing policy fixtures.
/// Production wake enforcement no longer starts from this state.
class WakeFirstUseReconciliation {
  WakeFirstUseReconciliation({this.windowMs = 30000});
  final int windowMs;
  String? _owner;
  String? _day;
  int? firstInputAt;
  int? checkedAt;
  int? failedAt;
  int _afterBoundary = 0;

  void afterConfirmedSleep(int at) {
    if (at <= _afterBoundary) return;
    _afterBoundary = at;
    if (firstInputAt == null || firstInputAt! <= at) {
      firstInputAt = null;
      checkedAt = null;
      failedAt = null;
    }
  }

  void observe({
    required String owner,
    required int now,
    required int? verifiedInputAt,
  }) {
    final day = wakeLockDay(now);
    if (_owner != owner || _day != day) {
      if (_owner != null && _owner != owner) _afterBoundary = 0;
      _owner = owner;
      _day = day;
      firstInputAt = null;
      checkedAt = null;
      failedAt = null;
    }
    if (firstInputAt == null &&
        verifiedInputAt != null &&
        verifiedInputAt > 0 &&
        verifiedInputAt > _afterBoundary &&
        verifiedInputAt <= now &&
        wakeLockDay(verifiedInputAt) == day) {
      firstInputAt = verifiedInputAt;
    }
  }

  void readSucceeded(int at) {
    checkedAt = at;
    failedAt = null;
  }

  void readFailed([int? at]) {
    checkedAt = null;
    failedAt = at ?? DateTime.now().millisecondsSinceEpoch;
  }

  void readRejected() {
    checkedAt = null;
    failedAt = null;
  }

  bool readyForLocalFallback(int now) =>
      firstInputAt != null &&
      now >= firstInputAt! + windowMs &&
      failedAt != null &&
      failedAt! >= firstInputAt! &&
      failedAt! <= now;

  bool ready(int now) =>
      firstInputAt != null &&
      now >= firstInputAt! + windowMs &&
      checkedAt != null &&
      checkedAt! >= firstInputAt! + windowMs &&
      checkedAt! <= now &&
      now - checkedAt! <= 30000;
}

/// Local inference preserves an existing absolute deadline, including an
/// ordinary rest that must finish before the wake-owned lock can be shown.
int wakeLockFirstUseDeadline({
  required int firstInputAt,
  required int now,
  required int minutes,
  required int existingDeadline,
  List classes = const [],
  int? latestEndMinuteOfDay,
}) {
  // Reuse duration/class arithmetic without teaching the cloud event parser
  // to accept local input as an explicit confirmation.
  final candidate = wakeLockDeadline(
    {
      'id': 'local-deadline-calculation',
      'source': 'user-confirmed',
      'wakeAt': firstInputAt,
    },
    now,
    minutes,
    classes,
    latestEndMinuteOfDay: latestEndMinuteOfDay,
  );
  return wakeLockDeadlineAfterEvent(
    existingDeadlineMs: existingDeadline,
    candidateDeadlineMs: candidate,
    nowMs: now,
  );
}

String _canonicalWakeEvent(Object? value) {
  Object? ordered(Object? item) {
    if (item is List) return item.map(ordered).toList();
    if (item is Map) {
      final keys = item.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: ordered(item[key])};
    }
    return item;
  }

  return jsonEncode(ordered(value));
}

/// Stable local ownership key for deduplicating account-scoped wake events.
String wakeLockOwnerKey({
  required bool loggedIn,
  required String? username,
  required String? cloudUserId,
}) {
  if (!loggedIn) return 'local';
  return cloudUserId ?? username ?? 'identity-pending';
}

/// A wake-owned strict lock may need reinstallation after its bounded safety
/// timer expires. Never reinstall during an explicit break exception.
bool wakeLockShouldRestoreStrictLock({
  required bool ownsWakeBreak,
  required bool breakRunning,
  required bool paused,
  required bool silent,
  required bool installed,
  required bool saveGraceActive,
  required bool emergencyDesktopAccess,
  required bool callPassthrough,
}) =>
    ownsWakeBreak &&
    breakRunning &&
    !paused &&
    !silent &&
    !installed &&
    !saveGraceActive &&
    !emergencyDesktopAccess &&
    !callPassthrough;

/// Preserve deduplication while migrating a username owner key to the
/// canonical ID returned by Brainwire for the same signed-in account.
bool wakeLockOwnerChangeNeedsReset({
  required String? previousOwner,
  required String nextOwner,
  required String? username,
  required String? cloudUserId,
}) {
  if (previousOwner == nextOwner) return false;
  return !(cloudUserId != null && previousOwner == username);
}

bool wakeLockEventMatchesOwner(
  String? owner,
  String? cloudUserId, {
  bool authenticatedCloudDocument = false,
}) {
  if (owner == null || owner == 'identity-pending') return false;
  if (cloudUserId != null) return owner == cloudUserId;
  // readCloudAppState is scoped to the currently authenticated account. If
  // /api/auth/me has not supplied the canonical ID yet, its username owner is
  // safe for this authenticated document only.
  return authenticatedCloudDocument;
}

/// Read confirmations from the account journal, not just the latest device's
/// projection. Activity/suspend/boot and provisional snapshots never qualify.
List<Map<String, Object?>> wakeLockConfirmedCloudEvents(
  Map document, {
  required int now,
  required String username,
}) {
  final history = document['wakeHistory'];
  final rows = [...(history is List ? history : []), document['wakeEvent']];
  final events = <String, Map<String, Object?>>{};
  for (final row in rows) {
    if (row is! Map) continue;
    Map<String, Object?>? event;
    final typed = row['sleepStateEvent'];
    if (typed is Map) {
      final at = typed['at'];
      final recorded = typed['recordedAt'];
      final version = typed['version'];
      final strongV2Sleep = wakeAccountIsStrongV2RiseSyncSleep(typed);
      if ((version != 1 && !strongV2Sleep) ||
          typed['owner'] != username.toLowerCase() ||
          at is! num ||
          !at.isFinite ||
          at <= 0 ||
          at > now + 60000 ||
          recorded is! num ||
          !recorded.isFinite ||
          recorded <= 0 ||
          recorded > now + 60000) {
        continue;
      }
      // Explicit manual events are independent of which device received them.
      // Activity-derived wakeConfirmed projections still cannot assert wake.
      if (typed['source'] == 'manual' && typed['kind'] == 'wakeConfirmed') {
        event = {'id': typed['id'], 'source': 'user-confirmed', 'wakeAt': at};
      } else if (typed['kind'] == 'wakeConfirmed' &&
          (typed['source'] == 'risesync' ||
              typed['source'] == 'risesync-fusion') &&
          row['source'] == 'risesync-nap-awake' &&
          row['wakeAt'] == at) {
        // A relay retains original proof and event time; sampled evidence is
        // validated below, without upgrading ordinary device input.
        event = Map<String, Object?>.from(row);
      } else if (typed['kind'] == 'sleepConfirmed' &&
          // V1 RiseSync fusion events are candidates only. The current Mac
          // producer contract requires validated V2 motion evidence before a
          // resleep can reset the shared wake cycle.
          (typed['source'] == 'manual' || typed['source'] == 'healthkit')) {
        event = {
          'id': typed['id'],
          'source': 'risesync-sleep-confirmed',
          'sleepAt': at,
        };
      } else if (strongV2Sleep &&
          row['source'] == 'risesync-sleep-confirmed' &&
          row['sleepAt'] == at) {
        event = {
          'id': typed['id'],
          'source': 'risesync-sleep-confirmed',
          'sleepAt': at,
        };
      }
    } else if (row['source'] == 'user-confirmed' ||
        row['source'] == 'risesync-nap-awake') {
      event = Map<String, Object?>.from(row);
    }
    if (event == null ||
        event['id'] is! String ||
        (event['id'] as String).isEmpty) {
      continue;
    }
    final at = event['source'] == 'risesync-sleep-confirmed'
        ? event['sleepAt']
        : event['wakeAt'];
    if (at is! num || !at.isFinite || at <= 0 || at > now + 60000) continue;
    if (event['source'] != 'risesync-sleep-confirmed' &&
        wakeLockDeadline(event, at.toInt(), 120, []) == null) {
      continue;
    }
    // Same ID conflicts fail closed for that ID rather than trust arrival order.
    final id = event['id'] as String;
    if (events.containsKey(id) &&
        _canonicalWakeEvent(events[id]) != _canonicalWakeEvent(event)) {
      events[id] = {'id': id};
    } else if (!events.containsKey(id)) {
      events[id] = event;
    }
  }
  num stamp(Map event) => (event['sleepAt'] ?? event['wakeAt']) as num;
  return events.values.where((e) => e['source'] != null).toList()..sort((a, b) {
    final order = stamp(a).compareTo(stamp(b));
    if (order != 0) return order;
    // Sleep at the same timestamp wins over a wake.
    if (a['source'] != b['source']) {
      if (a['source'] == 'risesync-sleep-confirmed') return 1;
      if (b['source'] == 'risesync-sleep-confirmed') return -1;
    }
    return (a['id'] as String).compareTo(b['id'] as String);
  });
}

/// Keep an active absolute wake deadline when a later event is stale or
/// excluded by a class interval. A new event may shorten it, never extend it.
int? wakeLockEarlierConfirmedDeadline({
  required Map event,
  required int originalWakeAt,
  required int existingDeadline,
  required int now,
  required int minutes,
  required List classes,
  int? latestEndMinuteOfDay,
}) {
  final at = event['wakeAt'];
  if (at is! num || !at.isFinite || at <= 0 || at >= originalWakeAt)
    return null;
  if (wakeLockDeadline(
        event,
        at.toInt(),
        minutes,
        [],
        latestEndMinuteOfDay: latestEndMinuteOfDay,
      ) ==
      null) {
    return null;
  }
  final earlier = DateTime.fromMillisecondsSinceEpoch(at.toInt());
  final original = DateTime.fromMillisecondsSinceEpoch(originalWakeAt);
  if (earlier.year != original.year ||
      earlier.month != original.month ||
      earlier.day != original.day)
    return null;
  // An explicit cancellation or already elapsed window must stay released.
  if (existingDeadline <= now) return 0;
  final corrected = wakeLockDeadline(
    event,
    now,
    minutes,
    classes,
    latestEndMinuteOfDay: latestEndMinuteOfDay,
  );
  if (corrected == null) return 0;
  return corrected < existingDeadline ? corrected : existingDeadline;
}

int wakeLockDeadlineAfterEvent({
  required int existingDeadlineMs,
  required int? candidateDeadlineMs,
  required int nowMs,
}) {
  if (candidateDeadlineMs == null || candidateDeadlineMs <= nowMs) {
    return existingDeadlineMs > nowMs ? existingDeadlineMs : 0;
  }
  if (existingDeadlineMs > nowMs && existingDeadlineMs < candidateDeadlineMs) {
    return existingDeadlineMs;
  }
  return candidateDeadlineMs;
}

/// The cutoff is a local start-eligibility boundary on the same calendar day
/// as the confirmed wake. It does not roll a late wake into tomorrow or shorten
/// a valid wake's full lock interval.
int wakeLockDailyCutoffAt(int wakeAt, int minuteOfDay) {
  final localWake = DateTime.fromMillisecondsSinceEpoch(wakeAt);
  final minute = minuteOfDay.clamp(0, 1439);
  return DateTime(
    localWake.year,
    localWake.month,
    localWake.day,
    minute ~/ 60,
    minute % 60,
  ).millisecondsSinceEpoch;
}

/// Account wake events use absolute epoch times; replay never extends a lock.
int? wakeLockDeadline(
  Map event,
  int now,
  int minutes,
  List classes, {
  int? latestEndMinuteOfDay,
}) {
  final source = event['source'];
  if (!['user-confirmed', 'risesync-nap-awake'].contains(source) ||
      event['id'] is! String ||
      (event['id'] as String).isEmpty) {
    return null;
  }
  final wake = event['wakeAt'];
  if (wake is! num || !wake.isFinite || wake <= 0 || wake > now + 60000) {
    return null;
  }
  // A cloud transport or a Pomodoro activity projection is not wake proof.
  // RiseSync owns inferred confirmation; manual confirmation is explicit.
  if (source != 'user-confirmed') {
    final duration = event['evidenceDurationSeconds'];
    final samples = event['evidenceSampleCount'];
    if (duration is! num ||
        !duration.isFinite ||
        duration % 1 != 0 ||
        duration < 300 ||
        samples is! num ||
        !samples.isFinite ||
        samples % 1 != 0 ||
        samples < 2) {
      return null;
    }
  }
  final int blockMinutes = minutes.clamp(1, 1440).toInt();
  int until = wake.toInt() + blockMinutes * 60000;
  if (latestEndMinuteOfDay != null) {
    final cutoff = wakeLockDailyCutoffAt(wake.toInt(), latestEndMinuteOfDay);
    if (wake.toInt() >= cutoff) return null;
  }
  for (final item in classes) {
    if (item is! Map) continue;
    final start = item['startAtMs'];
    final end = item['endAtMs'];
    if (start is! int || end is! int || end <= start) continue;
    final boundary = start - 30 * 60000;
    if (wake >= boundary && wake < end) return null;
    if (boundary > wake && boundary < until) until = boundary;
  }
  return until > now ? until : null;
}

/// Recover only the exact legacy owner-reset signature. A manual cancellation
/// retains lastWakeAt/source and must never be undone by a replay.
bool wakeLockCanRepairOrphanedDay({
  required int lastWakeAt,
  required String lastSource,
  required int deadline,
  required int startedAt,
  required int now,
  required int minutes,
}) {
  if (lastWakeAt != 0 ||
      lastSource.isNotEmpty ||
      deadline != 0 ||
      startedAt <= 0 ||
      startedAt > now) {
    return false;
  }
  final start = DateTime.fromMillisecondsSinceEpoch(startedAt);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  return start.year == today.year &&
      start.month == today.month &&
      start.day == today.day &&
      startedAt + minutes.clamp(1, 1440) * 60000 > now;
}

int? wakeSettingsTimestamp(Object? raw, int now) {
  if (raw is! num || !raw.isFinite || raw <= 0 || raw > now + 60000) {
    return null;
  }
  return raw.toInt();
}

bool wakeLockIdentityPending({
  required bool loggedIn,
  required String? cloudUserId,
  required String? savedUsername,
}) => loggedIn
    ? cloudUserId == null
    : savedUsername != null && savedUsername.isNotEmpty;

