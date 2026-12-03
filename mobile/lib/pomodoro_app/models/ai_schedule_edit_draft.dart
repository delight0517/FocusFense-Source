import 'duration_override_rule.dart';

/// A validated replacement set for existing Pomodoro schedule rules.
/// Nothing is persisted until the user approves the preview.
class AiScheduleEditDraft {
  const AiScheduleEditDraft({required this.rules, required this.changedIds});

  final List<DurationOverrideRule> rules;
  final Set<String> changedIds;

  static AiScheduleEditDraft? tryParse(
    Object? raw,
    List<DurationOverrideRule> existing,
  ) {
    if (raw is! Map || raw['updates'] is! List || existing.isEmpty) return null;
    final List<dynamic> updates = raw['updates'] as List<dynamic>;
    if (updates.isEmpty) return null;

    final Map<String, DurationOverrideRule> byId = {
      for (final DurationOverrideRule rule in existing) rule.id: rule,
    };
    final Map<String, DurationOverrideRule> replacements = {};
    for (final Object? item in updates) {
      if (item is! Map) return null;
      final Object? idValue = item['id'];
      if (idValue is! String || !byId.containsKey(idValue)) return null;
      final DurationOverrideRule old = byId[idValue]!;
      if (replacements.containsKey(idValue)) return null;

      final int? start = _clock(item['startTime'], allowEndOfDay: false);
      final int? end = _clock(item['endTime'], allowEndOfDay: true);
      final int? focus = _boundedInt(item['focusMin'], 1, 240);
      final int? rest = _boundedInt(item['breakMin'], 1, 60);
      final Object? autoStartValue = item['autoStart'];
      if (start == null ||
          end == null ||
          focus == null ||
          rest == null ||
          (autoStartValue != null && autoStartValue is! bool) ||
          start == end) {
        return null;
      }
      final bool autoStart = autoStartValue as bool? ?? old.autoStart;
      if (start == old.startMinute &&
          end == old.endMinute &&
          focus == old.focusMin &&
          rest == old.breakMin &&
          autoStart == old.autoStart) {
        return null;
      }
      replacements[idValue] = DurationOverrideRule(
        id: old.id,
        day: old.day,
        startMinute: start,
        endMinute: end,
        focusMin: focus,
        breakMin: rest,
        autoStart: autoStart,
        source: old.source,
      );
    }

    final List<DurationOverrideRule> next = existing
        .map((DurationOverrideRule rule) => replacements[rule.id] ?? rule)
        .toList(growable: false);
    return AiScheduleEditDraft(
      rules: next,
      changedIds: replacements.keys.toSet(),
    );
  }

  static int? _boundedInt(Object? value, int min, int max) =>
      value is int && value >= min && value <= max ? value : null;

  static int? _clock(Object? value, {required bool allowEndOfDay}) {
    if (value is! String) return null;
    final RegExpMatch? match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(value);
    if (match == null) return null;
    final int? hour = int.tryParse(match.group(1)!);
    final int? minute = int.tryParse(match.group(2)!);
    if (hour == null || minute == null || minute > 59) return null;
    if (allowEndOfDay && hour == 24 && minute == 0) return 1440;
    if (hour > 23) return null;
    return hour * 60 + minute;
  }
}
