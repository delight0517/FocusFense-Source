import 'package:local_notifier/local_notifier.dart';

import 'app_logger.dart';

/// Thin wrapper over `local_notifier`'s native Windows toast — the app had
/// no user-visible alerting at all before this (phase changes only showed
/// up as a window-mode change or a log line; see @incident 2026-07-27c:
/// user described the timer/lock schedule as "말도 안되는 블락 시간" — i.e.
/// they couldn't tell what was about to happen or for how long until it
/// already had). Every call here is best-effort: a failed/unavailable
/// toast must never affect the timer or lock state, so all failures are
/// caught and logged, never rethrown.
class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  bool _initDone = false;
  final Map<String, DateTime> _lastShownTimes = {};

  /// Keywords that must NEVER be surfaced as annoying desktop toast notifications.
  /// Any background correction or duration clamping should be logged silently.
  static const List<String> _suppressedPhrases = [
    '비정상적인 차단 시간',
    '비정상적으로 긴 집중 시간',
    '보정했습니다',
    '자동으로 고쳤습니다',
  ];

  Future<void> init() async {
    if (_initDone) return;
    try {
      await localNotifier.setup(appName: 'Focus Fense');
      _initDone = true;
    } catch (e) {
      AppLogger.instance.warn('notification: setup failed: $e');
    }
  }

  Future<void> show(String title, String body) async {
    // 1. Permanent suppression for internal clamping/sanity notices
    for (final phrase in _suppressedPhrases) {
      if (title.contains(phrase) || body.contains(phrase)) {
        AppLogger.instance.info('notification: suppressed internal sanity notice: "$title" / "$body"');
        return;
      }
    }

    // 2. Anti-spam deduplication: identical notification throttled to at most once per 60 seconds
    final String key = '$title|$body';
    final DateTime now = DateTime.now();
    final DateTime? last = _lastShownTimes[key];
    if (last != null && now.difference(last).inSeconds < 60) {
      AppLogger.instance.info('notification: throttled repeated toast within 60s: "$title"');
      return;
    }
    _lastShownTimes[key] = now;

    try {
      await init();
      if (!_initDone) return;
      final LocalNotification n = LocalNotification(title: title, body: body);
      await n.show();
    } catch (e) {
      AppLogger.instance.warn('notification: show failed ("$title"): $e');
    }
  }
}
