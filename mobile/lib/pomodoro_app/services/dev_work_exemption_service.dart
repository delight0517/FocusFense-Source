import 'app_logger.dart';
import 'settings_service.dart';
import 'six_vpn_bridge_service.dart';

/// "클로드로 작업 중일 땐 자동 잠금/자동 타이머 재시작이 끼어들지 말 것" — 2026-08-18
/// user report: 포모도로 타이머가 10분 동안 4번 시작됨(자동 집중 시작이 반복 트리거된
/// 것으로 보임), 사용자 본인 추정: "클로드로 작업하느라 그런 것 같다". Same shape as
/// [CallExemptionService] (foreground-app match -> suppress), but for
/// dev-tool apps (terminal/IDE/Claude Code) instead of call apps.
///
///  - [AutoTimerService]: don't auto-start a NEW focus session while dev
///    work is in the foreground (a session already running is never
///    interrupted by this — same "never touch an in-flight session"
///    principle as every other exemption in this file's siblings).
///
/// @incident 2026-08-21: this used to also gate [TimerEngine.shouldStrictLockNow]
/// (skip strict-lock while dev work is in the foreground) — removed. User
/// turned "실제 잠금" on explicitly and it silently never engaged because a
/// terminal/Claude Code was in the foreground. Per timer1/CLAUDE.md's
/// 2026-07-24 rule, an explicitly-enabled strict lock must be inescapable —
/// no foreground-app exemption may skip it. Auto-timer-start suppression
/// (above) is a different, non-safety-critical decision and is unaffected.
///
/// Root-cause note (2026-08-18 investigation): no single conclusive
/// mechanism was found in the log-free static read for "4 starts in 10
/// minutes" specifically, but the most likely contributing factor is
/// documented in [HumanInputPresenceService]'s class doc — the real
/// keyboard hook is currently disabled (crash-loop, see that file), so
/// [AutoTimerService] falls back to `GetLastInputInfo`, which cannot tell
/// AI-tool-driven `SendInput` apart from the user's own typing. This
/// service does not fix that fallback (out of scope, see the crash note),
/// it adds an independent, coarser safety net: regardless of which input
/// signal fed the streak, don't let auto-start/auto-lock fire while the
/// foreground app itself is visibly a dev tool.
class DevWorkExemptionService {
  DevWorkExemptionService._();
  static final DevWorkExemptionService instance = DevWorkExemptionService._();

  final SettingsService _settings = SettingsService.instance;

  // Comma-separated, case-insensitive exe names. Covers the common ways
  // Claude Code / an AI coding assistant is actually driven on this PC:
  // a terminal (Windows Terminal, legacy conhost, PowerShell, cmd) or an
  // IDE with an integrated terminal (VS Code, Cursor).
  static const String _kDefaultApps = 'WindowsTerminal.exe,powershell.exe,pwsh.exe,cmd.exe,'
      'conhost.exe,Code.exe,Cursor.exe,claude.exe';

  /// True if the current foreground app looks like dev-tool/Claude-Code
  /// work — callers should skip auto-lock/auto-timer-start (and log why)
  /// when this returns true. Foreground-only (unlike
  /// [CallExemptionService], which also scans background processes) —
  /// intentional: a call can legitimately run in the background while you
  /// do something else, but "doing dev work" specifically means it's what
  /// you're looking at right now.
  Future<bool> isDoingDevWorkNow() async {
    final bool enabled = await _settings.getBool(SettingsService.kDevWorkExemptionEnabled, true);
    if (!enabled) return false;

    final String csv = await _settings.getString(SettingsService.kDevWorkExemptionApps, _kDefaultApps) ?? _kDefaultApps;
    final Set<String> devExes = csv
        .split(',')
        .map((String s) => s.trim().toLowerCase())
        .where((String s) => s.isNotEmpty)
        .toSet();
    if (devExes.isEmpty) return false;

    final String? fg = await SixVpnBridgeService.instance.foregroundAppExeName();
    if (fg != null && devExes.contains(fg.toLowerCase())) {
      AppLogger.instance.info('dev_work_exemption: foreground app "$fg" matches dev-tool list — suppressing auto-lock/auto-timer-start');
      return true;
    }
    return false;
  }
}
