/// A validated, unsaved weekly focus-duration schedule returned by the local
/// AI. It becomes a real rule only after the user reviews and approves it.
class AiScheduleDraft {
  const AiScheduleDraft({
    required this.name,
    required this.days,
    required this.startMinute,
    required this.endMinute,
    required this.focusMin,
    required this.breakMin,
    required this.autoStart,
  });

  final String name;

  /// 0=Mon..6=Sun, matching DurationOverrideRule.
  final List<int> days;
  final int startMinute;
  final int endMinute;
  final int focusMin;
  final int breakMin;
  final bool autoStart;

  static AiScheduleDraft? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? daysRaw = raw['days'];
    final int? start = _parseTime(raw['startTime']);
    final int? end = _parseTime(raw['endTime']);
    final Object? nameRaw = raw['name'];
    final Object? focusRaw = raw['focusMin'];
    final Object? breakRaw = raw['breakMin'];
    if (daysRaw is! List ||
        start == null ||
        end == null ||
        nameRaw is! String ||
        nameRaw.trim().isEmpty ||
        focusRaw is! int ||
        breakRaw is! int) {
      return null;
    }
    final List<int> days = daysRaw.whereType<int>().toSet().toList()..sort();
    if (daysRaw.any((Object? day) => day is! int) ||
        days.length != daysRaw.length ||
        days.isEmpty ||
        days.any((int d) => d < 0 || d > 6) ||
        start == end ||
        focusRaw < 1 ||
        focusRaw > 240 ||
        breakRaw < 1 ||
        breakRaw > 60) {
      return null;
    }
    final String cleanName = nameRaw.trim();
    return AiScheduleDraft(
      name: cleanName.length > 80 ? cleanName.substring(0, 80) : cleanName,
      days: days,
      startMinute: start,
      endMinute: end,
      focusMin: focusRaw,
      breakMin: breakRaw,
      autoStart: raw['autoStart'] == true,
    );
  }

  static int? _parseTime(Object? raw) {
    if (raw is! String) return null;
    final RegExpMatch? match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(raw);
    if (match == null) return null;
    final int? hour = int.tryParse(match.group(1)!);
    final int? minute = int.tryParse(match.group(2)!);
    if (hour == null || minute == null || hour > 23 || minute > 59) return null;
    return hour * 60 + minute;
  }
}
