/// Read-only display evidence from FocusFense, never a Pomodoro deadline.
class GameRestForecast {
  const GameRestForecast({
    required this.endsAt,
    required this.maxSeconds,
    this.title,
  });
  final String? title;
  final DateTime endsAt;
  final int maxSeconds;
  int remainingAt(DateTime now) {
    final ms = endsAt.difference(now).inMilliseconds;
    return (ms > 0 ? (ms + 999) ~/ 1000 : 0).clamp(0, maxSeconds);
  }

  static GameRestForecast? fromResponse(Object? raw, DateTime now) {
    if (raw is! Map || raw['ok'] != true || raw['resource'] != 'game-rest') {
      return null;
    }
    final data = raw['data'];
    if (data is! Map ||
        data['active'] != true ||
        data['source'] != 'FocusFense') {
      return null;
    }
    final limit = data['usageLimit'];
    if (limit is! Map ||
        limit['configured'] != true ||
        limit['kind'] != 'pooled-daily-game') {
      return null;
    }
    final remaining = limit['remainingSeconds'], max = limit['maxSeconds'];
    final sample = DateTime.tryParse('${limit['sampledAt']}');
    final end = DateTime.tryParse('${limit['estimatedEndAt']}');
    final observed = DateTime.tryParse('${data['observedAt']}');
    if (remaining is! int ||
        max is! int ||
        max <= 0 ||
        max > 86400 ||
        remaining < 0 ||
        remaining > max ||
        sample == null ||
        end == null ||
        observed == null) {
      return null;
    }
    final age = now.difference(observed).inMilliseconds;
    final sampleAge = now.difference(sample).inMilliseconds;
    if (age < -2000 ||
        age > 15000 ||
        sampleAge < -2000 ||
        sampleAge > 30000 ||
        (end.difference(sample).inSeconds - remaining).abs() > 1) {
      return null;
    }
    final rawTitle = data['activityTitle'];
    final title = rawTitle is String && rawTitle.trim().isNotEmpty
        ? rawTitle.trim()
        : null;
    return GameRestForecast(endsAt: end, maxSeconds: max, title: title);
  }
}
