import 'dart:convert';

/// Cross-platform AI Pomodoro schedule contract v1.
///
/// This is deliberately separate from [DurationOverrideRule]: that Windows
/// model describes a recurring time window and numbers weekdays Monday-first,
/// while this contract describes a scheduled start (one-time or weekly) in an
/// explicit IANA timezone and numbers weekly days Sunday-first.
class PomodoroSchedule {
  const PomodoroSchedule({
    required this.id,
    required this.name,
    required this.timeZone,
    required this.recurrence,
    required this.startLocalTime,
    required this.focusMinutes,
    required this.breakMinutes,
    required this.longBreakMinutes,
    required this.enabled,
    required this.updatedAt,
    required this.updatedByDeviceId,
    this.deletedAt,
    this.extraFields = const <String, Object?>{},
  });

  final String id;
  final String name;
  final String timeZone;
  final PomodoroScheduleRecurrence recurrence;
  final String startLocalTime;
  final int focusMinutes;
  final int breakMinutes;
  final int longBreakMinutes;
  final bool enabled;
  final int updatedAt;
  final String updatedByDeviceId;
  final int? deletedAt;
  final Map<String, Object?> extraFields;

  bool get isDeleted => deletedAt != null;

  Map<String, Object?> toJson() => <String, Object?>{
    ...extraFields,
    'id': id,
    'name': name,
    'timeZone': timeZone,
    'recurrence': recurrence.toJson(),
    'startLocalTime': startLocalTime,
    'focusMinutes': focusMinutes,
    'breakMinutes': breakMinutes,
    'longBreakMinutes': longBreakMinutes,
    'enabled': enabled,
    'updatedAt': updatedAt,
    'updatedByDeviceId': updatedByDeviceId,
    if (deletedAt != null) 'deletedAt': deletedAt,
  };

  static PomodoroSchedule? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Map<String, Object?> value = raw.cast<String, Object?>();
    final Object? id = value['id'];
    final Object? name = value['name'];
    final Object? zone = value['timeZone'];
    final Object? start = value['startLocalTime'];
    final Object? focus = value['focusMinutes'];
    final Object? rest = value['breakMinutes'];
    final Object? longRest = value['longBreakMinutes'];
    final Object? enabled = value['enabled'];
    final Object? updatedAt = value['updatedAt'];
    final Object? updatedBy = value['updatedByDeviceId'];
    final Object? deletedAt = value['deletedAt'];
    final PomodoroScheduleRecurrence? recurrence =
        PomodoroScheduleRecurrence.fromJson(value['recurrence']);
    if (id is! String || id.trim().isEmpty || id.length > 120 ||
        name is! String || name.trim().isEmpty || name.length > 80 ||
        zone is! String || !_isIanaZone(zone) ||
        start is! String || !_isLocalTime(start) || recurrence == null ||
        focus is! int || focus < 1 || focus > 240 ||
        rest is! int || rest < 1 || rest > 60 ||
        longRest is! int || longRest < 1 || longRest > 120 ||
        enabled is! bool || updatedAt is! int || updatedAt <= 0 ||
        updatedBy is! String || updatedBy.trim().isEmpty ||
        (deletedAt != null && (deletedAt is! int || deletedAt <= 0))) {
      return null;
    }
    return PomodoroSchedule(
      id: id,
      name: name.trim(),
      timeZone: zone,
      recurrence: recurrence,
      startLocalTime: start,
      focusMinutes: focus,
      breakMinutes: rest,
      longBreakMinutes: longRest,
      enabled: enabled && deletedAt == null,
      updatedAt: updatedAt,
      updatedByDeviceId: updatedBy,
      deletedAt: deletedAt as int?,
      extraFields: _unknownFields(value, const <String>{
        'id', 'name', 'timeZone', 'recurrence', 'startLocalTime',
        'focusMinutes', 'breakMinutes', 'longBreakMinutes', 'enabled',
        'updatedAt', 'updatedByDeviceId', 'deletedAt',
      }),
    );
  }

  static bool _isLocalTime(String value) =>
      RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(value);

  static bool _isIanaZone(String value) =>
      value.length <= 100 &&
      !value.startsWith('/') &&
      !value.endsWith('/') &&
      !value.contains('..') &&
      RegExp(r'^[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)+$').hasMatch(value);
}

class PomodoroScheduleRecurrence {
  const PomodoroScheduleRecurrence.once(this.date, {this.extraFields = const <String, Object?>{}})
    : kind = 'once',
      days = const <int>[];

  const PomodoroScheduleRecurrence.weekly(this.days, {this.extraFields = const <String, Object?>{}})
    : kind = 'weekly',
      date = null;

  final String kind;
  final String? date;
  /// Sunday=0 through Saturday=6, matching the Mac schedule contract.
  final List<int> days;
  final Map<String, Object?> extraFields;

  Map<String, Object?> toJson() => kind == 'once'
      ? <String, Object?>{...extraFields, 'kind': 'once', 'date': date}
      : <String, Object?>{...extraFields, 'kind': 'weekly', 'days': days};

  static PomodoroScheduleRecurrence? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? kind = raw['kind'];
    if (kind == 'once') {
      final Object? date = raw['date'];
      if (date is! String || !_isDate(date)) return null;
      return PomodoroScheduleRecurrence.once(
        date,
        extraFields: _unknownFields(raw.cast<String, Object?>(), const <String>{'kind', 'date'}),
      );
    }
    if (kind == 'weekly') {
      final Object? rawDays = raw['days'];
      if (rawDays is! List || rawDays.isEmpty) return null;
      final List<int> days = rawDays.whereType<int>().toSet().toList()..sort();
      if (days.length != rawDays.length || days.any((int day) => day < 0 || day > 6)) {
        return null;
      }
      return PomodoroScheduleRecurrence.weekly(
        List<int>.unmodifiable(days),
        extraFields: _unknownFields(raw.cast<String, Object?>(), const <String>{'kind', 'days'}),
      );
    }
    return null;
  }

  static bool _isDate(String value) {
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) return false;
    final DateTime? parsed = DateTime.tryParse('${value}T00:00:00Z');
    return parsed != null && parsed.toIso8601String().startsWith(value);
  }
}

/// A CAS snapshot set. Concurrent, same-ID changes with the exact same
/// updatedAt are retained in [conflicts] for a future review UI instead of
/// being silently discarded by a tie-break rule.
class PomodoroScheduleSet {
  const PomodoroScheduleSet({
    this.schemaVersion = 1,
    this.schedules = const <PomodoroSchedule>[],
    this.conflicts = const <PomodoroScheduleConflict>[],
    this.extraFields = const <String, Object?>{},
  });

  final int schemaVersion;
  final List<PomodoroSchedule> schedules;
  final List<PomodoroScheduleConflict> conflicts;
  final Map<String, Object?> extraFields;

  Map<String, Object?> toJson() => <String, Object?>{
    ...extraFields,
    'schemaVersion': schemaVersion,
    'schedules': schedules.map((PomodoroSchedule item) => item.toJson()).toList(),
    'conflicts': conflicts.map((PomodoroScheduleConflict item) => item.toJson()).toList(),
  };

  static PomodoroScheduleSet? fromJson(Object? raw) {
    if (raw is! Map || raw['schemaVersion'] != 1 || raw['schedules'] is! List) {
      return null;
    }
    final List<Object?> rawSchedules = raw['schedules'] as List<Object?>;
    final List<PomodoroSchedule> schedules = rawSchedules
        .map(PomodoroSchedule.fromJson)
        .whereType<PomodoroSchedule>()
        .toList();
    if (schedules.length != rawSchedules.length) return null;
    if (raw['conflicts'] != null && raw['conflicts'] is! List) return null;
    final List<Object?> rawConflicts = (raw['conflicts'] as List<Object?>?) ??
        const <Object?>[];
    final List<PomodoroScheduleConflict> conflicts = rawConflicts
        .map(PomodoroScheduleConflict.fromJson)
        .whereType<PomodoroScheduleConflict>()
        .toList();
    if (conflicts.length != rawConflicts.length) return null;
    return PomodoroScheduleSet(
      schedules: schedules,
      conflicts: conflicts,
      extraFields: _unknownFields(raw.cast<String, Object?>(), const <String>{
        'schemaVersion', 'schedules', 'conflicts',
      }),
    );
  }

  static PomodoroScheduleSet merge(
    PomodoroScheduleSet left,
    PomodoroScheduleSet right,
  ) {
    final Map<String, PomodoroSchedule> byId = <String, PomodoroSchedule>{
      for (final PomodoroSchedule item in left.schedules) item.id: item,
    };
    final Map<String, List<PomodoroSchedule>> conflicts =
        <String, List<PomodoroSchedule>>{};
    for (final PomodoroScheduleConflict conflict in <PomodoroScheduleConflict>[
      ...left.conflicts,
      ...right.conflicts,
    ]) {
      final List<PomodoroSchedule> variants = conflicts.putIfAbsent(
        conflict.id,
        () => <PomodoroSchedule>[],
      );
      for (final PomodoroSchedule candidate in conflict.candidates) {
        if (!variants.any((PomodoroSchedule existing) => _sameSchedule(existing, candidate))) {
          variants.add(candidate);
        }
      }
    }

    for (final PomodoroSchedule candidate in right.schedules) {
      final PomodoroSchedule? current = byId[candidate.id];
      if (current == null) {
        byId[candidate.id] = candidate;
        continue;
      }
      if (_sameSchedule(current, candidate)) continue;
      if (candidate.updatedAt > current.updatedAt) {
        byId[candidate.id] = candidate;
      } else if (candidate.updatedAt == current.updatedAt) {
        final List<PomodoroSchedule> variants = conflicts.putIfAbsent(
          candidate.id,
          () => <PomodoroSchedule>[],
        );
        for (final PomodoroSchedule item in <PomodoroSchedule>[current, candidate]) {
          if (!variants.any((PomodoroSchedule existing) => _sameSchedule(existing, item))) {
            variants.add(item);
          }
        }
        variants.sort((PomodoroSchedule a, PomodoroSchedule b) =>
            jsonEncode(a.toJson()).compareTo(jsonEncode(b.toJson())));
        byId[candidate.id] = variants.first;
      }
    }

    final List<PomodoroScheduleConflict> mergedConflicts = conflicts.entries
        .where((MapEntry<String, List<PomodoroSchedule>> entry) => entry.value.length > 1)
        .map((MapEntry<String, List<PomodoroSchedule>> entry) =>
            PomodoroScheduleConflict(entry.key, List<PomodoroSchedule>.unmodifiable(entry.value)))
        .toList()
      ..sort((PomodoroScheduleConflict a, PomodoroScheduleConflict b) => a.id.compareTo(b.id));
    final List<PomodoroSchedule> mergedSchedules = byId.values.toList()
      ..sort((PomodoroSchedule a, PomodoroSchedule b) => a.id.compareTo(b.id));
    return PomodoroScheduleSet(
      schedules: List<PomodoroSchedule>.unmodifiable(mergedSchedules),
      conflicts: List<PomodoroScheduleConflict>.unmodifiable(mergedConflicts),
      extraFields: <String, Object?>{...left.extraFields, ...right.extraFields},
    );
  }

  static bool _sameSchedule(PomodoroSchedule a, PomodoroSchedule b) =>
      jsonEncode(a.toJson()) == jsonEncode(b.toJson());
}

class PomodoroScheduleConflict {
  const PomodoroScheduleConflict(this.id, this.candidates, {this.extraFields = const <String, Object?>{}});

  final String id;
  final List<PomodoroSchedule> candidates;
  final Map<String, Object?> extraFields;

  Map<String, Object?> toJson() => <String, Object?>{
    ...extraFields,
    'id': id,
    'candidates': candidates.map((PomodoroSchedule item) => item.toJson()).toList(),
  };

  static PomodoroScheduleConflict? fromJson(Object? raw) {
    if (raw is! Map || raw['id'] is! String || raw['candidates'] is! List) return null;
    final List<Object?> rawCandidates = raw['candidates'] as List<Object?>;
    final List<PomodoroSchedule> candidates = rawCandidates
        .map(PomodoroSchedule.fromJson)
        .whereType<PomodoroSchedule>()
        .toList();
    if (candidates.length != rawCandidates.length) return null;
    return candidates.length > 1
        ? PomodoroScheduleConflict(
            raw['id'] as String,
            candidates,
            extraFields: _unknownFields(raw.cast<String, Object?>(), const <String>{'id', 'candidates'}),
          )
        : null;
  }
}

Map<String, Object?> _unknownFields(
  Map<String, Object?> value,
  Set<String> known,
) => <String, Object?>{
  for (final MapEntry<String, Object?> entry in value.entries)
    if (!known.contains(entry.key)) entry.key: entry.value,
};
