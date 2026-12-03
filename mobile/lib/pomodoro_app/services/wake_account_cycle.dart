import 'dart:convert';

const wakeAccountCycleSource = 'account-first-use-cycle';
const wakeAccountHistoryLimit = 4096;

String wakeAccountCanonical(Object? value) {
  Object? order(Object? v) {
    if (v is num && v.isFinite && v % 1 == 0) return v.toInt();
    if (v is List) return v.map(order).toList();
    if (v is Map) {
      final keys = v.keys.map((k) => k.toString()).toList()..sort();
      return {for (final k in keys) k: order(v[k])};
    }
    return v;
  }

  return jsonEncode(order(value));
}

bool _text(Object? v, [int max = 200]) =>
    v is String && v.isNotEmpty && v.length <= max && v.trim() == v;
num? _time(Object? v, int now) =>
    v is num && v.isFinite && v > 0 && v <= now + 60000 ? v : null;
int? _duration(Object? v) =>
    v is num && v.isFinite && v % 1 == 0 && v >= 1 && v <= 1440
    ? v.toInt()
    : null;
String _motionCategoryKey(Object? value) => value is String
    ? value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '')
    : '';

bool wakeAccountIsStrongV2RiseSyncSleep(Map event) {
  final confidence = event['confidence'];
  final rawEvidence = event['evidence'];
  if (event['version'] != 2 ||
      event['kind'] != 'sleepConfirmed' ||
      event['source'] != 'risesync-fusion' ||
      confidence is! num ||
      !confidence.isFinite ||
      confidence < 0.72 ||
      rawEvidence is! List) {
    return false;
  }
  final evidence = rawEvidence.map(_motionCategoryKey).toSet();
  return evidence.containsAll(const {'lowpedometersteps', 'stationarymotion'});
}

bool _strongSleep(Map e) =>
    e['source'] == 'manual' ||
    e['source'] == 'healthkit' ||
    wakeAccountIsStrongV2RiseSyncSleep(e);
bool _authoritativeWake(Map e) =>
    e['source'] == 'manual' ||
    (e['source'] == 'risesync' &&
        e['evidenceDurationSeconds'] is num &&
        (e['evidenceDurationSeconds'] as num).isFinite &&
        (e['evidenceDurationSeconds'] as num) % 1 == 0 &&
        (e['evidenceDurationSeconds'] as num) >= 300 &&
        e['evidenceSampleCount'] is num &&
        (e['evidenceSampleCount'] as num).isFinite &&
        (e['evidenceSampleCount'] as num) % 1 == 0 &&
        (e['evidenceSampleCount'] as num) >= 2) ||
    (e['source'] == 'risesync-fusion' &&
        e['confidence'] is num &&
        (e['confidence'] as num).isFinite &&
        (e['confidence'] as num) >= 0.72 &&
        e['evidence'] is List &&
        (e['evidence'] as List).toSet().length >= 2);

Map<String, Object?> wakeAccountActivityEvent({
  required String id,
  required String owner,
  required String deviceId,
  required int at,
  required int recordedAt,
}) => {
  'id': id,
  'historyID': id,
  'source': 'user-sleep-state',
  'wakeAt': at,
  'sleepStateEvent': {
    'version': 1,
    'id': id,
    'owner': owner,
    'deviceId': deviceId,
    'kind': 'activity',
    'source': 'human-input',
    'at': at,
    'recordedAt': recordedAt,
    'evidence': <Object?>[],
  },
};

class WakeAccountCycle {
  WakeAccountCycle({
    required this.owner,
    required this.anchor,
    required this.wakeAt,
    required this.endsAt,
    required this.lastActivityAt,
    required this.lastEventAt,
    required this.revision,
    required this.enabled,
    required this.minutes,
  });
  final String owner;
  final Map<String, Object?> anchor;
  final num wakeAt, endsAt, lastActivityAt, lastEventAt, revision;
  final int minutes;
  final bool enabled;
  String get cycleId =>
      'sleep-state-${wakeAt % 1 == 0 ? wakeAt.toInt() : wakeAt}';
  int get localWakeAt => wakeAt.floor();
  int get localEndsAt => endsAt.floor();
  num remainingAt(int now) => (endsAt - now).clamp(0, minutes * 60000);
  Map<String, Object?> protection(int now) => {
    'version': 2,
    'owner': owner,
    'cycleId': cycleId,
    'phase': endsAt > now ? 'provisional' : 'complete',
    'remainingMs': remainingAt(now),
    'activityMs': 0,
    'wakeAt': wakeAt,
    'sleepAt': 0,
    'lastActivityAt': lastActivityAt,
    'lastEventAt': lastEventAt,
    'revision': revision,
    'countdownEndsAt': endsAt,
    'enabled': enabled,
    'scheduleExempt': false,
  };
  Map<String, Object?> projection(int now) => {
    'id': anchor['id'],
    'source': 'pomodoro-wake-protection',
    'deviceId': anchor['deviceId'],
    'recordedAt': revision,
    'wakeAt': wakeAt,
    'sleepStateEvent': anchor,
    'protection': protection(now),
  };
}

class WakeAccountJournal {
  WakeAccountJournal({
    required this.history,
    required this.events,
    required this.blocked,
    this.sleepAt = 0,
    this.cycle,
  });
  final List<Object?> history;
  final List<Map<String, Object?>> events;
  final bool blocked;
  final num sleepAt;
  final WakeAccountCycle? cycle;
}

/// Bounded, conservative subset of the shared journal. Unknown/unrelated rows
/// are retained verbatim; unsupported same-owner corrections block projection
/// rather than silently removing the evidence they may have corrected.
WakeAccountJournal wakeAccountJournal(
  Map document, {
  required String owner,
  required int now,
  required int minutes,
  required bool enabled,
  List<Object?> additions = const [],
}) {
  final raw = document['wakeHistory'];
  if (!_text(owner, 128) ||
      owner != owner.toLowerCase() ||
      _duration(minutes) == null ||
      (raw != null && raw is! List)) {
    return WakeAccountJournal(
      history: raw is List ? List.of(raw) : [],
      events: [],
      blocked: true,
    );
  }
  final rows = <Object?>[...(raw is List ? raw : []), ...additions];
  final projection = document['wakeEvent'];
  if (projection is Map &&
      projection['sleepStateEvent'] is Map &&
      (projection['sleepStateEvent'] as Map)['correctionEventId'] == null &&
      (raw is List &&
          raw.whereType<Map>().any(
            (r) =>
                r['sleepStateEvent'] is Map &&
                (r['sleepStateEvent'] as Map)['id'] ==
                    (projection['sleepStateEvent'] as Map)['id'],
          )))
    rows.add(projection);
  if (rows.length > wakeAccountHistoryLimit ||
      utf8.encode(jsonEncode(rows)).length > 4194304) {
    return WakeAccountJournal(
      history: raw is List ? List.of(raw) : [],
      events: [],
      blocked: true,
    );
  }
  final unrelated = <Object?>[];
  final byId = <String, Map<String, Object?>>{};
  final wrappers = <String, Map<String, Object?>>{};
  bool blocked = false;
  for (final row in rows) {
    if (row is! Map) {
      unrelated.add(row);
      continue;
    }
    Object? typed = row['sleepStateEvent'];
    // Recognized legacy explicit proof retains its original wrapper. Ordinary
    // old projections are never promoted to authoritative wake evidence.
    if (typed == null &&
        [
          'user-confirmed',
          'risesync-nap-awake',
          'risesync-sleep-confirmed',
        ].contains(row['source'])) {
      final at = row['sleepAt'] ?? row['wakeAt'];
      final id = row['historyID'] ?? row['id'];
      if (_text(id) && _time(at, now) != null) {
        final sleep = row['source'] == 'risesync-sleep-confirmed';
        // Legacy sleep without its classified evidence is not authoritative.
        if (!sleep)
          typed = {
            'version': 1,
            'id': 'legacy:$id',
            'owner': owner,
            'deviceId': _text(row['deviceId']) ? row['deviceId'] : 'legacy',
            'kind': 'wakeConfirmed',
            'source': row['source'] == 'user-confirmed' ? 'manual' : 'risesync',
            'at': at,
            'recordedAt': row['recordedAt'] ?? at,
            'evidenceDurationSeconds': row['evidenceDurationSeconds'],
            'evidenceSampleCount': row['evidenceSampleCount'],
          };
      }
    }
    if (typed is! Map || typed['owner'] != owner) {
      unrelated.add(row);
      continue;
    }
    final e = Map<String, Object?>.from(typed);
    final kind = e['kind'];
    final supported = [
      'activity',
      'wakeConfirmed',
      'sleepConfirmed',
      'sleepInterval',
      'sleepCandidate',
      'correction',
    ];
    final version = e['version'];
    final isV2RiseSyncSleep =
        version == 2 &&
        kind == 'sleepConfirmed' &&
        e['source'] == 'risesync-fusion';
    bool valid =
        (version == 1 || isV2RiseSyncSleep) &&
        _text(e['id']) &&
        _text(e['deviceId']) &&
        _text(e['source'], 64) &&
        _time(e['at'], now) != null &&
        _time(e['recordedAt'], now) != null &&
        supported.contains(kind);
    if (valid) valid = (e['recordedAt'] as num) >= (e['at'] as num) - 60000;
    for (final key in ['evidenceDurationSeconds', 'evidenceSampleCount']) {
      final n = e[key];
      if (n != null && (n is! num || !n.isFinite || n % 1 != 0 || n < 0))
        valid = false;
    }
    final confidence = e['confidence'];
    if (confidence != null &&
        (confidence is! num ||
            !confidence.isFinite ||
            confidence < 0 ||
            confidence > 1))
      valid = false;
    if (kind == 'sleepInterval')
      valid =
          valid &&
          _time(e['endAt'], now) != null &&
          (e['endAt'] as num) > (e['at'] as num);
    if (kind == 'correction')
      valid =
          valid &&
          e['source'] == 'manual' &&
          _text(e['targetId']) &&
          [
            'activity',
            'wakeConfirmed',
            'sleepConfirmed',
            'sleepInterval',
          ].contains(e['replacementKind']) &&
          (e['replacementKind'] != 'sleepInterval' ||
              (_time(e['endAt'], now) != null &&
                  (e['endAt'] as num) > (e['at'] as num)));
    if (!valid) {
      blocked = true;
      unrelated.add(row);
      continue;
    }
    final id = e['id'] as String;
    final previous = byId[id];
    Map<String, Object?> clean(Map<String, Object?> v) =>
        Map.of(v)..remove('conflicted');
    if (previous == null) {
      byId[id] = e;
      wrappers[id] = Map<String, Object?>.from(row);
    } else if (previous['conflicted'] == true ||
        e['conflicted'] == true ||
        wakeAccountCanonical(clean(previous)) !=
            wakeAccountCanonical(clean(e))) {
      final chosen =
          wakeAccountCanonical(
                clean(previous),
              ).compareTo(wakeAccountCanonical(clean(e))) <=
              0
          ? previous
          : e;
      byId[id] = {...chosen, 'conflicted': true};
      wrappers[id] = {...wrappers[id]!, 'sleepStateEvent': byId[id]};
    }
  }
  final events = byId.values.toList()
    ..sort(
      (a, b) => (a['at'] as num).compareTo(b['at'] as num) != 0
          ? (a['at'] as num).compareTo(b['at'] as num)
          : (a['id'] as String).compareTo(b['id'] as String),
    );
  final history = <Object?>[
    ...unrelated,
    for (final e in events) {...wrappers[e['id']]!, 'sleepStateEvent': e},
  ];
  final corrections = <String, Map<String, Object?>>{};
  for (final e in events.where(
    (e) => e['kind'] == 'correction' && e['conflicted'] != true,
  )) {
    final target = e['targetId'] as String;
    if (!byId.containsKey(target) || byId[target]!['kind'] == 'correction') {
      blocked = true;
      continue;
    }
    final old = corrections[target];
    if (old == null ||
        (e['recordedAt'] as num) > (old['recordedAt'] as num) ||
        (e['recordedAt'] == old['recordedAt'] &&
            (e['id'] as String).compareTo(old['id'] as String) > 0))
      corrections[target] = e;
  }
  final effective = events
      .where((e) => e['conflicted'] != true && e['kind'] != 'correction')
      .map((e) {
        final c = corrections[e['id']];
        return c == null
            ? e
            : <String, Object?>{
                ...e,
                ...c,
                'id': e['id'],
                'correctionEventId': c['id'],
                'kind': c['replacementKind'],
                'source': 'manual',
              };
      })
      .toList();
  bool sleep(Map e) =>
      (e['kind'] == 'sleepConfirmed' ||
          (e['kind'] == 'sleepInterval' && e['confirmed'] == true)) &&
      _strongSleep(e);
  effective.sort((a, b) {
    final time = (a['at'] as num).compareTo(b['at'] as num);
    if (time != 0) return time;
    if (sleep(a) != sleep(b)) return sleep(a) ? 1 : -1;
    return (a['id'] as String).compareTo(b['id'] as String);
  });
  Map<String, Object?>? anchor;
  num sleepAt = 0, lastWakeAt = 0, lastEvent = 0, revision = 0;
  for (final e in effective) {
    final at = e['at'] as num;
    revision = revision > (e['recordedAt'] as num)
        ? revision
        : (e['recordedAt'] as num);
    lastEvent = at > lastEvent ? at : lastEvent;
    if (sleep(e)) {
      sleepAt = at;
      anchor = null;
      lastWakeAt = 0;
      continue;
    }
    final wake = e['kind'] == 'wakeConfirmed' && _authoritativeWake(e);
    // Presence/activity is useful history, but cannot start a wake cycle.
    // Only explicit confirmation or a provenance-validated RiseSync wake can.
    if (!wake) continue;
    if (at <= sleepAt) continue;
    // A time gap or a second wake cannot manufacture another episode. A new
    // cycle requires a confirmed sleep boundary above.
    anchor ??= e;
    lastWakeAt = at > lastWakeAt ? at : lastWakeAt;
  }
  if (blocked || anchor == null)
    return WakeAccountJournal(
      history: history,
      events: events,
      blocked: blocked,
      sleepAt: sleepAt,
    );
  final first = anchor['at'] as num;
  int chosenMinutes = minutes;
  bool chosenEnabled = enabled;
  final p = projection is Map ? projection['protection'] : null;
  final oldWake = p is Map ? _time(p['wakeAt'], now) : null;
  final previousAnchor = projection is Map
      ? projection['sleepStateEvent']
      : null;
  final oldAnchorKnown =
      previousAnchor is Map &&
      effective.any(
        (e) =>
            e['at'] == oldWake &&
            e['kind'] == 'wakeConfirmed' &&
            _authoritativeWake(e) &&
            wakeAccountCanonical(e) == wakeAccountCanonical(previousAnchor),
      );
  if (p is Map &&
      p['owner'] == owner &&
      p['version'] == 2 &&
      oldWake != null &&
      first <= oldWake &&
      oldWake > sleepAt &&
      oldAnchorKnown &&
      p['cycleId'] ==
          'sleep-state-${oldWake % 1 == 0 ? oldWake.toInt() : oldWake}' &&
      projection is Map &&
      projection['id'] == previousAnchor['id'] &&
      projection['deviceId'] == previousAnchor['deviceId']) {
    final end = p['countdownEndsAt'];
    final priorMinutes = end is num && end.isFinite
        ? _duration((end - oldWake) / 60000)
        : null;
    if (priorMinutes != null && p['enabled'] is bool) {
      chosenMinutes = priorMinutes;
      chosenEnabled =
          p['enabled'] as bool &&
          !(p['phase'] == 'complete' && p['remainingMs'] == 0);
    }
  }
  return WakeAccountJournal(
    history: history,
    events: events,
    blocked: false,
    sleepAt: sleepAt,
    cycle: WakeAccountCycle(
      owner: owner,
      anchor: anchor,
      wakeAt: first,
      endsAt: first + chosenMinutes * 60000,
      lastActivityAt: lastWakeAt,
      lastEventAt: lastEvent,
      revision: revision,
      enabled: chosenEnabled,
      minutes: chosenMinutes,
    ),
  );
}

/// A projection is usable only if its identity, anchor, cycle and absolute
/// deadline agree with the independently reduced immutable account journal.
WakeAccountCycle? wakeAccountValidatedCycle(
  Map document, {
  required String owner,
  required int now,
  required int minutes,
}) {
  final row = document['wakeEvent'];
  final p = row is Map ? row['protection'] : null;
  final first = p is Map ? _time(p['wakeAt'], now) : null;
  final end = p is Map ? p['countdownEndsAt'] : null;
  final budget = first != null && end is num && end.isFinite
      ? _duration((end - first) / 60000)
      : null;
  if (budget == null) return null;
  final result = wakeAccountJournal(
    {...document, 'wakeEvent': null},
    owner: owner,
    now: now,
    minutes: budget,
    enabled: p is Map && p['enabled'] == true,
  );
  final cycle = result.cycle;
  if (result.blocked ||
      cycle == null ||
      row is! Map ||
      p is! Map ||
      p['version'] != 2 ||
      p['owner'] != owner ||
      p['cycleId'] != cycle.cycleId ||
      p['wakeAt'] != cycle.wakeAt ||
      p['countdownEndsAt'] != cycle.endsAt ||
      p['enabled'] is! bool ||
      !['provisional', 'complete', 'awake'].contains(p['phase']) ||
      _time(p['revision'], now) == null ||
      p['lastActivityAt'] != cycle.lastActivityAt ||
      row['id'] != cycle.anchor['id'] ||
      row['deviceId'] != cycle.anchor['deviceId'] ||
      row['wakeAt'] != cycle.wakeAt ||
      row['source'] != 'pomodoro-wake-protection' ||
      wakeAccountCanonical(row['sleepStateEvent']) !=
          wakeAccountCanonical(cycle.anchor))
    return null;
  final remaining = p['remainingMs'];
  if (remaining is! num ||
      !remaining.isFinite ||
      remaining < 0 ||
      remaining > cycle.minutes * 60000)
    return null;
  if (p['phase'] == 'complete' && remaining == 0) {
    return WakeAccountCycle(
      owner: cycle.owner,
      anchor: cycle.anchor,
      wakeAt: cycle.wakeAt,
      endsAt: cycle.endsAt,
      lastActivityAt: cycle.lastActivityAt,
      lastEventAt: cycle.lastEventAt,
      revision: cycle.revision,
      enabled: false,
      minutes: cycle.minutes,
    );
  }
  return cycle;
}

Map<String, Object?> wakeAccountMergeDocument(
  Map<String, Object?> current,
  Map<String, Object?> event, {
  required String owner,
  required int now,
  required int minutes,
  required bool enabled,
}) {
  final result = wakeAccountJournal(
    current,
    owner: owner,
    now: now,
    minutes: minutes,
    enabled: enabled,
    additions: [event],
  );
  if (result.blocked) throw StateError('wake journal unsupported or malformed');
  final cycle = result.cycle;
  // A strong sleep may have superseded the queued event. Preserve the current
  // projection instead of publishing an old wake over the sleep state.
  return {
    ...current,
    'wakeHistory': result.history,
    if (cycle != null) 'wakeEvent': cycle.projection(now),
  };
}

bool wakeAccountContainsExactEvent(
  Map document,
  Map event,
  String owner,
  int now,
) {
  final typed = event['sleepStateEvent'];
  if (typed is! Map) return false;
  final result = wakeAccountJournal(
    {...document, 'wakeEvent': null},
    owner: owner,
    now: now,
    minutes: 120,
    enabled: false,
  );
  return !result.blocked &&
      result.events.any(
        (e) =>
            e['conflicted'] != true &&
            wakeAccountCanonical(e) == wakeAccountCanonical(typed),
      );
}

/// Transport-independent outbox flush. CAS callback may run twice; it always
/// merges the same immutable event. A successful PUT alone never acknowledges
/// delivery; exact journal + cycle readback and the same account are required.
Future<bool> publishWakeAccountCycle({
  required Map<String, Object?> item,
  required bool Function() isCurrent,
  required int Function() now,
  required Future<Map<String, Object?>> Function(
    Map<String, Object?> Function(Map<String, Object?>),
  )
  update,
  required Future<Map<String, Object?>> Function() read,
}) async {
  if (!isCurrent()) return false;
  final event = item['event'];
  final owner = item['owner'];
  final minutes = _duration(item['minutes']);
  if (event is! Map ||
      owner is! String ||
      minutes == null ||
      item['enabled'] is! bool)
    return false;
  try {
    final sent = await update((current) {
      if (!isCurrent()) throw StateError('wake account changed');
      return wakeAccountMergeDocument(
        current,
        Map<String, Object?>.from(event),
        owner: owner,
        now: now(),
        minutes: minutes,
        enabled: item['enabled'] as bool,
      );
    });
    if (!isCurrent()) return false;
    final expected = wakeAccountValidatedCycle(
      sent,
      owner: owner,
      now: now(),
      minutes: minutes,
    );
    final received = await read();
    if (!isCurrent() ||
        !wakeAccountContainsExactEvent(received, event, owner, now()))
      return false;
    final actual = wakeAccountValidatedCycle(
      received,
      owner: owner,
      now: now(),
      minutes: minutes,
    );
    final before = wakeAccountJournal(
      sent,
      owner: owner,
      now: now(),
      minutes: minutes,
      enabled: false,
    );
    final after = wakeAccountJournal(
      received,
      owner: owner,
      now: now(),
      minutes: minutes,
      enabled: false,
    );
    if (before.sleepAt != after.sleepAt) return false;
    if (expected == null || actual == null) {
      final typed = event['sleepStateEvent'];
      return expected == null &&
          actual == null &&
          typed is Map &&
          after.sleepAt > (typed['at'] as num);
    }
    // A concurrent earlier anchor may legitimately shorten this same episode.
    // A later wake/resleep or a longer restriction is not this acknowledgement.
    return actual.wakeAt <= expected.wakeAt &&
        actual.endsAt <= expected.endsAt &&
        (expected.enabled || !actual.enabled);
  } catch (_) {
    return false;
  }
}
