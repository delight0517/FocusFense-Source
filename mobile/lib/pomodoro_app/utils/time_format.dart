String formatMmSs(int totalSeconds) {
  final int s = totalSeconds < 0 ? 0 : totalSeconds;
  final int m = s ~/ 60;
  final int sec = s % 60;
  return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
}

/// e.g. "1시간 12분" / "34분"
String formatHm(int totalSeconds) {
  final int s = totalSeconds < 0 ? 0 : totalSeconds;
  final int h = s ~/ 3600;
  final int m = (s % 3600) ~/ 60;
  if (h > 0) return '$h시간 $m분';
  return '$m분';
}
