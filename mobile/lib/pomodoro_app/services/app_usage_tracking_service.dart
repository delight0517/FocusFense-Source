import 'dart:async';

import 'app_logger.dart';
import 'session_repository.dart';
import 'six_vpn_bridge_service.dart';

/// Foreground-app usage sampling, driven by [TimerEngine] roughly once
/// every 3 minutes while a focus session is running (see
/// `TimerEngine._appUsagePollEveryNTicks`) — intentionally coarse so it
/// never interferes with whatever the user is actually doing.
///
/// Per user request ("6vpn을 최대한 활용하는 방향으로"), this deliberately does
/// NOT read the OS foreground window itself — it asks the sibling 6VPN app
/// (already always running, already does exactly this Win32 read for its
/// own app-quota feature) via [SixVpnBridgeService.foregroundAppInfo]. The
/// feature is therefore active only when both apps are running together:
/// no 6VPN connection means no sample this tick, silently.
///
/// Feeds [SessionRepository.recordAppUsage] (raw log, for the totals shown
/// in 설정/로그) and [SessionRepository.autoTagFromApp] (the app -> genre-tag
/// auto-mapping: "많이 사용된 앱 -> 자동으로 태그 지정").
class AppUsageTrackingService {
  AppUsageTrackingService._();
  static final AppUsageTrackingService instance = AppUsageTrackingService._();

  final SessionRepository _repo = SessionRepository.instance;
  final SixVpnBridgeService _bridge = SixVpnBridgeService.instance;

  /// Fast in-run cache, populated as samples come in this process lifetime.
  /// The authoritative copy is now persisted locally (see
  /// [SessionRepository.updateAppExePath] / database_service.dart's v5
  /// migration — 2026-08-04, "대부분의 앱이 안 보여": paths used to be
  /// in-memory only, so any app not sampled again THIS run had no way to
  /// resolve an icon after a restart). Never included in any mac_sync/
  /// icloud_sync payload either way — strictly local either place it lives.
  final Map<String, String> _exePaths = <String, String>{};

  /// Synchronous, in-memory-only lookup — kept for callers that can't
  /// await; prefer [pathForExeAsync] when possible, since this misses any
  /// app not sampled yet in the CURRENT process lifetime.
  String? pathForExe(String exeName) => _exePaths[exeName.toLowerCase()];

  /// Memory first, then falls back to the persisted DB copy — resolves an
  /// icon for an app sampled in an earlier run today, not just this one.
  Future<String?> pathForExeAsync(String exeName) async {
    final String? cached = _exePaths[exeName.toLowerCase()];
    if (cached != null) return cached;
    return _repo.getAppExePath(exeName);
  }

  /// Samples the current foreground app once (via 6VPN) and, if one could
  /// be identified, logs [sampledSeconds] of usage against [sessionId] and
  /// runs the auto-tag-from-app rule. Never throws — any failure (6VPN not
  /// connected, request timeout, etc.) is swallowed and logged so a flaky
  /// read never disrupts the running timer.
  ///
  /// Returns the resolved tag for the sampled app (or null if untagged/no
  /// rule/no sample) — [TimerEngine] feeds this straight into
  /// [StudyModeService.onSample] so the app-detection auto-extend feature
  /// reuses this exact same sample instead of polling separately.
  Future<String?> sampleForSession(String sessionId, {required int sampledSeconds}) async {
    final ForegroundAppInfo? info = await _bridge.foregroundAppInfo();
    if (info == null) return null;
    if (info.path != null) {
      _exePaths[info.exeName.toLowerCase()] = info.path!;
    }
    try {
      await _repo.recordAppUsage(sessionId: sessionId, appExe: info.exeName, seconds: sampledSeconds);
      await _repo.autoTagFromApp(sessionId: sessionId, appExe: info.exeName);
      if (info.path != null) {
        unawaited(_repo.updateAppExePath(info.exeName, info.path!));
      }
      final Map<String, Object?>? rule = await _repo.getAppTagRule(info.exeName);
      final bool enabled = rule != null && (rule['enabled'] as int? ?? 0) == 1;
      return enabled ? rule['tag'] as String? : null;
    } catch (e) {
      AppLogger.instance.warn('app_usage: failed to record sample for ${info.exeName}: $e');
      return null;
    }
  }
}
