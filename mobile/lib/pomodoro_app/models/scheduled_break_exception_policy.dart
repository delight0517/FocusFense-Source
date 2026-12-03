/// Local-calendar date validation shared by CLI schedule exceptions.
String formatScheduledBreakDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

DateTime? parseScheduledBreakDate(Object? value) {
  if (value is! String || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value))
    return null;
  final List<int> parts = value.split('-').map(int.parse).toList();
  final DateTime parsed = DateTime(parts[0], parts[1], parts[2]);
  if (parsed.year != parts[0] ||
      parsed.month != parts[1] ||
      parsed.day != parts[2])
    return null;
  return parsed;
}

String validateScheduledBreakSkipDate(Object? value, {DateTime? now}) {
  final DateTime? parsed = parseScheduledBreakDate(value);
  if (parsed == null)
    throw const FormatException('date must be a real YYYY-MM-DD local date');
  final DateTime current = now ?? DateTime.now();
  if (parsed.isBefore(DateTime(current.year, current.month, current.day))) {
    throw const FormatException('date must be today or later');
  }
  return formatScheduledBreakDate(parsed);
}
