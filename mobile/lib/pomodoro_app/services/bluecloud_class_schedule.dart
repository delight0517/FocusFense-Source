/// Uses the schedule app's resolved intervals, including cancellations/changes.
/// Missing or malformed data never clears a previously valid timetable.
List<Map<String, Object?>>? blueCloudClasses(Object? state) {
  if (state is! Map) {
    return null;
  }
  final Object? pack = state['everytimeReminderFullPack'];
  if (pack is! Map) return null;
  final Object? intervals = pack['classCalendarIntervals'];
  if (intervals is! List || intervals.length > 1000) return null;
  final List<Map<String, Object?>> classes = <Map<String, Object?>>[];
  for (final Object? raw in intervals) {
    if (raw is! Map || raw['startAt'] is! String || raw['endAt'] is! String)
      return null;
    final DateTime? start = DateTime.tryParse(raw['startAt'] as String);
    final DateTime? end = DateTime.tryParse(raw['endAt'] as String);
    if (start == null || end == null || !end.isAfter(start)) return null;
    classes.add(<String, Object?>{
      'startAtMs': start.millisecondsSinceEpoch,
      'endAtMs': end.millisecondsSinceEpoch,
    });
  }
  classes.sort(
    (Map<String, Object?> a, Map<String, Object?> b) =>
        (a['startAtMs'] as int).compareTo(b['startAtMs'] as int),
  );
  return classes;
}

/// Newer schedule clients explicitly control whether resolved calendar
/// intervals suppress Pomodoro focus. Null means an older client omitted the
/// field; callers must preserve their current preference in that case.
bool? blueCloudBlocksPomodoroDuringClasses(Object? state) {
  if (state is! Map) return null;
  final Object? pack = state['everytimeReminderFullPack'];
  if (pack is! Map) return null;
  final Object? value = pack['blockPomodoroDuringIntervals'];
  return value is bool ? value : null;
}

/// Reads the per-course Pomodoro opt-in intervals exported by newer schedule
/// clients. Null means the server payload predates this field; an empty list
/// is an explicit choice to block no class intervals.
List<Map<String, Object?>>? blueCloudPomodoroBlockIntervals(Object? state) {
  if (state is! Map) return null;
  final Object? pack = state['everytimeReminderFullPack'];
  if (pack is! Map || !pack.containsKey('pomodoroBlockIntervals')) return null;
  final Object? intervals = pack['pomodoroBlockIntervals'];
  if (intervals is! List || intervals.length > 1000) return null;
  final List<Map<String, Object?>> classes = <Map<String, Object?>>[];
  for (final Object? raw in intervals) {
    if (raw is! Map || raw['startAt'] is! String || raw['endAt'] is! String) {
      return null;
    }
    final DateTime? start = DateTime.tryParse(raw['startAt'] as String);
    final DateTime? end = DateTime.tryParse(raw['endAt'] as String);
    if (start == null || end == null || !end.isAfter(start)) return null;
    classes.add(<String, Object?>{
      'startAtMs': start.millisecondsSinceEpoch,
      'endAtMs': end.millisecondsSinceEpoch,
    });
  }
  classes.sort(
    (Map<String, Object?> a, Map<String, Object?> b) =>
        (a['startAtMs'] as int).compareTo(b['startAtMs'] as int),
  );
  return classes;
}

/// Reads the selected-course intervals that exempt ordinary Pomodoro break
/// locks. An explicit empty list means no course is opted in; null means the
/// provider has not sent this field yet and allows legacy behavior to remain.
List<Map<String, Object?>>? blueCloudBreakLockExemptionIntervals(
  Object? state,
) {
  if (state is! Map) return null;
  final Object? pack = state['everytimeReminderFullPack'];
  if (pack is! Map ||
      !pack.containsKey('pomodoroBreakLockExemptionIntervals')) {
    return null;
  }
  final Object? intervals = pack['pomodoroBreakLockExemptionIntervals'];
  if (intervals is! List || intervals.length > 1000) return null;
  final List<Map<String, Object?>> classes = <Map<String, Object?>>[];
  for (final Object? raw in intervals) {
    if (raw is! Map || raw['startAt'] is! String || raw['endAt'] is! String) {
      return null;
    }
    final DateTime? start = DateTime.tryParse(raw['startAt'] as String);
    final DateTime? end = DateTime.tryParse(raw['endAt'] as String);
    if (start == null || end == null || !end.isAfter(start)) return null;
    classes.add(<String, Object?>{
      'startAtMs': start.millisecondsSinceEpoch,
      'endAtMs': end.millisecondsSinceEpoch,
    });
  }
  classes.sort(
    (Map<String, Object?> a, Map<String, Object?> b) =>
        (a['startAtMs'] as int).compareTo(b['startAtMs'] as int),
  );
  return classes;
}
