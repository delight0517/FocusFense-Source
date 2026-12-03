import 'dart:convert';

import 'app_logger.dart';
import 'notification_service.dart';
import 'settings_service.dart';

/// "예측 밖의 스캔, 이상한 활동을 log로 만들어서 Claude가 알고 끌 수 있게"
/// (2026-08-01 user request). Two jobs:
///
/// 1. [checkRate] — a generic per-key rate limiter any call site can use to
///    ask "is this happening way more often than it should?" (a network
///    scan firing every few seconds instead of every 20s, a keyboard hook
///    installing/uninstalling in a tight loop, a lock triggering
///    repeatedly with no legitimate cause). Exceeding the threshold logs to
///    [AppLogger.anomaly] AND fires a user-visible notification — this is
///    deliberately loud, not just a log line nobody reads, because the
///    whole point is catching a "곤란한 상황" before it drags on.
/// 2. [recordStartupAndCheckCrashLoop] — self-detects a crash loop from
///    INSIDE the app (no need to go spelunking in Windows Event Viewer,
///    which is how the 2026-07-28 HumanInputPresenceService crash-loop
///    incident was actually found). If this app has (re)started an
///    abnormal number of times in a short window, it's almost certainly
///    crashing on startup or being killed and restarted by a watchdog. It
///    used to auto-flip [SettingsService.kLockFeatureDisabled] as a
///    precaution when this fired, but that backfired in practice: unrelated
///    restart churn (e.g. the Claude desktop app's MSIX update loop
///    repeatedly relaunching things around the same time) tripped this and
///    silently turned off the lock the user had deliberately turned on —
///    defeating the whole point of the feature right when they wanted it.
///    2026-08-21 (user request, "이제는 필요없어"): now only logs+notifies,
///    same loud visibility as before, but never touches
///    [SettingsService.kLockFeatureDisabled] itself. Deliberate re-enable
///    or disable of lock features stays a user decision made in Settings
///    (or the panic-button EmergencyUnlockService), not something this
///    heuristic decides on its own.
class AnomalyGuardService {
  AnomalyGuardService._();
  static final AnomalyGuardService instance = AnomalyGuardService._();

  final SettingsService _settings = SettingsService.instance;
  final Map<String, List<DateTime>> _callTimes = <String, List<DateTime>>{};
  final Map<String, DateTime> _lastReportedAt = <String, DateTime>{};
  final Map<String, int> _suppressedCalls = <String, int>{};

  /// Returns true (and logs+notifies) if [key] has been called more than
  /// [maxCalls] times within [window] — including this call. [description]
  /// is a short human-readable label used in the log/notification, e.g.
  /// "와이파이 서브넷 스캔" or "키보드 잠금 훅 설치".
  bool checkRate(
    String key, {
    required int maxCalls,
    required Duration window,
    required String description,
  }) {
    final DateTime now = DateTime.now();
    final List<DateTime> times = _callTimes.putIfAbsent(key, () => <DateTime>[]);
    times.add(now);
    times.removeWhere((DateTime t) => now.difference(t) > window);

    if (times.length <= maxCalls) {
      _lastReportedAt.remove(key);
      _suppressedCalls.remove(key);
      return false;
    }

    final DateTime? lastReported = _lastReportedAt[key];
    if (lastReported != null && now.difference(lastReported) < window) {
      _suppressedCalls.update(key, (int count) => count + 1, ifAbsent: () => 1);
      return true;
    }

    final int suppressed = _suppressedCalls.remove(key) ?? 0;
    _lastReportedAt[key] = now;
    final String repeatSummary = suppressed == 0
        ? ''
        : ' (이전 알림 뒤 추가 ${suppressed}회는 묶어서 기록)';

    AppLogger.instance.anomaly(
      '$description이(가) ${window.inSeconds}초 동안 ${times.length}번 발생 — 정상 범위(최대 $maxCalls회)를 '
      '벗어났습니다$repeatSummary (key=$key).',
    );
    NotificationService.instance.show(
      '이상 활동 감지: $description',
      '${window.inSeconds}초 동안 ${times.length}번 반복됐습니다$repeatSummary — 진단 탭에서 로그를 확인해주세요',
    );
    return true;
  }

  static const String _kRecentLaunchesKey = 'anomaly_guard.recent_launches_json';
  static const int _kCrashLoopThreshold = 4;
  static const Duration _kCrashLoopWindow = Duration(minutes: 10);

  /// Call once near the very start of `main()`. Persists this launch's
  /// timestamp alongside recent ones (settings-JSON, survives the crash
  /// that's presumably about to be checked for) and flags a crash loop if
  /// too many launches landed within [_kCrashLoopWindow].
  Future<void> recordStartupAndCheckCrashLoop() async {
    final DateTime now = DateTime.now();
    final String raw = await _settings.getString(_kRecentLaunchesKey, '[]') ?? '[]';
    List<DateTime> launches;
    try {
      final Object? decoded = jsonDecode(raw);
      launches = decoded is List
          ? decoded.whereType<String>().map(DateTime.parse).toList()
          : <DateTime>[];
    } catch (_) {
      launches = <DateTime>[];
    }
    launches.removeWhere((DateTime t) => now.difference(t) > _kCrashLoopWindow);
    launches.add(now);
    await _settings.setString(
      _kRecentLaunchesKey,
      jsonEncode(launches.map((DateTime t) => t.toIso8601String()).toList()),
    );

    if (launches.length < _kCrashLoopThreshold) return;

    AppLogger.instance.anomaly(
      '앱이 최근 ${_kCrashLoopWindow.inMinutes}분 동안 ${launches.length}번 (재)시작됨 — 크래시 루프 의심 '
      '(잠금 기능은 건드리지 않음, 진단 탭에서 로그만 확인).',
    );
    NotificationService.instance.show(
      '이상 활동 감지: 반복 재시작(크래시 루프 의심)',
      '최근 ${_kCrashLoopWindow.inMinutes}분 동안 ${launches.length}번 시작됐습니다 — 진단 탭에서 로그를 확인해주세요',
    );
  }
}
