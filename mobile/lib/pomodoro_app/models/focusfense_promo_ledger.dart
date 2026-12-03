import 'dart:convert';

/// Persistable local-calendar-day impression ledger for the FocusFense card.
class FocusFensePromoLedger {
  const FocusFensePromoLedger({required this.day, required this.count});

  static const int dailyLimit = 3;
  final String day;
  final int count;

  static String dayKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  static FocusFensePromoLedger? decode(String? raw) {
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map ||
          decoded['day'] is! String ||
          decoded['count'] is! int ||
          (decoded['count'] as int) < 0) {
        return null;
      }
      return FocusFensePromoLedger(
        day: decoded['day'] as String,
        count: decoded['count'] as int,
      );
    } on FormatException {
      return null;
    }
  }

  FocusFensePromoLedger? nextImpression(DateTime now) {
    final String today = dayKey(now);
    final int todayCount = day == today ? count : 0;
    if (todayCount >= dailyLimit) return null;
    return FocusFensePromoLedger(day: today, count: todayCount + 1);
  }

  String encode() => jsonEncode(<String, Object>{'day': day, 'count': count});
}
