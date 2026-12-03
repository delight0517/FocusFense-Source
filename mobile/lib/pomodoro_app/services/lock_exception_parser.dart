import '../models/lock_exception_intent.dart';

/// Parses a short Korean chat message into a "don't lock the computer during
/// this window" time range. Deliberately narrow (see
/// [LockExceptionIntent]'s doc) — this only ever needs to answer "when does
/// the exception start, and when does it end", not classify domains/apps/
/// categories the way 6VPN's chat scheduler does.
///
/// Supported patterns (checked in order):
/// 1. "지금부터 N시간|분(동안)?" — relative to now.
/// 2. "[오늘|내일|<요일>] [오전|오후] H[:MM]시 [부터|~|-] [오전|오후] H[:MM]시 [까지]"
/// 3. Bare "H시~H시" with no day — assumed today, rolled to tomorrow if the
///    whole window has already passed.
///
/// Returns null if nothing recognizable was found — the caller should show
/// a plain "이해하지 못했어요, 예: '오늘 오후 2시부터 4시까지 수업'" style
/// hint rather than silently doing nothing.
class LockExceptionParser {
  LockExceptionParser._();

  static const List<String> _weekdayNames = <String>[
    '월',
    '화',
    '수',
    '목',
    '금',
    '토',
    '일',
  ];

  static LockExceptionIntent? parse(String message, {DateTime? now}) {
    final DateTime nowDt = now ?? DateTime.now();
    final String text = message.trim();
    if (text.isEmpty) return null;

    final LockExceptionIntent? relative = _parseRelative(text, nowDt);
    if (relative != null) return relative;

    final explicit = _parseExplicitRange(text, nowDt);
    if (explicit != null) return explicit;

    // A temporary release without a duration is always a bounded exception.
    // Never reinterpret a malformed explicit duration as the default.
    if (RegExp(r'(지금|일단|잠깐|임시)').hasMatch(text) &&
        RegExp(r'(해제|풀어|잠그지|끄기|꺼\s*줘)').hasMatch(text) &&
        !RegExp(r'\d|시간|분|내일|요일|영구|항상|계속').hasMatch(text)) {
      return LockExceptionIntent(
        startAtMs: nowDt.millisecondsSinceEpoch,
        endAtMs: nowDt.add(const Duration(hours: 3)).millisecondsSinceEpoch,
        reasonLabel: _extractReason(text),
        confidence: 0.9,
      );
    }
    return null;
  }

  /// "지금부터 2시간", "지금부터 90분(동안)"
  static LockExceptionIntent? _parseRelative(String text, DateTime now) {
    final RegExpMatch? m = RegExp(r'지금부터\s*(\d+)\s*(시간|분)').firstMatch(text);
    if (m == null) return null;
    final int amount = int.parse(m.group(1)!);
    if (amount <= 0) return null;
    final bool isHours = m.group(2) == '시간';
    final Duration dur = isHours
        ? Duration(hours: amount)
        : Duration(minutes: amount);
    return LockExceptionIntent(
      startAtMs: now.millisecondsSinceEpoch,
      endAtMs: now.add(dur).millisecondsSinceEpoch,
      reasonLabel: _extractReason(text),
      confidence: 0.9,
    );
  }

  /// 오전/새벽/아침 all read as AM; 오후/낮/저녁/밤 all read as PM (for a
  /// bare hour < 12 — "밤 11시" is already unambiguous either way).
  static const Set<String> _amWords = <String>{'오전', '새벽', '아침'};
  static const Set<String> _pmWords = <String>{'오후', '낮', '저녁', '밤'};

  /// "오늘/내일/<요일> [시간대] H[:MM]시 ~ [시간대] H[:MM]시"
  static LockExceptionIntent? _parseExplicitRange(String text, DateTime now) {
    const String periodGroup = '(오전|오후|새벽|아침|낮|저녁|밤)';
    final RegExpMatch? times = RegExp(
      '$periodGroup?\\s*(\\d{1,2})(?::(\\d{2}))?\\s*시\\s*(?:반)?\\s*(?:부터|~|-|에서)\\s*'
      '$periodGroup?\\s*(\\d{1,2})(?::(\\d{2}))?\\s*시\\s*(?:반)?\\s*(?:까지)?',
    ).firstMatch(text);
    if (times == null) return null;

    final DateTime day = _resolveDay(text, now);

    int startHour = int.parse(times.group(2)!);
    final int startMin = times.group(3) != null
        ? int.parse(times.group(3)!)
        : 0;
    final String? startPeriod = times.group(1);
    if (_pmWords.contains(startPeriod) && startHour < 12) startHour += 12;
    if (_amWords.contains(startPeriod) && startHour == 12) startHour = 0;

    int endHour = int.parse(times.group(5)!);
    final int endMin = times.group(6) != null ? int.parse(times.group(6)!) : 0;
    final String? endPeriod = times.group(4);
    if (_pmWords.contains(endPeriod) && endHour < 12) endHour += 12;
    if (_amWords.contains(endPeriod) && endHour == 12) endHour = 0;
    // No explicit time-of-day word on the end time but the start was PM
    // and the plain end hour is smaller (e.g. "오후 2시부터 4시까지") —
    // carry the PM-ness forward, matching how people actually say these.
    if (endPeriod == null &&
        _pmWords.contains(startPeriod) &&
        endHour < 12 &&
        endHour <= startHour) {
      endHour += 12;
    }

    DateTime start = DateTime(
      day.year,
      day.month,
      day.day,
      startHour,
      startMin,
    );
    DateTime end = DateTime(day.year, day.month, day.day, endHour, endMin);
    if (!end.isAfter(start)) {
      end = end.add(const Duration(days: 1)); // overnight window (e.g. 22시~2시)
    }

    return LockExceptionIntent(
      startAtMs: start.millisecondsSinceEpoch,
      endAtMs: end.millisecondsSinceEpoch,
      reasonLabel: _extractReason(text),
      confidence:
          text.contains('오늘') ||
              text.contains('내일') ||
              _weekdayNames.any(text.contains)
          ? 0.9
          : 0.6,
    );
  }

  static DateTime _resolveDay(String text, DateTime now) {
    final DateTime today = DateTime(now.year, now.month, now.day);
    if (text.contains('내일')) return today.add(const Duration(days: 1));
    if (text.contains('오늘')) return today;

    for (int i = 0; i < _weekdayNames.length; i++) {
      if (text.contains('${_weekdayNames[i]}요일')) {
        final int targetWeekday = i + 1; // DateTime.weekday: 1=Mon..7=Sun
        int delta = targetWeekday - now.weekday;
        if (delta < 0) delta += 7;
        return today.add(Duration(days: delta));
      }
    }
    return today; // no day mentioned -> assume today
  }

  /// Best-effort human label for the audit log/preview — strips the
  /// recognized time phrases and connector words, keeps whatever's left
  /// (usually the actual reason, e.g. "수업 있어서" -> "수업").
  static String _extractReason(String text) {
    String cleaned = text
        .replaceAll(RegExp(r'(오늘|내일|[월화수목금토일]요일)'), '')
        .replaceAll(RegExp(r'지금부터\s*\d+\s*(시간|분)\s*(동안)?'), '')
        .replaceAll(
          RegExp(
            r'(오전|오후|새벽|아침|낮|저녁|밤)?\s*\d{1,2}(?::\d{2})?\s*시\s*(반)?\s*(부터|~|-|에서|까지)?',
          ),
          '',
        )
        .replaceAll(
          RegExp(r'(잠그지\s*마|잠금\s*(끄기|해제|풀어줘|풀어)|잠그지\s*말아줘|락\s*(끄기|해제))'),
          '',
        )
        .replaceAll(RegExp(r'있어서|이라서|때문에|라서'), '')
        .trim();
    cleaned = cleaned.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
    return cleaned.isEmpty ? '(사유 없음)' : cleaned;
  }
}
