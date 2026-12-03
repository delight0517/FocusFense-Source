import 'dart:async';
import 'dart:io' show Platform;

import '../../services/bedtime_slowdown_policy.dart';
import '../../services/frontmost_app_channel.dart';
import '../../services/reward_delay_gate_service.dart';

import 'app_logger.dart';
import 'activity_focus_starter.dart';
import 'human_input_presence_service.dart';
import 'settings_service.dart';
import 'schedule_audit_service.dart';

/// "작업 시작하면 자동으로 집중 타이머 시작" (설정 tab, ON by default).
///
/// Only runs while the timer is idle. Uses [HumanInputPresenceService]
/// (real, non-injected keyboard/mouse events only — see that class for why
/// `GetLastInputInfo` can't be trusted here) to detect "the user is
/// working" — this alone is sufficient and required.
///
/// @incident 2026-07-25 ("열심히 일 중인데 타이머가 트래킹을 안 함"): this used
/// to ALSO hard-require `SixVpnBridgeService.isConnected` on every single
/// tick, mirroring 6VPN's own "only trust real signals" philosophy — but
/// 6VPN's loopback connection flaps (connects/disconnects every few
/// minutes under completely normal conditions, see its own health-check
/// log), and every disconnect blip reset the ENTIRE streak back to zero
/// regardless of how long the user had genuinely been typing. In practice
/// this made the feature nearly unusable even when enabled. Genuine
/// hardware input presence (see [HumanInputPresenceService]) is already
/// the real "is a human actually here" signal 6VPN's own philosophy is
/// built on — it doesn't need a second, flakier system to also agree.
/// 6VPN connectivity is now purely a BONUS: if present, its distraction
/// data still feeds into stats via [SixVpnBridgeService] elsewhere in the
/// app, but it no longer gates whether this feature can fire at all.
///
/// After [SettingsService.kAutoTimerThresholdMin] (default 5 minutes — see
/// note below) of activity, auto-starts a focus session exactly once. Short
/// input gaps are fine; the streak resets only after [kIdleGapMs] without
/// observed input. It then stays quiet until the timer returns to idle again.
///
/// @incident 2026-07-23: shipped with a 60s threshold, which turned out to
/// be far too eager — just unlocking the PC and opening a couple of apps
/// after getting home is easily 60+ continuous seconds of mouse/keyboard
/// activity, so focus auto-started before the user had actually decided to
/// work. Raised the default to 5 minutes and made it configurable, and
/// added streak-level logging (not just the final trigger) so a future
/// "why did this fire" report can be diagnosed from the log file alone.
///
/// @incident 2026-07-27g/i: `GetLastInputInfo` can't distinguish a real
/// keypress from an AI coding assistant's own `SendInput` — an earlier fix
/// tried foreground-app exclusion (skip counting input while claude.exe was
/// frontmost), but that wrongly reset the streak even while the USER was
/// genuinely typing into an AI app themselves ("내가 자판을 두들기며 작업하고
/// 있는데 왜 인정을 안해주냐"). Switched to [HumanInputPresenceService], which
/// reads Windows' own per-event injected-flag — real hardware input counts
/// regardless of which app is frontmost; an AI agent's own `SendInput`
/// activity never does, with no foreground-app guessing involved.
class AutoTimerService {
  AutoTimerService._();
  static final AutoTimerService instance = AutoTimerService._();

  // Input hooks aggregate hardware events in native memory, so checking every
  // two seconds was needlessly frequent. Five-second checks keep startup
  // responsive to within five seconds while cutting idle polling by 60%.
  static const Duration kPollInterval = Duration(seconds: 5);
  // Productivity AI apps are timer intents even when their assistant emits
  // the visible keyboard events, which the human-input hook correctly ignores.
  static const Set<String> _kAiWorkFocusExes = <String>{
    'antigravity.exe',
    'chatgpt.exe',
  };
  static const Duration _kStartRequestRetryDelay = Duration(seconds: 30);
  // A long locally-observed idle period is treated like a Windows resume:
  // after the first real input, start once without waiting for another full
  // five-minute activity streak. This mirrors WakeLockService's local
  // morning-resume threshold and still requires verified physical input.
  static const int kLongIdleResumeStartMs = 30 * 60 * 1000;
  // @incident 2026-07-27h ("컴터 켜고 계속 작업했는데 타이머가 안 돌아감"): this was
  // 4000ms — any 4s pause (reading a line, thinking before typing, moving
  // the mouse then stopping) reset the ENTIRE 5-minute streak back to zero.
  // Live log showed streaks dying every 5-16s ("gap of 4328ms", "5875ms",
  // "5609ms" ...), so the 5-minute threshold was, in practice, unreachable
  // during completely normal work. Raised to tolerate realistic pauses
  // while still resetting on genuinely walking away.
  //
  // A person can read, think, or pause briefly (30s–90s) between real inputs
  // during normal 5-minute work. Keep the activity streak alive through gaps
  // up to 90 seconds (1m 30s), and reset if genuine hardware input pauses
  // longer than 90s (AI-injected SendInput is excluded by HumanInputPresenceService).
  static const int kIdleGapMs = 90000;

  final SettingsService _settings = SettingsService.instance;

  Timer? _pollTimer;
  DateTime? _startRequestAt;
  DateTime? _activeStreakStartedAt;
  bool _streakLoggedStart = false;
  void Function()? _onShouldStartFocus;
  bool Function()? _isIdle;

  bool get isRunning => _pollTimer != null;
  bool _startOnFirstHumanInput = false;

  /// How long the current genuine-activity streak has been running, or
  /// null if none is in progress — used by [SelfCheckService] so "자동
  /// 집중 시작이 왜 안 켜지는지" is visible at a glance in the Diagnostics
  /// tab instead of requiring a log-file read every time.
  Duration? get currentStreakLength {
    final DateTime? startedAt = _activeStreakStartedAt;
    return startedAt == null ? null : DateTime.now().difference(startedAt);
  }

  // Debugging aids added 2026-07-28 (user request: "이러한 사실 디버깅할 수
  // 있도록 필요 정보 다 로그에 남겨줘") after HumanInputPresenceService's hooks
  // had to be temporarily disabled (see main.dart — crash-looping,
  // 0xc0000409) without anything logging that this feature was now
  // structurally unable to fire as a result. Without the hook installed,
  // msSinceLastGenuineInput() always returns a sentinel "never" value, so
  // every tick silently resets the streak with no visible signal in the
  // log that the ROOT cause is "the genuine-input hook isn't running" as
  // opposed to "the user genuinely hasn't been active long enough". These
  // two are indistinguishable from the old log output alone.
  bool _loggedNotInstalledWarning = false;
  bool _longIdleResumeArmed = false;
  DateTime? _studyTargetStreakStartedAt;
  String? _studyTargetStreakExe;
  DateTime? _lastHeartbeatAt;
  DateTime? _lastInputWaitLogAt;
  static const Duration _kHeartbeatInterval = Duration(seconds: 30);

  void start(
    void Function() onShouldStartFocus, {
    bool startOnFirstHumanInput = false,
    bool Function()? isIdle,
  }) {
    _startOnFirstHumanInput = _startOnFirstHumanInput || startOnFirstHumanInput;
    _startRequestAt = null;
    _isIdle = isIdle ?? _isIdle;
    if (isRunning) {
      _onShouldStartFocus = onShouldStartFocus;
      return;
    }
    _onShouldStartFocus = onShouldStartFocus;
    _activeStreakStartedAt = null;
    _streakLoggedStart = false;
    _longIdleResumeArmed = false;
    _studyTargetStreakStartedAt = null;
    _studyTargetStreakExe = null;
    _pollTimer = Timer.periodic(kPollInterval, (_) => _tick());
  }

  void stop() {
    _startOnFirstHumanInput = false;
    _startRequestAt = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _activeStreakStartedAt = null;
    _streakLoggedStart = false;
    _longIdleResumeArmed = false;
    _studyTargetStreakStartedAt = null;
    _studyTargetStreakExe = null;
    _onShouldStartFocus = null;
    _isIdle = null;
  }

  Future<void> _tick() async {
    if (_isIdle != null && !_isIdle!()) {
      _startRequestAt = null;
      _resetStreak();
      _resetStudyTargetStreak();
      return;
    }
    final bool enabled = await _settings.getBool(
      SettingsService.kAutoTimerEnabled,
      true,
    );
    if (!enabled) {
      _resetStreak();
      _resetStudyTargetStreak();
      return;
    }

    // A designated reading/writing app can be active for minutes with no
    // keyboard or mouse events. Count a stable, user-configured study target
    // as focus intent while the app is in the foreground. Keep scheduled night
    // protection authoritative even when this auto-start path is enabled.
    if (BedtimeSlowdownService.instance.currentStatus.sleepLockActive) {
      _resetStreak(reason: 'scheduled night lock is active');
      _resetStudyTargetStreak();
      return;
    }
    if (_startRequestAt != null) {
      final Duration pendingFor = DateTime.now().difference(_startRequestAt!);
      if (pendingFor < _kStartRequestRetryDelay) return;
      _startRequestAt = null;
      AppLogger.instance.warn(
        'auto_timer: start request did not leave idle phase; retrying after '
        '${pendingFor.inSeconds}s',
      );
    }

    if (Platform.isWindows) {
      await RewardDelayGateService.instance.refreshGateCacheIfStale();
      final FrontmostAppSnapshot? foreground = await FrontmostAppChannel
          .instance
          .getFrontmost();
      final String bundle = foreground?.bundleId ?? '';
      final String exe = bundle.toLowerCase().startsWith('win|')
          ? bundle.substring(4)
          : '';
      if (RewardDelayGateService.instance.isTrackedWindowsApp(exe) ||
          _kAiWorkFocusExes.contains(exe)) {
        final DateTime now = DateTime.now();
        if (_studyTargetStreakExe != exe ||
            _studyTargetStreakStartedAt == null) {
          _studyTargetStreakExe = exe;
          _studyTargetStreakStartedAt = now;
          AppLogger.instance.info(
            'auto_timer: configured study target foreground streak started ($exe)',
          );
        }
        final int thresholdMin = await _settings.getInt(
          SettingsService.kAutoTimerThresholdMin,
          5,
        );
        final Duration threshold = Duration(minutes: thresholdMin.clamp(1, 60));
        final Duration elapsed = now.difference(_studyTargetStreakStartedAt!);
        if (elapsed >= threshold) {
          final callback = _onShouldStartFocus;
          _resetStudyTargetStreak();      _startRequestAt = DateTime.now();
          await ScheduleAuditService.instance.record(
            action: 'timer_focus_signal',
            source: 'configured_study_app_foreground',
            before: null,
            requested: <String, Object?>{
              'reason': 'study_app_foreground_threshold',
              'executable': exe,
              'foregroundSeconds': elapsed.inSeconds,
            },
            outcome: 'start_requested',
          );
          AppLogger.instance.info(
            'auto_timer: configured study target foreground ${elapsed.inSeconds}s '
            '(threshold=${threshold.inMinutes}m) -> auto-starting focus',
          );
          callback?.call();
          return;
        }
      } else {
        _resetStudyTargetStreak();
      }
    }

    final input = HumanInputPresenceService.instance;
    final int observedIdleMs = input.msSinceLastGenuineInput();
    if (input.isInstalled &&
        input.hasObservedGenuineInput &&
        observedIdleMs >= kLongIdleResumeStartMs) {
      _longIdleResumeArmed = true;
    }

    // The fallback GetLastInputInfo also sees AI-injected traffic. Only
    // injection-filtered hook observations or verified controller input can
    // qualify a local start; absence of hooks is not positive human evidence.
    if (!input.isInstalled && !_loggedNotInstalledWarning) {
      _loggedNotInstalledWarning = true;
      AppLogger.instance.warn(
        'auto_timer: hardware hooks unavailable; unverified GetLastInputInfo '
        'cannot qualify local focus. Waiting for verified physical/controller input.',
      );
    }
    final bool verifiedHumanInput = activityInputIsVerified(
      hooksInstalled: input.isInstalled,
      hasObservedGenuineInput: input.hasObservedGenuineInput,
      inputSource: input.lastGenuineInputSource,
    );
    if (!verifiedHumanInput) {
      _resetStreak();
      final DateTime now = DateTime.now();
      if (input.isInstalled &&
          (_lastInputWaitLogAt == null ||
              now.difference(_lastInputWaitLogAt!) >= _kHeartbeatInterval)) {
        _lastInputWaitLogAt = now;
        AppLogger.instance.info(
          'auto_timer: waiting for injection-filtered hardware input '
          '(hooksInstalled=true, idleMs=${input.msSinceLastGenuineInput()})',
        );
      }
      return;
    }
    _lastInputWaitLogAt = null;

    if (_startOnFirstHumanInput &&
        input.msSinceLastGenuineInput() <= kPollInterval.inMilliseconds * 2) {
      final callback = _onShouldStartFocus;      _startRequestAt = DateTime.now();
      AppLogger.instance.info(
        'auto_timer: first genuine input after startup -> committing local focus intent',
      );
      await _recordStartSignal(input, 'first_input_after_startup');
      callback?.call();
      return;
    }

    if (_longIdleResumeArmed &&
        input.msSinceLastGenuineInput() <= kPollInterval.inMilliseconds * 2) {
      final callback = _onShouldStartFocus;      _startRequestAt = DateTime.now();
      AppLogger.instance.info(
        'auto_timer: first genuine input after 30-minute local idle -> '
        'starting focus without cloud or five-minute streak',
      );
      await _recordStartSignal(input, 'local_long_idle_resume');
      callback?.call();
      return;
    }

    final int idleMs = HumanInputPresenceService.instance
        .msSinceLastGenuineInput();
    if (idleMs > kIdleGapMs) {
      _resetStreak(
        reason: 'gap of ${idleMs}ms with no genuine (non-injected) input',
      );
      return;
    }

    final int thresholdMin = await _settings.getInt(
      SettingsService.kAutoTimerThresholdMin,
      5,
    );
    final Duration threshold = Duration(minutes: thresholdMin.clamp(1, 60));

    final DateTime now = DateTime.now();
    if (_activeStreakStartedAt == null) {
      _activeStreakStartedAt = now;
      _streakLoggedStart = true;
      AppLogger.instance.info(
        'auto_timer: activity streak started, needs ${threshold.inMinutes}m of genuine input to auto-start focus',
      );
    }
    final Duration streakLength = now.difference(_activeStreakStartedAt!);
    if (streakLength >= threshold) {
      // Hardware input remains valid while the user works in a coding app.
      AppLogger.instance.info(
        'auto_timer: verified activity streak ${streakLength.inSeconds}s '
        '(threshold=${threshold.inMinutes}m, source=${input.lastGenuineInputSource}, idleMs=$idleMs) -> auto-starting focus',
      );
      _resetStreak();
      await _recordStartSignal(input, 'qualified_activity_streak');
      _onShouldStartFocus?.call();
      return;
    }

    // Periodic progress heartbeat — without this, a streak that gets reset
    // right before completing (e.g. one 61s gap at minute 4 of a 5m
    // threshold) leaves NO trace in the log except the start line and the
    // reset line, with no way to tell from the log alone how close it got.
    if (_lastHeartbeatAt == null ||
        now.difference(_lastHeartbeatAt!) >= _kHeartbeatInterval) {
      _lastHeartbeatAt = now;
      AppLogger.instance.info(
        'auto_timer: streak progress ${streakLength.inSeconds}s / ${threshold.inSeconds}s '
        '(idleMs=$idleMs)',
      );
    }
  }

  Future<void> _recordStartSignal(
    HumanInputPresenceService input,
    String reason,
  ) => ScheduleAuditService.instance.record(
    action: 'timer_focus_signal',
    source: 'local_human_input',
    before: null,
    requested: <String, Object?>{
      'reason': reason,
      'inputSource': input.lastGenuineInputSource,
      'inputAgeMs': input.msSinceLastGenuineInput(),
    },
    outcome: 'start_requested',
  );

  void _resetStudyTargetStreak() {
    _studyTargetStreakStartedAt = null;
    _studyTargetStreakExe = null;
  }

  void _resetStreak({String? reason}) {
    if (_activeStreakStartedAt != null &&
        _streakLoggedStart &&
        reason != null) {
      final Duration lived = DateTime.now().difference(_activeStreakStartedAt!);
      AppLogger.instance.info(
        'auto_timer: activity streak reset after ${lived.inSeconds}s ($reason)',
      );
    }
    _activeStreakStartedAt = null;
    _streakLoggedStart = false;
    _lastHeartbeatAt = null;
  }
}

