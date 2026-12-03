import 'dart:async';
import 'class_lock_preparation_service.dart';
import 'break_lock_policy.dart';
import 'forced_lock_end_policy.dart';
import 'lock_exception_api_server.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/duration_override_rule.dart';
import '../models/scheduled_break_exception_matcher.dart';
import '../models/scheduled_break_rule.dart';
import '../models/session.dart';
import 'app_logger.dart';
import 'app_usage_tracking_service.dart';
import 'audio_service.dart';
import 'call_exemption_service.dart';
import 'idle_pause_policy.dart';
import 'duration_override_service.dart';
import 'keyboard_block_service.dart';
import 'keyboard_lock_policy.dart';
import 'lock_exception_service.dart';
import 'lock_screen_service.dart';
import 'no_lock_schedule_service.dart';
import 'notification_service.dart';
import 'session_repository.dart';
import 'settings_service.dart';
import 'six_vpn_bridge_service.dart';
import 'pomodoro_game_rest_bridge.dart';
import 'rest_activity_policy.dart';
import 'timer_stop_diagnostic_service.dart';
import 'study_mode_service.dart';
import 'time_override_service.dart';
import 'world_clock_service.dart';
import 'wake_lock_policy.dart';

enum TimerPhase { idle, focusRunning, breakRunning }

enum TimerCompletionAction { startBreak, stopIdle }

TimerCompletionAction completionActionFor(TimerPhase phase) =>
    phase == TimerPhase.focusRunning
    ? TimerCompletionAction.startBreak
    : TimerCompletionAction.stopIdle;

class TimerState {
  const TimerState({
    this.phase = TimerPhase.idle,
    this.totalSec = 0,
    this.elapsedSec = 0,
    this.pausedAccumSec = 0,
    this.currentSessionId,
    this.todayFocusSec = 0,
    this.sixVpnDistractionSec,
    this.currentSessionStartedAt,
    this.currentSessionPausedAt,
    this.isPaused = false,
    this.isIdlePaused = false,
    this.isAway = false,
    this.currentSessionTags = const <String>[],
    this.blockReasonLabel,
    this.strictLockEnforced = false,
    this.forcedLockProtectionActive = false,
    this.remoteMirrored = false,
    this.silentBreak = false,
    this.inCallPassthrough = false,
    this.stopReason,
  });

  final TimerPhase phase;
  final int totalSec;
  final int elapsedSec;
  final int pausedAccumSec;
  final String? currentSessionId;
  final int todayFocusSec;
  final int? sixVpnDistractionSec;
  final DateTime? currentSessionStartedAt;
  final DateTime? currentSessionPausedAt;

  /// Set only for a "컴퓨터 사용 금지 시간" scheduled break (see
  /// ScheduledBreakRule.label) — [BreakView] shows this instead of the
  /// generic "쉬는 시간입니다" headline so a deliberate lockout doesn't read as
  /// an ordinary Pomodoro break. Null for every normal break.
  final String? blockReasonLabel;

  /// Whether this break's strict-lock policy was actually engaged. Kept in
  /// timer state so the end-window UI and manual-stop guard share one source.
  final bool strictLockEnforced;

  /// Latched when an enforced-lock policy reaches the final seventh of focus.
  /// It paints the ring gray and prevents manual pause/stop/skip through the
  /// associated break; it is not the keyboard-lock state itself.
  final bool forcedLockProtectionActive;

  /// True whenever ticking is frozen for the running phase — either the
  /// user manually paused a break ([TimerEngine.pauseBreak]) or
  /// [FocusIdleGuardService] auto-paused a focus session because the user
  /// stepped away. [isIdlePaused] distinguishes the latter case.
  final bool isPaused;

  final bool isAway;

  /// True only when [isPaused] is due to away-from-keyboard idle detection
  /// during a focus session (see [TimerEngine.pauseForIdle]), never for a
  /// manual break pause. Lets the UI show "자리비움" instead of "일시정지" and
  /// lets [FocusIdleGuardService] know this is a pause it's allowed to
  /// auto-resume from.
  final bool isIdlePaused;

  /// The genre tag(s) the running focus session was started with (from the
  /// tag-picker dialog), if any — a session can now be split across more
  /// than one tag, so this is a list. Lets the UI add this session's live
  /// elapsed time to a tag-scoped daily goal without a DB round-trip.
  final List<String> currentSessionTags;

  /// True only when the CURRENT running session was started by
  /// [TimerEngine.startFocusFromRemote]/[startBreakFromRemote] (a remote
  /// device's sync signal), never for a session the local user started
  /// themselves (button press, local auto-timer, local Pomodoro cascade,
  /// or a restored-from-DB session). @incident 2026-07-29 ("컴퓨터를 키자
  /// 계속... 일하고 있음에도 불구하고 00:00"): a remote device's OWN state
  /// flapping focus/idle every 15-40s (clock-skew-driven, see
  /// `time_sync_health:` log warnings) was repeatedly stopping a session
  /// the user had started locally, purely because SOME remote said "idle"
  /// — the remote never started that session, so it has no business ending
  /// it. See [MacSyncService.applyRemoteMode]'s idle branch, which now
  /// checks this flag before calling [TimerEngine.stopToIdle].
  final bool remoteMirrored;

  /// True for a [ScheduledBreakRule.silentBreak] occurrence — [AppRoot]
  /// stays out of the fullscreen red [BreakView] for the whole session and
  /// [KeyboardBlockService] is never installed, regardless of
  /// [blockReasonLabel]/strictLock. See ScheduledBreakRule.silentBreak's doc
  /// for why (2026-08-05 user request: "학원/공부 스케줄엔 빨간 화면 없이").
  final bool silentBreak;

  /// True while [TimerEngine]'s periodic mid-break call check has
  /// automatically lifted the "실제 잠금" keyboard block + fullscreen
  /// overlay because a call-exempt app (Discord/카카오톡/etc, see
  /// [CallExemptionService]) started running after the break's own
  /// strict-lock decision was already made. @incident 2026-08-05 ("방금
  /// 디코 통화중이었어"): [CallExemptionService] was already checked at
  /// break-start/resume/save-grace-reinstall, but never re-evaluated while
  /// a break was already locked and running — a call starting mid-break had
  /// no way back out. [BreakView] watches this flag to minimize/restore the
  /// overlay the same way it already does for the save-grace button.
  final bool inCallPassthrough;

  /// Why the timer last entered idle. Only `user` represents an explicit
  /// Stop; automatic absence is sent as `auto-idle` and system shutdown as
  /// `automatic` so peers never mistake either for a user command.
  final String? stopReason;

  /// Convenience for call sites that only care about "was any tag picked".
  String? get currentSessionTag =>
      currentSessionTags.isEmpty ? null : currentSessionTags.first;

  int get remainingSec =>
      (totalSec - elapsedSec).clamp(0, totalSec == 0 ? 0 : totalSec);

  /// Shared focus-ring-final-seventh/v3 control contract. The focus end
  /// window protects manual actions even when the next break is not locked.
  bool get manualActionsProtected =>
      forcedLockProtectionActive ||
      (phase == TimerPhase.focusRunning &&
          isFinalOneSeventhWindow(
            totalSec: totalSec,
            remainingSec: remainingSec,
          ));
  bool get isBreakExpired =>
      phase == TimerPhase.breakRunning && remainingSec == 0;
  double get progress =>
      totalSec == 0 ? 0 : (elapsedSec / totalSec).clamp(0.0, 1.0);

  TimerState copyWith({
    TimerPhase? phase,
    int? totalSec,
    int? elapsedSec,
    int? pausedAccumSec,
    String? currentSessionId,
    bool clearSessionId = false,
    int? todayFocusSec,
    int? sixVpnDistractionSec,
    DateTime? currentSessionStartedAt,
    DateTime? currentSessionPausedAt,
    bool? isPaused,
    bool? isIdlePaused,
    bool? isAway,
    List<String>? currentSessionTags,
    String? blockReasonLabel,
    bool? strictLockEnforced,
    bool? forcedLockProtectionActive,
    bool? remoteMirrored,
    bool? silentBreak,
    bool? inCallPassthrough,
    String? stopReason,
    bool clearStopReason = false,
  }) {
    return TimerState(
      phase: phase ?? this.phase,
      totalSec: totalSec ?? this.totalSec,
      elapsedSec: elapsedSec ?? this.elapsedSec,
      pausedAccumSec: pausedAccumSec ?? this.pausedAccumSec,
      currentSessionId: clearSessionId
          ? null
          : (currentSessionId ?? this.currentSessionId),
      todayFocusSec: todayFocusSec ?? this.todayFocusSec,
      sixVpnDistractionSec: sixVpnDistractionSec ?? this.sixVpnDistractionSec,
      currentSessionStartedAt: clearSessionId
          ? null
          : (currentSessionStartedAt ?? this.currentSessionStartedAt),
      currentSessionPausedAt: clearSessionId
          ? null
          : (currentSessionPausedAt ?? this.currentSessionPausedAt),
      isPaused: clearSessionId ? false : (isPaused ?? this.isPaused),
      isIdlePaused: clearSessionId
          ? false
          : (isIdlePaused ?? this.isIdlePaused),
      isAway: clearSessionId ? false : (isAway ?? this.isAway),
      currentSessionTags: clearSessionId
          ? const <String>[]
          : (currentSessionTags ?? this.currentSessionTags),
      blockReasonLabel: clearSessionId
          ? null
          : (blockReasonLabel ?? this.blockReasonLabel),
      strictLockEnforced: clearSessionId
          ? false
          : (strictLockEnforced ?? this.strictLockEnforced),
      forcedLockProtectionActive: clearSessionId
          ? false
          : (forcedLockProtectionActive ?? this.forcedLockProtectionActive),
      remoteMirrored: clearSessionId
          ? false
          : (remoteMirrored ?? this.remoteMirrored),
      silentBreak: clearSessionId ? false : (silentBreak ?? this.silentBreak),
      inCallPassthrough: clearSessionId
          ? false
          : (inCallPassthrough ?? this.inCallPassthrough),
      stopReason:
          stopReason ??
          (clearSessionId || clearStopReason ? null : this.stopReason),
    );
  }
}

/// The state machine described in BLUEPRINT.md:
/// idle -> focusRunning -> breakRunning -> focusRunning -> ...
/// Ticks every second; persists progress to SQLite every 3 ticks so a
/// crash never loses more than ~3s of progress. Polls the 6VPN bridge
/// every ~20s while a focus session is running.
class TimerEngine extends StateNotifier<TimerState> {
  static Map<String, dynamic>? pendingUpdateHandoff;
  Map<String, dynamic>? _updateHandoffSnapshot;

  TimerEngine() : super(const TimerState()) {
    _updateHandoffSnapshot = pendingUpdateHandoff;
    pendingUpdateHandoff = null;
    _bootstrapDone = _bootstrap();
  }

  TimerEngine.forTesting(
    TimerState initial, {
    DateTime Function()? nowUtc,
    Future<bool> Function()? isInCall,
    Future<bool> Function()? isClassBlocked,
  }) : super(initial) {
    _absenceNowUtc = nowUtc;
    _absenceIsInCall = isInCall;
    _absenceClassBlocked = isClassBlocked;
    _updateHandoffSnapshot = null;
    _bootstrapDone = Future<void>.value();
  }

  final SessionRepository _repo = SessionRepository.instance;
  final SettingsService _settings = SettingsService.instance;
  final SixVpnBridgeService _sixVpn = SixVpnBridgeService.instance;
  final AudioService _audio = AudioService.instance;
  final AppUsageTrackingService _appUsage = AppUsageTrackingService.instance;
  final StudyModeService _studyMode = StudyModeService.instance;
  final KeyboardBlockService _keyboardBlock = KeyboardBlockService.instance;
  late final Future<void> _bootstrapDone;
  DateTime Function()? _absenceNowUtc;
  Future<bool> Function()? _absenceIsInCall;
  Future<bool> Function()? _absenceClassBlocked;
  Future<void> Function()? _temporaryReleaseFinishedHandler;

  /// Current immutable state for app-scoped callbacks that outlive a screen.
  TimerState get currentSnapshot => state;

  void setTemporaryReleaseFinishedHandler(Future<void> Function()? handler) {
    _temporaryReleaseFinishedHandler = handler;
  }

  void _notifyTemporaryReleaseFinished() {
    final Future<void> Function()? handler = _temporaryReleaseFinishedHandler;
    if (handler == null) return;
    unawaited(
      handler().catchError((Object error) {
        AppLogger.instance.warn(
          'timer: restored temporary-release window transition failed: $error',
        );
      }),
    );
  }

  // A manual stop must not be undone by the idle auto-start watcher. This is
  // intentionally local runtime state and is cleared only by an explicit
  // focus start.
  bool _autoStartSuppressed = false;
  bool _autoStartSuppressionReady = false;

  bool get autoStartSuppressed =>
      !_autoStartSuppressionReady || _autoStartSuppressed;

  void suppressAutoStartUntilExplicitStart() {
    final bool changed = !_autoStartSuppressed;
    _autoStartSuppressed = true;
    unawaited(
      _settings
          .setBool(SettingsService.kAutoStartSuppressedAfterCompletion, true)
          .catchError((Object error) {
            AppLogger.instance.warn(
              'timer: could not persist auto-start suppression: $error',
            );
          }),
    );
    // Notify the app-level listener even if the peer's idle event arrived
    // while this device was already idle.
    if (changed) state = state.copyWith();
  }

  // Extra margin over the break's own remaining time so the failsafe timer
  // never races a legitimate slightly-late break-end (tick jitter, a
  // debug-build pause, etc.) into cutting the block early — and, more
  // importantly per user request, never lingers indefinitely if something
  // else goes wrong either.
  static const Duration _kStrictLockFailsafeMargin = Duration(seconds: 90);

  // Self-healing sanity ceilings (2026-07-28 user report: "1180시간짜리
  // 차단", "차단 해제 없음" — a nonsensical break duration from some upstream
  // bug (a bad ScheduledBreakRule/DurationOverrideRule value, a corrupted
  // 6VPN-synced rule, a unit-conversion slip somewhere) turning into an
  // effectively permanent lock). Rather than chase every possible producer
  // of a bad duration individually, every break's final planned duration
  // funnels through [_sanitizeBreakDurationSec] right before it's used —
  // one choke point that guarantees no break (regardless of source) can
  // ever exceed the relevant ceiling, and a stuck/already-running one gets
  // force-corrected by [_onTick]'s own sanity check.
  //
  // @incident 2026-07-28 (round 2, user request): a single shared ceiling
  // couldn't tell a deliberate multi-hour "일정 잠금" (scheduled lock — e.g.
  // the nightly 00:00-07:00 안전모드, [TimerState.blockReasonLabel] set) apart
  // from an ordinary "일시적 쉬는 시간" (a normal Pomodoro break, no label —
  // meant to be minutes, not hours). Split into two ceilings so a bug that
  // corrupts a CASUAL break's duration gets caught far earlier than one
  // that only breaks a legitimate multi-hour scheduled lock:
  // - Scheduled/labeled locks: up to 7 hours (covers the longest
  //   legitimate case, the nightly 7h 안전모드, with no slack beyond it).
  // - Casual/unlabeled breaks: up to 1 hour — generous for even an
  //   unusually long manual break, but nowhere near "hours" being a sane
  //   outcome for what's supposed to be a short Pomodoro rest.
  static const int kMaxScheduledLockDurationSec = 7 * 60 * 60;
  static const int kMaxCasualBreakDurationSec = 60 * 60;
  // Used only where the caller genuinely cannot tell which kind of break
  // it's looking at (see [_restoreRunningSessionIfAny] — the DB doesn't
  // persist the label) — the more permissive of the two, since under-
  // capping a legitimate restored scheduled lock would be its own kind of
  // "말도 안되는" bug.
  static const int kMaxSaneBreakDurationSec = kMaxScheduledLockDurationSec;
  // Focus has no lock/keyboard-block risk like a break does, but an
  // unbounded focus session is its own "말도 안되는" outcome — the only
  // producer of a corrupted value here is [DurationOverrideRule.focusMin]
  // (free-text minute input, e.g. a "50" -> "500" typo), and unlike break
  // durations nothing was clamping it before this. Ceiling matches the
  // manual 집중 슬라이더's existing max (180분, see
  // SessionDurationController.setFocusMinutes) so a sane override can never
  // be reached anyway that this guard would clip.
  static const int kMaxSaneFocusDurationSec = 3 * 60 * 60;

  Timer? _ticker;
  int _tickCount = 0;
  // @incident 2026-08-04 ("절전모드 했다가 켰는데 쉬는 시간이 발동됨"): tracks the
  // wall-clock time of the last live tick so `_onTick` can tell "elapsed
  // reached totalSec through normal per-second ticking" apart from "elapsed
  // jumped past totalSec because the PC was asleep/suspended for a while and
  // this is the first tick since." `_restoreRunningSessionIfAny` already had
  // this exact protection for the APP-RESTART case (never auto-starts the
  // next phase when the restored session is found already expired) — but a
  // suspend/resume doesn't restart the process, so that guard never ran; the
  // live ticker just saw `elapsed >= totalSec` on the first post-wake tick
  // and auto-advanced into a real break like any normal completion. Reset on
  // every ticker (re)start (fresh session start AND resume) so a pause
  // doesn't get misread as a suspend gap.
  DateTime? _lastLiveTickAt;
  // Timer.periodic does not await an async callback. Keep slow settings/DB
  // work in one tick from overlapping a later tick and advancing stale state.
  bool _tickInProgress = false;
  static const Duration _kSuspendGapThreshold = Duration(minutes: 2);
  // @incident 2026-08-21 ("방금 포모도로가 그냥 스킵되었어"): a focus session that
  // finished its full planned duration during a brief app-down window (e.g.
  // a dev rebuild/relaunch, or a crash-restart a few seconds later) hit the
  // SAME "already expired" branch below as a session left running over an
  // actual PC shutdown/sleep of hours -- both just parked at IDLE with no
  // break ever started, silently eating the break the user was owed. This
  // grace window lets restore tell the two apart the same way `_onTick`
  // already tells a live suspend-gap apart from a normal per-second tick
  // (see `_kSuspendGapThreshold` above): if the session finished only
  // slightly before the app came back up, treat it exactly like a live
  // completion (auto-advance to the next phase) instead of discarding it.
  static const int _kRestoreCompletionGraceSec = 3 * 60;
  static const int _persistEveryNTicks = 3;
  static const int _sixVpnPollEveryNTicks = 20;
  // @incident 2026-08-05 ("방금 디코 통화중이었어"): CallExemptionService was
  // only ever checked once, at the moment strict lock is decided
  // (break-start/resume/save-grace-reinstall) — a call starting mid-break
  // had no way back out. 5s balances "feels immediate" against not running
  // CallExemptionService's full EnumProcesses scan every single tick.
  static const int _callPassthroughCheckEveryNTicks = 5;
  // Fires once per session, the moment remainingSec crosses this — see
  // _onTick. Tracked by session id (not a bool) so a restored session that
  // resumes already inside the last 5 minutes still gets exactly one
  // warning instead of relying on the tick that would've crossed 300s
  // (which never happens if it was already past that mark on restore).
  static const int _kEndingSoonWarningSec = 5 * 60;
  String? _endingSoonWarnedForSessionId;
  String? _lockSkipNotifiedForSessionId;
  String? _finalFocusProtectionLastAttemptSessionId;
  DateTime? _finalFocusProtectionLastAttemptAt;
  static const Duration _finalFocusProtectionRetryInterval = Duration(
    seconds: 15,
  );
  // "거의 3분 단위로, 절대 컴터 활동 방해되지 않는 선" — a single foreground-window
  // read every 180s during focus, nothing more frequent.
  static const int _appUsagePollEveryNTicks = 180;

  Future<void> _bootstrap() async {
    _autoStartSuppressed = await _settings.getBool(
      SettingsService.kAutoStartSuppressedAfterCompletion,
      false,
    );
    await ClassLockPreparationService.initialize(
      onBoundary: _onClassLockBoundary,
    );
    await _loadTodayTotal();
    await _restoreRunningSessionIfAny();
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      await _onClassLockBoundary();
    }
    // Do not allow presence auto-start to race an async restore and resurrect
    // a session that had already reached zero while the app was offline.
    _autoStartSuppressionReady = true;
    state = state.copyWith();
  }

  Future<void> get bootstrapDone => _bootstrapDone;

  /// Reapplies the final state captured by the journaled immutable updater.
  /// Database recovery intentionally treats a process restart as a running
  /// session; this narrower handoff preserves an intentional idle/manual pause
  /// and accounts only the time spent updating when the session was running.
  Future<bool> restoreUpdateHandoff(Map<String, dynamic> snapshot) async {
    await bootstrapDone;
    if (snapshot['phase'] == 'idle' &&
        snapshot['sessionId'] == null &&
        state.phase == TimerPhase.idle &&
        state.currentSessionId == null) {
      return true;
    }
    final String? sessionId = snapshot['sessionId'] as String?;
    final TimerPhase? phase = switch (snapshot['phase']) {
      'focusRunning' => TimerPhase.focusRunning,
      'breakRunning' => TimerPhase.breakRunning,
      _ => null,
    };
    if (sessionId == null ||
        phase == null ||
        state.currentSessionId != sessionId ||
        state.phase != phase) {
      AppLogger.instance.error(
        'update handoff timer restore rejected: active session/phase does not match journal',
      );
      return false;
    }
    final int? capturedRemaining = (snapshot['remainingSeconds'] as num?)
        ?.toInt();
    final int? capturedTotal = (snapshot['totalSeconds'] as num?)?.toInt();
    final int capturedAt =
        DateTime.tryParse(
          snapshot['snapshotCapturedAt'] as String? ?? '',
        )?.millisecondsSinceEpoch ??
        0;
    final DateTime? startedAt = state.currentSessionStartedAt;
    if (capturedRemaining == null ||
        capturedTotal == null ||
        capturedAt <= 0 ||
        startedAt == null ||
        capturedTotal <= 0) {
      AppLogger.instance.error(
        'update handoff timer restore rejected: invalid snapshot',
      );
      return false;
    }
    final bool paused = snapshot['paused'] == true;
    final int downtimeSec = paused
        ? 0
        : ((DateTime.now().millisecondsSinceEpoch - capturedAt) ~/ 1000).clamp(
            0,
            capturedRemaining,
          );
    final int remaining = (capturedRemaining - downtimeSec).clamp(
      0,
      capturedTotal,
    );
    final int elapsed = capturedTotal - remaining;
    final DateTime nowUtc = _nowUtc();
    final int pausedAccum =
        (nowUtc.difference(startedAt.toUtc()).inSeconds - elapsed).clamp(
          0,
          1 << 30,
        );
    state = state.copyWith(
      totalSec: capturedTotal,
      elapsedSec: elapsed,
      pausedAccumSec: pausedAccum,
      isPaused: paused,
      isIdlePaused: paused && snapshot['idlePaused'] == true,
      currentSessionPausedAt: paused ? nowUtc : null,
    );
    if (!paused && remaining > 0) {
      _restartTicker();
    } else {
      _ticker?.cancel();
      _ticker = null;
    }
    await _persistProgress(elapsed);
    AppLogger.instance.info(
      'update handoff timer restored: session=$sessionId phase=${phase.name} paused=$paused idlePaused=${state.isIdlePaused} remaining=$remaining',
    );
    return true;
  }

  Future<void> _loadTodayTotal() async {
    final DateTime today = DateTime.now();
    final DateTime start = DateTime(today.year, today.month, today.day);
    final int total = await _repo.totalFocusSecondsSince(start);
    // Debugging aid (2026-07-28 user request, "늘 00:00이야"): the widget's
    // "오늘 누적" figure is entirely this one query's result — if it's
    // unexpectedly 0, the log should make it obvious whether that's because
    // (a) this ran before any session today reached a countable status, or
    // (b) the query itself found rows but summed to 0 for some other
    // reason, rather than leaving it as an unexplained UI number.
    AppLogger.instance.info(
      'timer: today total recomputed = ${total}s (since $start)',
    );
    state = state.copyWith(todayFocusSec: total);
  }

  // 2026-08-03 ("Mac과 15초 차이나 — world time 써서 줄여줘"): every elapsed/
  // remaining calculation in this file funnels through this one seam, so
  // correcting it here fixes all of them at once instead of touching each
  // call site. Falls back to plain DateTime.now() automatically whenever
  // WorldClockService has no offset yet (fresh install, offline) — see its
  // doc for why that's always safe (offset defaults to zero, identical to
  // the old behavior).
  DateTime _nowUtc() =>
      _absenceNowUtc?.call() ?? WorldClockService.instance.now();

  /// v2 blue-cloud sync (SYNC_V2_BLUECLOUD.md): record that THIS device just
  /// changed the timer phase, at this logical instant. [MacSyncService.
  /// buildSnapshot] sends this — not the serialize time — as `timer.updatedAt`
  /// so a stale peer re-asserting an old phase can't out-timestamp a real
  /// change. `'local'` is a sentinel buildSnapshot swaps for this device's id.
  /// A mirrored-in phase change is NOT stamped here — MacSyncService overwrites
  /// these keys with the originating peer's values instead, so both devices
  /// then carry the identical timestamp for that shared session.
  Future<void> _stampLocalPhaseChange() async {
    await _settings.setInt(
      SettingsService.kTimerLogicalUpdatedAtMs,
      _nowUtc().millisecondsSinceEpoch,
    );
    await _settings.setString(SettingsService.kTimerLogicalUpdatedBy, 'local');
  }

  DateTime _normalizeAbsoluteInstant(DateTime instant) =>
      instant.isUtc ? instant.toLocal() : instant;

  /// @incident 2026-07-29i ("쉬는 시간이 계속 떴다가 사라지다를 반복"): a
  /// remote-mirrored session start (see [startFocus]/[_startBreak]'s
  /// `startedAt` param, fed by [MacSyncService.applyRemoteMode]'s
  /// `startedAtMs`) trusted the OTHER device's absolute wall-clock
  /// `startsAt` at face value. When the two machines' clocks disagree by
  /// more than the session's own duration (confirmed live: `time_sync_health`
  /// logged skew up to 32 minutes the same day, against 5-10 minute study-mode
  /// breaks), [_currentElapsedSec] computes `now - startedAt` as already
  /// `>= totalSec` the INSTANT the mirrored session is created — it starts
  /// and completes within the same tick, cascading straight into the next
  /// phase. Because both sync channels (Wi-Fi stream + iCloud poll) relay
  /// the same real remote event a few seconds apart, this repeats every
  /// time either channel delivers it, which is exactly the "flashes on then
  /// immediately reverts, over and over" symptom. The whole POINT of
  /// carrying a remote `startedAt` is cosmetic countdown alignment between
  /// devices, not truncating a session down to nothing because of clock
  /// drift — so reject it here if honoring it would make the session
  /// already-expired (or absurdly not-yet-started) the moment it's created,
  /// falling back to "starts now" instead. A session that starts fresh and
  /// runs its full local duration is always better than one that's
  /// stillborn from a clock mismatch neither device caused on purpose.
  DateTime? _sanitizeRemoteStartedAt(
    DateTime? startedAt,
    int plannedSec, {
    required String origin,
  }) {
    if (startedAt == null) return null;
    final DateTime normalized = _normalizeAbsoluteInstant(startedAt);
    final DateTime now = _nowUtc();
    final int impliedElapsed = now.difference(normalized.toUtc()).inSeconds;
    // Reject if it would already read as fully expired (>= plannedSec)
    // or as starting too far in the future (> 2 minutes ahead).
    if (impliedElapsed >= plannedSec || impliedElapsed < -120) {
      AppLogger.instance.warn(
        'timer: remote startedAt for $origin implies elapsed=${impliedElapsed}s against '
        'planned=${plannedSec}s — starting fresh from now() instead of honoring the remote timestamp',
      );
      return null;
    }
    return normalized;
  }

  int _currentElapsedSec({DateTime? nowUtc}) {
    if (state.phase == TimerPhase.idle ||
        state.currentSessionStartedAt == null) {
      return state.elapsedSec.clamp(0, state.totalSec);
    }
    final DateTime now = nowUtc ?? _nowUtc();
    final DateTime startedAtUtc = state.currentSessionStartedAt!.toUtc();
    int pausedSec = state.pausedAccumSec;
    if (state.isPaused && state.currentSessionPausedAt != null) {
      pausedSec += now
          .difference(state.currentSessionPausedAt!.toUtc())
          .inSeconds;
    }
    final int elapsed = now.difference(startedAtUtc).inSeconds - pausedSec;
    return elapsed.clamp(0, state.totalSec);
  }

  Future<void> _persistProgress(int elapsed) async {
    final String? sessionId = state.currentSessionId;
    if (sessionId == null) return;
    await _repo.updateProgress(
      sessionId,
      actualDurationSec: elapsed,
      sixVpnDistractionSec: state.sixVpnDistractionSec,
    );
  }

  /// Flushes the live elapsed time before an explicit forced app exit. The
  /// session remains in progress so startup can restore it instead of turning
  /// an app restart into a timer stop.
  Future<void> persistCurrentProgressForExit() async {
    if (state.phase == TimerPhase.idle || state.currentSessionId == null) {
      return;
    }
    final int elapsed = _currentElapsedSec();
    if (elapsed != state.elapsedSec) {
      state = state.copyWith(elapsedSec: elapsed);
    }
    await _persistProgress(elapsed);
    AppLogger.instance.info(
      'timer: flushed active session ${state.currentSessionId} before forced app exit; elapsed=${elapsed}s',
    );
  }

  Future<void> _restoreRunningSessionIfAny() async {
    final Session? session = await _repo.latestInProgressSession();
    if (session == null) return;

    // @incident 2026-07-28 (investigation of "대낮에 8시간 블락, 00:00 표기"
    // recurring even after the 7h/1h split): blockReasonLabel used to NOT
    // be persisted at all, so this restore path always treated every break
    // as unlabeled/casual (1h ceiling) one tick later in _onTick, while
    // THIS sanitize call used the permissive default 7h ceiling — the two
    // checks disagreed on the very same session. It happened to fail safe
    // (the stricter check always won within ~1s), but it also meant a
    // legitimate multi-hour scheduled lock (the nightly 안전모드) could never
    // survive an app restart either. Now that the label is persisted
    // (Session.blockReasonLabel), both checks agree from the start.
    final int ceiling = session.type == SessionType.breakSession
        ? (session.blockReasonLabel != null
              ? kMaxScheduledLockDurationSec
              : kMaxCasualBreakDurationSec)
        : kMaxSaneFocusDurationSec;
    final int sanitizedTotalSec = session.type == SessionType.breakSession
        ? _sanitizeBreakDurationSec(
            session.plannedDurationSec,
            origin: 'restored session ${session.id}',
            ceilingSec: ceiling,
          )
        : _sanitizeFocusDurationSec(
            session.plannedDurationSec,
            origin: 'restored session ${session.id}',
          );
    final TimerPhase expectedPhase = session.type == SessionType.focus
        ? TimerPhase.focusRunning
        : TimerPhase.breakRunning;
    final Map<String, dynamic>? handoff = _updateHandoffSnapshot;
    final int? handoffTotal = (handoff?['totalSeconds'] as num?)?.toInt();
    final int? handoffRemaining = (handoff?['remainingSeconds'] as num?)
        ?.toInt();
    final int handoffCapturedAt =
        DateTime.tryParse(
          handoff?['snapshotCapturedAt'] as String? ?? '',
        )?.millisecondsSinceEpoch ??
        0;
    final bool useHandoff =
        handoff != null &&
        handoff['sessionId'] == session.id &&
        handoff['phase'] == expectedPhase.name &&
        handoffTotal != null &&
        handoffTotal > 0 &&
        handoffTotal <= ceiling &&
        handoffRemaining != null &&
        handoffRemaining >= 0 &&
        handoffRemaining <= handoffTotal &&
        handoffCapturedAt > 0;
    final int restoredTotalSec = useHandoff ? handoffTotal : sanitizedTotalSec;
    final bool handoffPaused = useHandoff && handoff['paused'] == true;
    final int handoffDowntimeSec = useHandoff && !handoffPaused
        ? ((DateTime.now().millisecondsSinceEpoch - handoffCapturedAt) ~/ 1000)
              .clamp(0, handoffRemaining)
        : 0;
    final int rawElapsed = useHandoff
        ? restoredTotalSec - handoffRemaining + handoffDowntimeSec
        : _nowUtc().difference(session.startedAt.toUtc()).inSeconds;
    final int elapsed = rawElapsed.clamp(0, restoredTotalSec);
    if (useHandoff) _updateHandoffSnapshot = null;
    AppLogger.instance.info(
      'timer: restoring ${session.type.dbValue} session ${session.id} at $elapsed/${restoredTotalSec}s '
      '(label=${session.blockReasonLabel}, ceiling=${ceiling}s)',
    );

    // @incident 2026-07-28h ("컴퓨터를 키자마자 휴식 활성화가 되었어"): a session left
    // running when the computer was shut down/slept can "complete" purely by
    // wall-clock math (the gap includes however long the PC was off, which
    // isn't genuine focus/break time). _onPhaseComplete() is fine for a LIVE
    // per-second completion (it auto-starts the next phase, which is exactly
    // what a running Pomodoro should do) but wrong to call here on restore —
    // it would auto-start a break (or the next focus) the instant the app
    // boots, before the user has done anything, with no way to know that
    // "elapsed" time was real. Restore only ever lands the completed session
    // at idle; the user (or an explicit remote-sync command, see
    // MacSyncService._applyRemote) starts the next phase deliberately.
    if (elapsed >= restoredTotalSec) {
      final int overshootSec = rawElapsed - restoredTotalSec;
      if (overshootSec <= _kRestoreCompletionGraceSec) {
        // The session finished on its own within the grace window -- the
        // app was only briefly down (rebuild/relaunch, quick crash-restart),
        // not "off" in the sleep/shutdown sense the IDLE path below guards
        // against. Advance the phase exactly like a live completion would,
        // so the break/next-focus isn't silently skipped.
        AppLogger.instance.info(
          'timer: restored ${session.type.dbValue} session ${session.id} completed ${overshootSec}s ago '
          '(<= ${_kRestoreCompletionGraceSec}s grace) -> auto-advancing phase like a live completion',
        );
        if (session.type == SessionType.breakSession) {
          suppressAutoStartUntilExplicitStart();
        }
        await _repo.finishSession(
          session.id,
          status: SessionStatus.completed,
          actualDurationSec: restoredTotalSec,
        );
        if (session.type == SessionType.focus) {
          await _loadTodayTotal();
          await _startBreak();
        } else {
          suppressAutoStartUntilExplicitStart();
          unawaited(_audio.stop());
          await _loadTodayTotal();
          state = state.copyWith(
            phase: TimerPhase.idle,
            totalSec: 0,
            elapsedSec: 0,
            clearSessionId: true,
            stopReason: 'automatic',
          );
          await _stampLocalPhaseChange();
          AppLogger.instance.info(
            'timer: restored BREAK_DONE -> IDLE; next focus requires explicit start',
          );
        }
        return;
      }
      AppLogger.instance.info(
        'timer: restored ${session.type.dbValue} session ${session.id} already expired '
        '(elapsed ${elapsed}s >= ${restoredTotalSec}s, overshoot ${overshootSec}s while app/PC was off) '
        '-> finishing to IDLE, not auto-starting the next phase',
      );
      suppressAutoStartUntilExplicitStart();
      await _repo.finishSession(
        session.id,
        status: SessionStatus.completed,
        actualDurationSec: restoredTotalSec,
      );
      if (session.type == SessionType.focus) await _loadTodayTotal();
      unawaited(_audio.stop());
      state = state.copyWith(
        phase: TimerPhase.idle,
        totalSec: 0,
        elapsedSec: 0,
        clearSessionId: true,
        stopReason: 'automatic',
      );
      await _stampLocalPhaseChange();
      return;
    }

    state = TimerState(
      phase: session.type == SessionType.focus
          ? TimerPhase.focusRunning
          : TimerPhase.breakRunning,
      totalSec: restoredTotalSec,
      elapsedSec: elapsed,
      pausedAccumSec: useHandoff
          ? (_nowUtc().difference(session.startedAt.toUtc()).inSeconds -
                    elapsed)
                .clamp(0, 1 << 30)
          : 0,
      currentSessionId: session.id,
      todayFocusSec: state.todayFocusSec,
      sixVpnDistractionSec: session.sixVpnDistractionSec,
      currentSessionStartedAt: session.startedAt,
      currentSessionPausedAt: handoffPaused ? _nowUtc() : null,
      isPaused: handoffPaused,
      isIdlePaused: handoffPaused && handoff['idlePaused'] == true,
      currentSessionTags: session.tags,
      blockReasonLabel: session.blockReasonLabel,
    );

    // "컴퓨터 재시작시에는 항상 보여줘, 지금 포모도로가 언제까지 진행되었다" (user
    // request) — the widget itself already always shows on launch (see
    // main.dart's unconditional applyWidgetMode()), but a restart is easy
    // to miss if the widget starts collapsed/low-opacity, so also surface
    // a toast stating exactly what's running and until when.
    final int remaining = restoredTotalSec - elapsed;
    final String phaseLabel = session.type == SessionType.focus ? '집중' : '휴식';
    NotificationService.instance.show(
      '재시작됨 · $phaseLabel 세션 진행 중',
      '${_hm(elapsed)} 경과 · ${_endTimeLabel(session.startedAt, restoredTotalSec)}까지 (남은 ${_hm(remaining)})',
    );
    if (remaining <= _kEndingSoonWarningSec) {
      _endingSoonWarnedForSessionId = session.id;
    }

    // @incident 2026-08-03 ("화면 잠금이 곧바로 해제됐다"): restore used to only
    // rebuild TimerState and restart the ticker — it never re-checked
    // whether the break it just restored should be under strict lock. A
    // crash mid-break (confirmed via Windows Event Log: the pre-existing
    // 0xc0000409 flutter_windows.dll native crash, already tracked
    // elsewhere in this file) tears down the keyboard hook along with the
    // whole process; restore brought the break session back but left it
    // completely unenforced from that point on (`break_heartbeat:
    // strictLockInstalled=false` for the rest of that break) — a full
    // silent bypass of "실제 잠금" via nothing more than an unrelated
    // engine crash. Re-checking here closes that gap. Deliberately does
    // NOT re-call LockScreenService here: LockWorkStation() is a one-shot
    // action at break START, and blindly re-locking the OS session on
    // every crash-restart risks a lock -> crash -> restart -> re-lock loop
    // if the crash is itself triggered by the lock/fullscreen transition
    // (plausible given the timing seen in this incident) — keyboard-block
    // re-enforcement alone is the safe half of this fix.
    if (session.type == SessionType.breakSession) {
      // Old versions persisted a 15-minute manual unlock. Never restore that
      // bypass after upgrade; clear it and re-evaluate the current lock policy.
      await _settings.setInt(SettingsService.kTemporaryInputReleaseUntilMs, 0);
      if (!state.isPaused && await shouldStrictLockNow()) {
        _keyboardBlock.resetSaveGraceForNewBreak();
        final bool hooksInstalled = _keyboardBlock.install(
          maxDuration:
              Duration(seconds: remaining) + _kStrictLockFailsafeMargin,
        );
        state = state.copyWith(
          strictLockEnforced: shouldReportStrictLockEnforced(
            lockRequired: true,
            hooksInstalled: hooksInstalled,
          ),
          // Keep the forced-break policy active even if native installation
          // fails, so the user cannot skip the scheduled rest as a workaround.
          forcedLockProtectionActive: true,
        );
        if (hooksInstalled) {
          AppLogger.instance.info(
            'strict_lock: keyboard and mouse hooks re-installed on restore for session ${session.id}',
          );
        } else {
          AppLogger.instance.error(
            'strict_lock: restore did not install both native hooks for session ${session.id}; retrying on timer ticks',
          );
          NotificationService.instance.show(
            '실제 잠금 복구 실패',
            '키보드와 마우스 잠금을 확인하지 못했습니다. 휴식 타이머는 유지하며 복구를 재시도합니다.',
          );
        }
      }
    }

    _ticker?.cancel();
    _ticker = null;
    _tickCount = 0;
    if (!state.isPaused) {
      _restartTicker();
    } else {
      _lastLiveTickAt = _nowUtc();
    }
  }

  String _hm(int totalSec) {
    final int m = totalSec ~/ 60;
    final int s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _endTimeLabel(DateTime startedAt, int plannedDurationSec) {
    final DateTime end = startedAt.toLocal().add(
      Duration(seconds: plannedDurationSec),
    );
    return '${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}';
  }

  Future<void> startFocus({
    String? tag,
    Map<String, double>? tagWeights,
    DateTime? startedAt,
    bool remoteMirror = false,
    int? durationSecOverride,
  }) async {
    if (!remoteMirror) {
      _refreshFocusElapsedForManualAction();
      if (state.manualActionsProtected) {
        AppLogger.instance.info(
          'timer: restart refused during protected focus end',
        );
        return;
      }
    }
    if (!remoteMirror && PomodoroGameRestBridge.instance.restInProgress) {
      AppLogger.instance.info(
        'timer: local focus start deferred during explicit game rest',
      );
      return;
    }
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: focus start rejected by active class schedule interval',
      );
      return;
    }
    if (!remoteMirror) {
      _autoStartSuppressed = false;
      unawaited(
        _settings
            .setBool(SettingsService.kAutoStartSuppressedAfterCompletion, false)
            .catchError((Object error) {
              AppLogger.instance.warn(
                'timer: could not clear auto-start suppression: $error',
              );
            }),
      );
    }
    // Never clobber an already-running focus session — a caller racing
    // against session-restore (@incident 2026-07-23b) or firing twice
    // should not silently discard in-progress work.
    if (state.phase == TimerPhase.focusRunning) {
      AppLogger.instance.warn(
        'timer: startFocus() ignored — focus session already running',
      );
      return;
    }
    _ticker?.cancel();
    // @incident 2026-08-27 ("포모도로 타이머가 맥과 윈도우가 일치하지 않는다 — 한쪽은
    // 30분/10분, 한쪽은 45분/10분"): a MIRRORED session must adopt the peer's
    // session LENGTH, not just its start time. Before this, a remote start
    // only carried `startedAt` and each device re-derived the length from
    // its OWN settings (Windows: 설정 slider + DurationOverrideRule window;
    // Mac: settings.focusMin, which has no time-of-day override concept at
    // all) — so the very same session showed 45분 here and 30분 there. The
    // peer's `endsAt - startsAt` is now passed down as [durationSecOverride]
    // (see MacSyncService.applyRemoteMode) and wins over the local
    // calculation. Still sanitized, so a corrupted remote value can't
    // create an absurd session.
    final int plannedSec = _sanitizeFocusDurationSec(
      durationSecOverride ?? await _effectiveFocusDurationSec(),
      origin: durationSecOverride != null
          ? 'startFocus (remote duration)'
          : 'startFocus',
    );
    final DateTime sessionStartedAt =
        _sanitizeRemoteStartedAt(startedAt, plannedSec, origin: 'startFocus') ??
        _nowUtc().toLocal();
    final Session s = await _repo.createSession(
      type: SessionType.focus,
      startedAt: sessionStartedAt,
      plannedDurationSec: plannedSec,
    );
    final Map<String, double> weights =
        tagWeights ??
        (tag != null && tag.trim().isNotEmpty
            ? <String, double>{tag.trim(): 100.0}
            : <String, double>{});
    List<String> resolvedTags = <String>[];
    if (weights.isNotEmpty) {
      await _repo.addWeightedTagsToSession(s.id, weights);
      resolvedTags = weights.keys.toList();
      for (final String parent in weights.keys) {
        final Map<String, double> links = await _repo.getTagLinks(parent);
        if (links.isNotEmpty) {
          resolvedTags = <String>[
            for (final String t in resolvedTags)
              if (t != parent) t,
            ...links.keys,
          ];
        }
      }
    }
    _studyMode.resetForNewSession();
    AppLogger.instance.info(
      'timer: FOCUS_RUNNING started (session ${s.id}, ${plannedSec}s, tags=$weights)',
    );
    state = TimerState(
      phase: TimerPhase.focusRunning,
      totalSec: plannedSec,
      elapsedSec: 0,
      pausedAccumSec: 0,
      currentSessionId: s.id,
      todayFocusSec: state.todayFocusSec,
      sixVpnDistractionSec: null,
      currentSessionStartedAt: s.startedAt,
      currentSessionPausedAt: null,
      currentSessionTags: resolvedTags,
      remoteMirrored: remoteMirror,
    );
    if (!remoteMirror) await _stampLocalPhaseChange();
    _tickCount = 0;
    _endingSoonWarnedForSessionId = null;
    _restartTicker();
    // 시작 알림 — 지금 무슨 모드(집중/휴식)가 얼마나 켜졌는지, 언제까지인지를
    // 그 순간 바로 알려줘야 "말도 안되는 블락 시간"처럼 느껴지지 않는다는 요청.
    NotificationService.instance.show(
      '집중 시작 · ${plannedSec ~/ 60}분',
      '${_endTimeLabel(s.startedAt, plannedSec)}까지 진행됩니다',
    );
  }

  Future<void> _startBreak({
    int? durationSecOverride,
    String? reasonLabelOverride,
    bool forceStrictLockOverride = false,
    bool silentBreakOverride = false,
    DateTime? startedAt,
    bool remoteMirror = false,
    bool onlyIfIdle = false,
  }) async {
    if (onlyIfIdle &&
        (state.phase != TimerPhase.idle || state.stopReason == 'user'))
      return;
    final bool protectedFocusHandoff =
        state.phase == TimerPhase.focusRunning &&
        state.forcedLockProtectionActive &&
        !silentBreakOverride;
    _ticker?.cancel();
    final int requestedSec =
        durationSecOverride ?? await _effectiveBreakDurationSec();
    // 일정 잠금(scheduled rule, has a label) vs 일시적 쉬는 시간(casual break,
    // no label) get different sanity ceilings — see the constants' doc.
    final int plannedSec = _sanitizeBreakDurationSec(
      requestedSec,
      origin: reasonLabelOverride != null
          ? 'scheduled rule ($reasonLabelOverride)'
          : 'normal break',
      ceilingSec: reasonLabelOverride != null
          ? kMaxScheduledLockDurationSec
          : kMaxCasualBreakDurationSec,
    );
    final DateTime sessionStartedAt =
        _sanitizeRemoteStartedAt(startedAt, plannedSec, origin: 'break') ??
        _nowUtc().toLocal();
    if (onlyIfIdle &&
        (state.phase != TimerPhase.idle || state.stopReason == 'user'))
      return;
    final Session s = await _repo.createSession(
      type: SessionType.breakSession,
      startedAt: sessionStartedAt,
      plannedDurationSec: plannedSec,
      blockReasonLabel: reasonLabelOverride,
    );
    if (onlyIfIdle &&
        (state.phase != TimerPhase.idle || state.stopReason == 'user')) {
      await _repo.finishSession(
        s.id,
        status: SessionStatus.interrupted,
        actualDurationSec: 0,
      );
      return;
    }
    AppLogger.instance.info(
      'timer: BREAK_RUNNING started (session ${s.id}, ${plannedSec}s, label=$reasonLabelOverride)',
    );
    state = TimerState(
      phase: TimerPhase.breakRunning,
      totalSec: plannedSec,
      elapsedSec: 0,
      pausedAccumSec: 0,
      currentSessionId: s.id,
      todayFocusSec: state.todayFocusSec,
      currentSessionStartedAt: s.startedAt,
      currentSessionPausedAt: null,
      blockReasonLabel: reasonLabelOverride,
      remoteMirrored: remoteMirror,
      silentBreak: silentBreakOverride,
    );
    if (!remoteMirror) await _stampLocalPhaseChange();
    _tickCount = 0;
    _endingSoonWarnedForSessionId = null;
    _restartTicker();

    // 잠금 여부를 먼저 확정해서 알림에 그대로 반영 — "지금 이게 무슨 모드고 얼마나
    // 묶이는 시간인지" 시작하는 그 순간 확실히 알 수 있게 (그래야 "말도 안되는
    // 블락 시간"처럼 느껴지지 않음). 아래 install() 호출도 이 값을 그대로 씀.
    // forceStrictLockOverride: "컴퓨터 사용 금지 시간" rules always strict-lock
    // regardless of the user's global strict-lock setting — see
    // ScheduledBreakRule.strictLock.
    // A silent break has no screen to show a lock reason on — see
    // ScheduledBreakRule.silentBreak's doc — so it always wins over any
    // strict-lock request, forced or not.
    // Everytime Reminder's resolved class intervals are a hard lock
    // exemption, including scheduled breaks that normally force strict lock
    // regardless of the global toggle. A class cancellation removes its
    // interval on the next BlueCloud schedule refresh, so a real class still
    // exempts the student while a cancelled class no longer does.
    final bool wakeLock =
        state.blockReasonLabel == '기상 이후 컴퓨터 차단' &&
        await _settings.getBool('wake_lock_enabled', false);
    final bool duringClass =
        await ClassLockPreparationService.shouldExemptBreakLockNow(
          forcedScheduledLock:
              forceStrictLockOverride || state.blockReasonLabel != null,
          forcedWakeLock: wakeLock,
        );
    if (duringClass && forceStrictLockOverride && !silentBreakOverride) {
      AppLogger.instance.info(
        'strict_lock: Everytime Reminder class interval is active — '
        'honoring class exemption despite scheduled strict-lock override',
      );
    }
    final bool normalLockAllowed =
        !silentBreakOverride &&
        !duringClass &&
        !forceStrictLockOverride &&
        await shouldStrictLockNow();
    final bool willStrictLock = shouldEngageStrictLockForBreak(
      silentBreak: silentBreakOverride,
      duringClass: duringClass,
      forceStrictLockOverride: forceStrictLockOverride,
      normalStrictLockAllowed: normalLockAllowed,
    );
    NotificationService.instance.show(
      '${reasonLabelOverride ?? "휴식"} 시작 · ${plannedSec ~/ 60}분${willStrictLock ? ' (실제 잠금 켜짐)' : ''}',
      '${_endTimeLabel(s.startedAt, plannedSec)}까지 진행됩니다',
    );

    final bool musicEnabled = await _settings.getBool(
      SettingsService.kBreakMusicEnabled,
      false,
    );
    if (musicEnabled) {
      final String source =
          await _settings.getString(
            SettingsService.kBreakMusicSource,
            'local',
          ) ??
          'local';
      switch (source) {
        case 'youtube':
          final String? playlist = await _settings.getString(
            SettingsService.kBreakMusicYoutubePlaylist,
          );
          if (playlist != null && playlist.isNotEmpty) {
            unawaited(
              SixVpnBridgeService.instance.requestBreakMusicUnblock(
                Duration(seconds: plannedSec),
              ),
            );
            unawaited(_audio.playYoutubePlaylistShuffled(playlist));
          }
          break;
        case 'spotify':
          final String? spotifyUrl = await _settings.getString(
            SettingsService.kBreakMusicSpotifyUrl,
          );
          if (spotifyUrl != null && spotifyUrl.isNotEmpty) {
            unawaited(
              SixVpnBridgeService.instance.requestBreakMusicUnblock(
                Duration(seconds: plannedSec),
              ),
            );
            unawaited(_audio.playSpotifyPlaylist(spotifyUrl));
          }
          break;
        case 'local':
        default:
          final String? musicPath = await _settings.getString(
            SettingsService.kBreakMusicPath,
          );
          final double volume = await _settings.getDouble(
            SettingsService.kBreakMusicVolume,
            0.6,
          );
          unawaited(
            _audio.playBreakMusic(
              filePath: musicPath,
              enabled: true,
              volume: volume,
            ),
          );
      }
    }

    // "컴퓨터 잠그기" mode (2026-08-01 user request: 다시 켜달라고 함) — re-enabled.
    // Known, unchanged limitation: the real Windows lock screen still covers
    // the whole display including this app, so remaining-time/break-reason
    // info is invisible while OS-locked (same caveat as when this was
    // disabled). LockScreenService itself already checks the no-lock
    // schedule + chat exemption before actually locking.
    unawaited(LockScreenService.instance.lockIfEnabledForBreak());

    // "실제 잠금" strict mode — separate from the disabled toggle above;
    // see KeyboardBlockService's doc for the full safety design. Reuses
    // willStrictLock computed above (right before the start notification)
    // rather than calling shouldStrictLockNow() a second time.
    if (willStrictLock) {
      _keyboardBlock.resetSaveGraceForNewBreak();
      final bool hooksInstalled = _keyboardBlock.install(
        maxDuration: Duration(seconds: plannedSec) + _kStrictLockFailsafeMargin,
      );
      state = state.copyWith(
        strictLockEnforced: shouldReportStrictLockEnforced(
          lockRequired: true,
          hooksInstalled: hooksInstalled,
        ),
        forcedLockProtectionActive: protectedFocusHandoff,
      );
      if (!hooksInstalled) {
        AppLogger.instance.error(
          'strict_lock: both native hooks were not installed at break start; timer self-heal will retry',
        );
      }
    } else {
      state = state.copyWith(
        strictLockEnforced: false,
        forcedLockProtectionActive: false,
      );
    }
  }

  /// Latches the end-of-focus protection when the active account policy says
  /// the following break will be strictly enforced. This runs on the timer
  /// tick and immediately before user pause/stop actions to avoid a boundary
  /// race. The latch is carried into that enforced break.
  Future<bool> _activateFinalFocusProtectionIfNeeded({
    bool forceRecheck = false,
  }) async {
    final TimerState current = state;
    if (current.phase != TimerPhase.focusRunning ||
        current.silentBreak ||
        current.forcedLockProtectionActive ||
        !isFinalOneSeventhWindow(
          totalSec: current.totalSec,
          remainingSec: current.remainingSec,
        )) {
      return current.forcedLockProtectionActive;
    }
    final String? sessionId = current.currentSessionId;
    final DateTime nowUtc = _nowUtc();
    if (!shouldRecheckFinalFocusProtection(
      sessionId: sessionId,
      lastAttemptSessionId: _finalFocusProtectionLastAttemptSessionId,
      lastAttemptAt: _finalFocusProtectionLastAttemptAt,
      now: nowUtc,
      retryInterval: _finalFocusProtectionRetryInterval,
      force: forceRecheck,
    )) {
      return state.forcedLockProtectionActive;
    }
    _finalFocusProtectionLastAttemptSessionId = sessionId;
    _finalFocusProtectionLastAttemptAt = nowUtc;
    final bool strictLockWillApply = await shouldStrictLockNow();
    if (state.phase != TimerPhase.focusRunning ||
        state.currentSessionId != sessionId ||
        !strictLockWillApply) {
      return state.forcedLockProtectionActive;
    }
    state = state.copyWith(forcedLockProtectionActive: true);
    AppLogger.instance.info(
      'timer: final focus seventh protected; strict break handoff latched '
      '(session=$sessionId remaining=${state.remainingSec}s total=${state.totalSec}s)',
    );
    return true;
  }

  /// Continue only the uncompleted portion of an observed activity rest.
  /// Never replace another device's session or a deliberate mandatory lock.
  Future<void> continueActivityRest({
    required DateTime startedAt,
    required int totalSeconds,
  }) async {
    if (state.phase != TimerPhase.idle ||
        state.stopReason == 'user' ||
        totalSeconds <= 0 ||
        !startedAt.add(Duration(seconds: totalSeconds)).isAfter(_nowUtc()))
      return;
    await _startBreak(
      startedAt: startedAt,
      durationSecOverride: totalSeconds,
      onlyIfIdle: true,
    );
    if (state.phase == TimerPhase.breakRunning &&
        !state.remoteMirrored &&
        state.currentSessionStartedAt?.isAtSameMomentAs(startedAt) == true) {
      state = state.copyWith(elapsedSec: _currentElapsedSec());
    }
  }

  /// Gate for "실제 잠금" (the keyboard-block strict lock) — separate from
  /// [LockScreenService], which owns the same two exemption checks for the
  /// (currently disabled) OS-lock path. This used to be the ONLY strict-lock
  /// gate: it just checked the on/off setting, with no awareness of the
  /// no-lock schedule or the chat/API "잠금 예외" override at all.
  ///
  /// @incident 2026-07-27: user had an active no-lock schedule slot
  /// covering the current time, expecting strict lock to be suppressed
  /// exactly like it is for the OS-lock path — but strict lock ignored the
  /// schedule entirely and locked anyway, because nothing here ever called
  /// [NoLockScheduleService.isNoLockNow]. Every decision is logged (not just
  /// warnings) so a future "왜 지금 잠겼지" report can be answered straight
  /// from the log file instead of re-diagnosing this from scratch.
  /// Clamps any requested break duration to [kMaxSaneBreakDurationSec] —
  /// the single choke point every break's final planned duration passes
  /// through, regardless of whether it came from the normal settings
  /// slider, a [DurationOverrideRule], a [ScheduledBreakRule] (local or
  /// 6VPN-synced), or a scheduled-break command. `requestedSec <= 0` is
  /// also caught here (would otherwise end the break instantly next tick,
  /// which is its own kind of "말도 안되는" — nonsensical — outcome) and
  /// floored to 1 minute instead. Logs loudly and notifies the user
  /// whenever it actually had to correct something, so a future "왜 이렇게
  /// 오래 잠겼지" report is self-explanatory from the log alone.
  int _sanitizeBreakDurationSec(
    int requestedSec, {
    required String origin,
    int ceilingSec = kMaxSaneBreakDurationSec,
  }) {
    if (requestedSec > 0 && requestedSec <= ceilingSec) return requestedSec;

    final int corrected = requestedSec <= 0 ? 60 : ceilingSec;
    AppLogger.instance.warn(
      'sanity_guard: 비정상적인 차단 시간 감지 — 요청값 ${requestedSec}s (약 ${(requestedSec / 3600).toStringAsFixed(1)}시간), '
      'origin=$origin, ceiling=${ceilingSec}s. ${corrected}s(${corrected ~/ 60}분)로 자동 보정합니다.',
    );
    return corrected;
  }

  /// Same idea as [_sanitizeBreakDurationSec] but for focus sessions — a
  /// single ceiling ([kMaxSaneFocusDurationSec]) since there's no
  /// scheduled-lock-vs-casual distinction to make for focus time.
  int _sanitizeFocusDurationSec(int requestedSec, {required String origin}) {
    if (requestedSec > 0 && requestedSec <= kMaxSaneFocusDurationSec)
      return requestedSec;

    final int corrected = requestedSec <= 0 ? 60 : kMaxSaneFocusDurationSec;
    AppLogger.instance.warn(
      'sanity_guard: 비정상적인 집중 시간 감지 — 요청값 ${requestedSec}s (약 ${(requestedSec / 3600).toStringAsFixed(1)}시간), '
      'origin=$origin, ceiling=${kMaxSaneFocusDurationSec}s. ${corrected}s(${corrected ~/ 60}분)로 자동 보정합니다.',
    );
    return corrected;
  }

  /// Exempt only this PC's ordinary break lock, including mirrored breaks.
  /// Preserve the shared session/deadline and all named, wake and class locks.
  Future<bool> allowsSelectedRestActivity() async {
    if (!PomodoroGameRestBridge.instance.selectedRestActive ||
        state.phase != TimerPhase.breakRunning ||
        state.blockReasonLabel != null)
      return false;
    final expected = state.currentSessionId;
    final classBlocked =
        await ClassLockPreparationService.shouldBlockPomodoroNow();
    return expected == state.currentSessionId &&
        allowsRestActivityDuringBreak(
          selectedActivity: PomodoroGameRestBridge.instance.selectedRestActive,
          breakRunning: state.phase == TimerPhase.breakRunning,
          remoteMirrored: state.remoteMirrored,
          reasonLabel: state.blockReasonLabel,
          classBlocked: classBlocked,
        );
  }

  Future<void> reconcileRestActivityLock() => _onClassLockBoundary();

  void _notifyStrictLockSkippedOnce(String details) {
    final String sessionKey =
        state.currentSessionId ??
        'no-session:${state.currentSessionStartedAt?.millisecondsSinceEpoch ?? state.phase.name}:${state.blockReasonLabel ?? ''}';
    if (_lockSkipNotifiedForSessionId == sessionKey) return;
    _lockSkipNotifiedForSessionId = sessionKey;
    NotificationService.instance.show('이번 휴식엔 잠금이 적용되지 않아요', details);
  }

  Future<bool> shouldStrictLockNow() async {
    final int temporaryReleaseUntilMs = await _settings.getInt(
      SettingsService.kTemporaryInputReleaseUntilMs,
      0,
    );
    if (temporaryReleaseUntilMs > 0) {
      // This key belonged to the removed 15-minute bypass. Treat it as stale.
      await _settings.setInt(SettingsService.kTemporaryInputReleaseUntilMs, 0);
    }
    // A save-grace is a temporary, user-requested input release. Policy
    // refreshes (class-boundary, call and wake reconciliation) must not
    // reinstall the keyboard hook before its own expiry callback runs.
    if (_keyboardBlock.isSaveGraceActive) return false;
    if (await allowsSelectedRestActivity()) return false;
    // @incident 2026-08-20: user reported strict lock/forced break silently
    // not engaging during a break with no visible explanation — every skip
    // path below used to only log to AppLogger, which nobody reads live.
    // Confirmed via real log evidence (app-2026-08-20.log, app-2026-08-19.log)
    // that the actual cause was the master switch itself being OFF (e.g.
    // left disabled by a prior EmergencyUnlockService/AnomalyGuardService
    // trip, or the 설정 탭 toggle) — not one of the exemption services. Every
    // branch now also fires a user-visible toast so "why didn't it lock"
    // never again requires digging into the log file to answer.
    if (await _settings.getBool(SettingsService.kLockFeatureDisabled, false)) {
      AppLogger.instance.info(
        'strict_lock: lock feature master switch is OFF — not locking',
      );
      _notifyStrictLockSkippedOnce(
        '잠금 기능 마스터 스위치가 꺼져 있습니다 — 설정 탭에서 다시 켤 수 있어요',
      );
      return false;
    }
    final bool strictLockEnabled = await _settings.getBool(
      SettingsService.kBreakStrictLockEnabled,
      false,
    );
    final bool wakeLock =
        state.blockReasonLabel == '기상 이후 컴퓨터 차단' &&
        await _settings.getBool('wake_lock_enabled', false);
    if (!strictLockEnabled && !wakeLock) {
      AppLogger.instance.info('strict_lock: setting is off — not locking');
      return false;
    }
    if (await LockExceptionService.instance.isSuspendedNow()) {
      AppLogger.instance.info(
        'strict_lock: an active chat/API 잠금 예외 is suppressing the lock — skipping',
      );
      _notifyStrictLockSkippedOnce('활성화된 잠금 예외(채팅/API)가 있어 이번 휴식은 잠기지 않습니다');
      return false;
    }
    if (await CallExemptionService.instance.isInCallNow()) {
      AppLogger.instance.info(
        'strict_lock: call-exempt app is in foreground — skipping lock',
      );
      _notifyStrictLockSkippedOnce('통화 앱이 실행 중이라 이번 휴식은 잠기지 않습니다');
      return false;
    }
    // @incident 2026-08-21: user turned "실제 잠금" on explicitly and it never
    // engaged while a terminal/Claude Code was in the foreground — traced to
    // this exemption. Removed the dev-work check from this gate: per
    // timer1/CLAUDE.md's 2026-07-24 rule ("사용자가 의도적으로 켠 잠금에는 [예외가]
    // 적용되지 않는다"), an explicitly-enabled strict lock must not be
    // skippable by any foreground-app exemption. DevWorkExemptionService still
    // suppresses *auto-timer-start* (see [AutoTimerService]) — that's a
    // different, non-safety-critical decision (don't interrupt dev work with
    // an unrequested new session) and is unaffected by this change.
    if (await NoLockScheduleService.isNoLockNow()) {
      AppLogger.instance.info(
        'strict_lock: current time is inside a no-lock schedule slot — skipping lock',
      );
      _notifyStrictLockSkippedOnce(
        '현재 시간이 no-lock 예약 구간에 포함되어 이번 휴식은 잠기지 않습니다',
      );
      return false;
    }
    if (await ClassLockPreparationService.shouldExemptBreakLockNow(
      forcedScheduledLock: state.blockReasonLabel != null,
      forcedWakeLock: wakeLock,
    )) {
      AppLogger.instance.info(
        'strict_lock: selected class break-lock exemption is active — skipping lock',
      );
      _notifyStrictLockSkippedOnce('선택한 수업의 잠금 해제 시간이라 이번 휴식은 잠기지 않습니다');
      return false;
    }
    AppLogger.instance.info(
      'strict_lock: no exemption applies — locking for this break',
    );
    return true;
  }

  /// Restore the current break after the user leaves the expected companion app and begins
  /// interacting with another app. The existing session and remaining time
  /// stay intact; lock policy is checked again before reinstalling the hook.
  Future<bool> relockAfterEmergencyDesktopWork() async {
    if (!_keyboardBlock.isEmergencyDesktopAccessActive ||
        state.phase != TimerPhase.breakRunning) {
      return false;
    }
    final String? expectedSessionId = state.currentSessionId;
    _keyboardBlock.resumeAfterEmergencyDesktopWork();
    final bool strictLock =
        !state.silentBreak && !state.isPaused && await shouldStrictLockNow();
    final TimerState current = state;
    if (!shouldReinstallBreakLock(
      expectedSessionId: expectedSessionId,
      currentSessionId: current.currentSessionId,
      breakRunning: current.phase == TimerPhase.breakRunning,
      paused: current.isPaused,
      remainingSec: current.remainingSec,
    )) {
      return false;
    }
    if (strictLock) {
      LockExceptionApiServer.instance.setMediaLockActive(true);
      _keyboardBlock.install(
        maxDuration:
            Duration(seconds: current.remainingSec) +
            _kStrictLockFailsafeMargin,
      );
      AppLogger.instance.info(
        'strict_lock: re-locked after 35 Closer Timer lost foreground during emergency desktop access',
      );
    } else {
      LockExceptionApiServer.instance.setMediaLockActive(false);
      AppLogger.instance.info(
        'strict_lock: emergency desktop ended; overlay will return without keyboard block because lock policy is inactive',
      );
    }
    return true;
  }

  /// Reinstall only the keyboard hook for a wake-owned break if its bounded
  /// failsafe elapsed. The wake deadline and timer session remain untouched.
  Future<void> ensureWakeOwnedStrictLock(String ownerLabel) async {
    if (_keyboardBlock.designPreviewActive) return;
    final TimerState before = state;
    if (before.blockReasonLabel != ownerLabel ||
        !wakeLockShouldRestoreStrictLock(
          ownsWakeBreak: true,
          breakRunning: before.phase == TimerPhase.breakRunning,
          paused: before.isPaused,
          silent: before.silentBreak,
          installed: _keyboardBlock.isInstalled,
          saveGraceActive: _keyboardBlock.isSaveGraceActive,
          emergencyDesktopAccess: _keyboardBlock.isEmergencyDesktopAccessActive,
          callPassthrough: before.inCallPassthrough,
        )) {
      return;
    }
    if (!await shouldStrictLockNow()) return;

    final TimerState current = state;
    if (current.currentSessionId != before.currentSessionId ||
        current.blockReasonLabel != ownerLabel ||
        !wakeLockShouldRestoreStrictLock(
          ownsWakeBreak: true,
          breakRunning: current.phase == TimerPhase.breakRunning,
          paused: current.isPaused,
          silent: current.silentBreak,
          installed: _keyboardBlock.isInstalled,
          saveGraceActive: _keyboardBlock.isSaveGraceActive,
          emergencyDesktopAccess: _keyboardBlock.isEmergencyDesktopAccessActive,
          callPassthrough: current.inCallPassthrough,
        ) ||
        current.remainingSec <= 0) {
      return;
    }
    _keyboardBlock.install(
      maxDuration:
          Duration(seconds: current.remainingSec) + _kStrictLockFailsafeMargin,
    );
    AppLogger.instance.warn(
      'strict_lock: wake-owned hook restored after its safety failsafe; '
      'session=${current.currentSessionId} remaining=${current.remainingSec}s',
    );
  }

  /// Re-evaluates [CallExemptionService] periodically WHILE a break's
  /// strict lock is already active — see [_callPassthroughCheckEveryNTicks]'s
  /// incident note. Every other exemption check in this file only runs at a
  /// single decision point (break-start, resume, save-grace-reinstall); this
  /// is the one that keeps watching for the rest of the break, so a call
  /// starting AFTER the lock already engaged still gets caught.
  ///
  /// Symmetric: lifts the block the moment a call-exempt app appears, and
  /// re-installs it (after a full [shouldStrictLockNow] re-check, not just
  /// the call check alone, so any other exemption — chat/API, no-lock
  /// schedule — that changed in the meantime is honored too) once the call
  /// app is gone again, for whatever time remains in the break.
  Future<void> _onClassLockBoundary() async {
    if (await ClassLockPreparationService.shouldBlockPomodoroNow() &&
        state.phase == TimerPhase.focusRunning &&
        !state.isPaused) {
      await pauseFocus(reason: 'class-schedule');
    }
    if (state.phase == TimerPhase.breakRunning) {
      if (await ClassLockPreparationService.shouldExemptBreakLockNow() ||
          await ClassLockPreparationService.isSuspendedNow()) {
        AppLogger.instance.info(
          'class_lock_boundary: class preparation or schedule active -> stopping break to idle',
        );
        await stopToIdle(suppressAutoStart: true, stopReason: 'class-preparation');
        return;
      }
    }
    if (state.phase != TimerPhase.breakRunning || state.isPaused) return;
    final String? expectedSessionId = state.currentSessionId;
    final bool strictLock = !state.silentBreak && await shouldStrictLockNow();
    final TimerState current = state;
    // The schedule check can outlive the break that triggered it (for
    // example while the PC resumes from sleep). Ignore stale results so
    // they cannot reinstall the lock after this break reaches zero/IDLE.
    if (!shouldReinstallBreakLock(
      expectedSessionId: expectedSessionId,
      currentSessionId: current.currentSessionId,
      breakRunning: current.phase == TimerPhase.breakRunning,
      paused: current.isPaused,
      remainingSec: current.remainingSec,
    )) {
      return;
    }
    if (strictLock) {
      LockExceptionApiServer.instance.setMediaLockActive(!current.silentBreak);
      if (!_keyboardBlock.isInstalled) {
        _keyboardBlock.install(
          maxDuration:
              Duration(seconds: current.remainingSec) +
              _kStrictLockFailsafeMargin,
        );
      }
    } else {
      LockExceptionApiServer.instance.setMediaLockActive(false);
      if (_keyboardBlock.isInstalled) _keyboardBlock.uninstall();
    }
  }

  Future<void> _checkCallPassthrough() async {
    if (!_keyboardBlock.isInstalled && !state.inCallPassthrough) {
      return; // Nothing locked, nothing to lift — most ticks take this path.
    }

    final String? expectedSessionId = state.currentSessionId;
    final bool inCallNow = await CallExemptionService.instance.isInCallNow();
    if (!shouldReinstallBreakLock(
      expectedSessionId: expectedSessionId,
      currentSessionId: state.currentSessionId,
      breakRunning: state.phase == TimerPhase.breakRunning,
      paused: state.isPaused,
      remainingSec: state.remainingSec,
    )) {
      return;
    }

    if (inCallNow && !state.inCallPassthrough) {
      AppLogger.instance.info(
        'strict_lock: call-exempt app detected mid-break — lifting lock automatically',
      );
      _keyboardBlock.uninstall();
      state = state.copyWith(inCallPassthrough: true);
      return;
    }

    if (!inCallNow && state.inCallPassthrough) {
      final bool strictLock = await shouldStrictLockNow();
      final TimerState current = state;
      if (!shouldReinstallBreakLock(
            expectedSessionId: expectedSessionId,
            currentSessionId: current.currentSessionId,
            breakRunning: current.phase == TimerPhase.breakRunning,
            paused: current.isPaused,
            remainingSec: current.remainingSec,
          ) ||
          !current.inCallPassthrough) {
        return;
      }
      LockExceptionApiServer.instance.setMediaLockActive(
        !current.silentBreak && strictLock,
      );
      if (strictLock) {
        AppLogger.instance.info(
          'strict_lock: call ended — re-locking for the remainder of this break',
        );
        _keyboardBlock.install(
          maxDuration:
              Duration(seconds: current.remainingSec) +
              _kStrictLockFailsafeMargin,
        );
      } else {
        AppLogger.instance.info(
          'strict_lock: call ended but another exemption now applies — staying unlocked',
        );
      }
      state = state.copyWith(inCallPassthrough: false);
    }
  }

  /// "시간대별 커스텀 집중/휴식 시간" — if a [DurationOverrideRule] window is
  /// active right now, its focusMin wins over the normal 일반 모드 default
  /// (설정 tab's slider / kFocusDurationSec). Falls back to the normal
  /// default outside any configured window, or if none are configured at
  /// all — existing installs with no overrides behave exactly as before.
  Future<int> _effectiveFocusDurationSec() async {
    // Mac's own `settings.timeOverrides` slots take priority — mirrors the
    // priority Mac itself gives them (its slots are the only override
    // concept it has). Windows-native [DurationOverrideRule]s are checked
    // next, then the plain default. See [TimeOverrideService].
    final int? macOverrideSec = await TimeOverrideService.instance
        .activeFocusOverrideSec();
    if (macOverrideSec != null) {
      AppLogger.instance.info(
        'time_override: using ${macOverrideSec ~/ 60}m focus (Mac time-of-day slot)',
      );
      return macOverrideSec;
    }
    final DurationOverrideRule? rule =
        await DurationOverrideService.activeRuleAt();
    if (rule != null) {
      AppLogger.instance.info(
        'duration_override: using ${rule.focusMin}m focus (rule ${rule.id})',
      );
      return rule.focusMin * 60;
    }
    return _settings.getInt(SettingsService.kFocusDurationSec, 25 * 60);
  }

  /// Same idea as [_effectiveFocusDurationSec] but for break duration.
  Future<int> activityRestDurationSec() async {
    final configured = await _effectiveBreakDurationSec();
    final minimum = await _settings.getInt('activity_rest_minimum_sec', 0);
    return _sanitizeBreakDurationSec(
      minimum > configured ? minimum : configured,
      origin: 'activity rest minimum',
    );
  }

  Future<int> _effectiveBreakDurationSec() async {
    final int? macOverrideSec = await TimeOverrideService.instance
        .activeBreakOverrideSec();
    if (macOverrideSec != null) {
      AppLogger.instance.info(
        'time_override: using ${macOverrideSec ~/ 60}m break (Mac time-of-day slot)',
      );
      return macOverrideSec;
    }
    final DurationOverrideRule? rule =
        await DurationOverrideService.activeRuleAt();
    if (rule != null) {
      AppLogger.instance.info(
        'duration_override: using ${rule.breakMin}m break (rule ${rule.id})',
      );
      return rule.breakMin * 60;
    }
    // "앱 감지 기반 자동 공부 모드" — the focus session just finished was
    // extended by StudyModeService, so the break that follows it also uses
    // the extended length (e.g. 10분 instead of 5분). Only the ONE break
    // right after a committed session gets this — resetForNewSession()
    // clears the flag the moment the next focus session starts.
    if (_studyMode.committedForCurrentSession) {
      final int extendedBreakMin = await _settings.getInt(
        SettingsService.kStudyModeExtendedBreakMin,
        10,
      );
      AppLogger.instance.info(
        'study_mode: using extended ${extendedBreakMin}m break (session was study-committed)',
      );
      return extendedBreakMin * 60;
    }
    return _settings.getInt(SettingsService.kBreakDurationSec, 5 * 60);
  }

  /// Extends the CURRENTLY RUNNING focus session's total length in place —
  /// used both by [StudyModeService]'s app-detected auto-extend and by
  /// [extendFocusByMinutes] (the user's manual "overwrite the timer"
  /// control). Never shrinks (pass a smaller value and it's a no-op) and
  /// never applies outside an active, non-null focus session. Persists to
  /// `sessions.planned_duration_sec` immediately (same column
  /// [_restoreRunningSessionIfAny] reads) so the extension survives a crash/
  /// restart instead of silently reverting to the original length.
  Future<void> extendCurrentFocusSession(
    int newTotalSec, {
    required String reason,
  }) async {
    if (state.phase != TimerPhase.focusRunning ||
        state.currentSessionId == null)
      return;
    if (newTotalSec <= state.totalSec) return;
    final int clamped = newTotalSec.clamp(0, kMaxSaneFocusDurationSec);
    state = state.copyWith(totalSec: clamped);
    await _repo.updatePlannedDuration(state.currentSessionId!, clamped);
    AppLogger.instance.info(
      'study_mode: extended focus session ${state.currentSessionId} to ${clamped}s ($reason)',
    );
  }

  /// Manual "overwrite 타이머" control (2026-07-28 user request) — lets the
  /// user add time to the running focus session on demand, independent of
  /// (and available even with) StudyModeService's automatic detection off.
  Future<void> extendFocusByMinutes(int minutes) async {
    await extendCurrentFocusSession(
      state.totalSec + minutes * 60,
      reason: 'manual',
    );
  }

  Future<void> _onTick() async {
    if (_tickInProgress) return;
    _tickInProgress = true;
    try {
      await _onTickOnce();
    } finally {
      _tickInProgress = false;
    }
  }

  Future<void> _onTickOnce() async {
    // Last line of defense: even though every break's duration is already
    // sanitized at the moment it's *started* (_startBreak) or *restored*
    // (_restoreRunningSessionIfAny), this catches the case where totalSec
    // somehow ends up insane anyway — a code path this guard doesn't know
    // about yet, or state corrupted some other way. Checked every tick (a
    // single int comparison, negligible cost) rather than periodically, so
    // a bad state gets caught and fixed within one second of appearing
    // instead of lingering.
    if (state.phase == TimerPhase.breakRunning) {
      final int ceiling = state.blockReasonLabel != null
          ? kMaxScheduledLockDurationSec
          : kMaxCasualBreakDurationSec;
      if (state.totalSec > ceiling) {
        await _emergencyEndInsaneBreak();
        return;
      }
      // Master switch self-heal: only relevant for a labeled/locked break
      // (a plain unlabeled Pomodoro break is unaffected by the switch, so
      // skip the settings read entirely for the common case).
      if (state.blockReasonLabel != null || _keyboardBlock.isInstalled) {
        if (await _settings.getBool(
          SettingsService.kLockFeatureDisabled,
          false,
        )) {
          await _forceEndBreakDueToLockDisabled();
          return;
        }
      }
      if (_tickCount % _callPassthroughCheckEveryNTicks == 0) {
        await _checkCallPassthrough();
      }
      // Self-heal: If strict lock should be active for this break, ensure both
      // the keyboard hook and mouse hook stay installed. If Windows dropped the hook
      // due to timeout during a lag spike, taskmgr kill recovery, or heavy I/O, reinstall it immediately.
      if (!state.isPaused &&
          !state.silentBreak &&
          !state.isBreakExpired &&
          state.remainingSec > 0 &&
          !_keyboardBlock.isSaveGraceActive &&
          !_keyboardBlock.isEmergencyDesktopAccessActive &&
          !_keyboardBlock.designPreviewActive) {
        if (!_keyboardBlock.isInstalled && await shouldStrictLockNow()) {
          AppLogger.instance.warn(
            'strict_lock: hook missing during active strict break (${state.remainingSec}s left) — self-healing hook installation',
          );
          final bool hooksInstalled = _keyboardBlock.install(
            maxDuration:
                Duration(seconds: state.remainingSec) +
                _kStrictLockFailsafeMargin,
          );
          state = state.copyWith(
            strictLockEnforced: shouldReportStrictLockEnforced(
              lockRequired: true,
              hooksInstalled: hooksInstalled,
            ),
          );
        }
      }
    }

    // Same last-line-of-defense idea as the break check above, for focus.
    // Unlike a break, focus carries no lock/keyboard-block risk, so rather
    // than abandon the session outright, cap totalSec down to the ceiling
    // in place — the normal `elapsed >= state.totalSec` check right below
    // then naturally rolls it into a completed session and starts the
    // break, exactly like it would if the (corrected) duration had simply
    // finished. Never fires for a legitimate session — see
    // kMaxSaneFocusDurationSec's doc.
    if (state.phase == TimerPhase.focusRunning &&
        state.totalSec > kMaxSaneFocusDurationSec) {
      AppLogger.instance.warn(
        'sanity_guard: 진행 중인 집중 세션의 totalSec(${state.totalSec}s, 약 '
        '${(state.totalSec / 3600).toStringAsFixed(1)}시간)이 정상 범위를 벗어나 ${kMaxSaneFocusDurationSec}s로 '
        '보정합니다 (session=${state.currentSessionId}).',
      );
      state = state.copyWith(totalSec: kMaxSaneFocusDurationSec);
    }

    final DateTime nowUtc = _nowUtc();
    final DateTime? lastTickAt = _lastLiveTickAt;
    _lastLiveTickAt = nowUtc;
    final bool suspendGapDetected =
        lastTickAt != null &&
        nowUtc.difference(lastTickAt) > _kSuspendGapThreshold;
    // A gap in Timer.periodic ticks is evidence that this process was
    // suspended (commonly because Windows slept), not evidence that the user
    // was away while the computer remained usable. Do not convert that gap
    // into an automatic rest or clear the persisted session. If the session
    // expired during sleep, the suspend-expiry branch below ends it without
    // starting a break or lock; otherwise the same session continues with its
    // wall-clock remaining time.
    if (suspendGapDetected && state.phase != TimerPhase.idle) {
      AppLogger.instance.info(
        'timer: ${nowUtc.difference(lastTickAt).inSeconds}s tick gap detected (likely system sleep); preserving active session instead of counting it as user absence',
      );
    }
    final int elapsed = _currentElapsedSec(nowUtc: nowUtc);
    // Publish the real zero boundary before async completion work begins.
    // AppRoot listens for remainingSec == 0 and immediately releases the
    // keyboard/media lock and hides the fullscreen red overlay. Keeping the
    // display pinned at 00:01 here made a delayed session write look like a
    // break that had not ended yet, and hid the precise point where the lock
    // must be released.
    if (elapsed != state.elapsedSec) {
      state = state.copyWith(elapsedSec: elapsed);
    }
    if (state.phase == TimerPhase.focusRunning) {
      await _activateFinalFocusProtectionIfNeeded();
    }
    _tickCount++;

    if (_tickCount % _persistEveryNTicks == 0 &&
        state.currentSessionId != null) {
      unawaited(_persistProgress(elapsed));
    }

    // Debugging aid (2026-07-28 user request, "대낮에 8시간 블락, 00:00으로
    // 표기됨" — the previous logs didn't have enough to diagnose this after
    // the fact). One line every 60s while ANY break runs, cheap (no I/O,
    // just an int mod + log line) — gives a full trail of totalSec vs
    // elapsedSec vs remainingSec vs wall-clock time-of-day for whichever
    // break is active, so a future "왜 대낮에 8시간 잠겼지" report can be
    // answered from the log alone instead of needing to reproduce it live.
    if (state.phase == TimerPhase.breakRunning && _tickCount % 60 == 0) {
      AppLogger.instance.info(
        'break_heartbeat: label=${state.blockReasonLabel} strictLockInstalled=${_keyboardBlock.isInstalled} '
        'totalSec=${state.totalSec} elapsedSec=${state.elapsedSec} remainingSec=${state.remainingSec} '
        'startedAt=${state.currentSessionStartedAt} now=$nowUtc',
      );
    }

    if (state.phase == TimerPhase.focusRunning &&
        _tickCount % _sixVpnPollEveryNTicks == 0 &&
        state.currentSessionId != null) {
      final DateTime? startedAt = state.currentSessionStartedAt;
      if (startedAt != null) {
        final int? sec = await _sixVpn.distractionSecondsSince(startedAt);
        if (sec != null) {
          state = state.copyWith(sixVpnDistractionSec: sec);
        }
      }
    }

    if (state.phase == TimerPhase.focusRunning &&
        _tickCount % _appUsagePollEveryNTicks == 0 &&
        state.currentSessionId != null) {
      unawaited(
        _appUsage
            .sampleForSession(
              state.currentSessionId!,
              sampledSeconds: _appUsagePollEveryNTicks,
            )
            .then(
              (String? tag) => _studyMode.onSample(
                tag,
                onCommit: () async {
                  final int extendedFocusMin = await _settings.getInt(
                    SettingsService.kStudyModeExtendedFocusMin,
                    50,
                  );
                  await extendCurrentFocusSession(
                    extendedFocusMin * 60,
                    reason: 'app_detected',
                  );
                },
              ),
            ),
      );
    }

    // "끝나기 5분 전에 알려주는 것 또한 필수" (user request) — fires exactly once
    // per session, guarded by session id rather than a plain bool so a
    // fresh session's tick never gets skipped by a stale flag.
    final int remaining = state.totalSec - elapsed;
    if (remaining <= _kEndingSoonWarningSec &&
        remaining > 0 &&
        state.currentSessionId != null &&
        _endingSoonWarnedForSessionId != state.currentSessionId) {
      _endingSoonWarnedForSessionId = state.currentSessionId;
      final String phaseLabel = state.phase == TimerPhase.focusRunning
          ? '집중'
          : '휴식';
      NotificationService.instance.show(
        '$phaseLabel 종료 5분 전',
        '${_hm(remaining)} 남았습니다',
      );
    }

    if (elapsed >= state.totalSec) {
      if (suspendGapDetected) {
        // @incident 2026-08-04 ("절전모드 했다가 켰는데 쉬는 시간이 발동됨"): the
        // gap since the last tick is way more than one second — the PC was
        // almost certainly asleep/suspended, and `elapsed` only reached
        // totalSec because that downtime counted as if it were active
        // progress. Mirrors _restoreRunningSessionIfAny's exact protection
        // for the equivalent app-restart case: don't auto-advance into the
        // next phase (starting a real break/keyboard-lock the user never
        // asked for while away) — just end this session and land on IDLE,
        // same as any other "session ended early" outcome.
        AppLogger.instance.info(
          'timer: tick gap of ${nowUtc.difference(lastTickAt).inSeconds}s detected (PC likely slept) while '
          '${state.phase} was running -> stopping to IDLE instead of auto-advancing to the next phase',
        );
        await stopToIdle(stopReason: 'automatic', suppressAutoStart: true);
        // A wake event is not a focus-start intent. Leave normal genuine-
        // input qualification to AutoTimerService; RiseSync protection keeps
        // its separate ownership/deadline rules.
      } else {
        await _onPhaseComplete();
      }
    }
  }

  Future<void> alignRunningSessionStart(
    DateTime startedAt, {
    int? durationSec,
  }) async {
    if (state.phase == TimerPhase.idle || state.currentSessionId == null)
      return;
    // Same guard as [_sanitizeRemoteStartedAt] on a fresh start (2026-07-29i)
    // — re-anchoring an ALREADY-RUNNING session's start to a skewed remote
    // timestamp is just as capable of making [_currentElapsedSec] read as
    // instantly-expired on the very next tick, silently ending a session
    // that was progressing completely normally a second ago.
    final int total = durationSec == null
        ? state.totalSec
        : (state.phase == TimerPhase.focusRunning
              ? _sanitizeFocusDurationSec(durationSec, origin: 'align')
              : _sanitizeBreakDurationSec(
                  durationSec,
                  origin: 'align',
                  ceilingSec: state.blockReasonLabel != null
                      ? kMaxScheduledLockDurationSec
                      : kMaxCasualBreakDurationSec,
                ));
    final DateTime? normalized = _sanitizeRemoteStartedAt(
      startedAt,
      total,
      origin: 'align',
    );
    if (normalized == null ||
        (state.currentSessionStartedAt == normalized &&
            total == state.totalSec &&
            state.pausedAccumSec == 0))
      return;
    state = state.copyWith(
      currentSessionStartedAt: normalized,
      totalSec: total,
      pausedAccumSec: 0,
    );
    state = state.copyWith(elapsedSec: _currentElapsedSec(nowUtc: _nowUtc()));
    await _repo.updateStartedAt(state.currentSessionId!, normalized);
    AppLogger.instance.info(
      'timer: aligned running session ${state.currentSessionId} to shared start=${normalized.toIso8601String()}',
    );
  }

  /// "자가진단/자가치유" (2026-07-28 user request): unconditionally ends a
  /// break whose duration is beyond [kMaxSaneBreakDurationSec] — always
  /// uninstalls the keyboard block first (never leave the user locked out
  /// while sorting out what happened), regardless of the normal strict-lock
  /// escape rules, since a "말도 안되는" duration is itself evidence
  /// something upstream is broken and no exemption logic should apply.
  Future<void> _emergencyEndInsaneBreak() async {
    AppLogger.instance.error(
      'sanity_guard: 실행 중인 휴식의 totalSec(${state.totalSec}s, 약 '
      '${(state.totalSec / 3600).toStringAsFixed(1)}시간)이 정상 범위를 벗어나 즉시 종료합니다 '
      '(session=${state.currentSessionId}).',
    );
    _ticker?.cancel();
    _keyboardBlock.uninstall(forBreakEnd: true);
    suppressAutoStartUntilExplicitStart();
    final String? sessionId = state.currentSessionId;
    if (sessionId != null) {
      final int actualDuration = _currentElapsedSec();
      await _repo.finishSession(
        sessionId,
        status: SessionStatus.interrupted,
        actualDurationSec: actualDuration,
      );
    }
    unawaited(_audio.stop());
    NotificationService.instance.show(
      '비정상적인 차단을 자동으로 해제했습니다',
      '차단 시간이 비정상적으로 길어 안전을 위해 즉시 종료했습니다 — 다시 잠기면 앱 로그를 확인해주세요',
    );
    await _loadTodayTotal();
    state = state.copyWith(
      phase: TimerPhase.idle,
      totalSec: 0,
      elapsedSec: 0,
      clearSessionId: true,
    );
  }

  /// Master-switch self-heal (2026-07-28, "완전히 안정화되기 전까지는 꺼줘"): if
  /// the user flips [SettingsService.kLockFeatureDisabled] on WHILE a
  /// labeled/strict break is already running, this ends it immediately on
  /// the next tick instead of making them wait for it to finish naturally
  /// — the whole point of the switch is instant relief from a currently
  /// stuck/too-long block, not just preventing future ones.
  Future<void> _forceEndBreakDueToLockDisabled() async {
    AppLogger.instance.warn(
      'lock_disabled: ending active break early (label=${state.blockReasonLabel}, '
      'totalSec=${state.totalSec}, elapsedSec=${state.elapsedSec}) — lock feature master switch is OFF',
    );
    _ticker?.cancel();
    _keyboardBlock.uninstall(forBreakEnd: true);
    suppressAutoStartUntilExplicitStart();
    final String? sessionId = state.currentSessionId;
    if (sessionId != null) {
      final int actualDuration = _currentElapsedSec();
      await _repo.finishSession(
        sessionId,
        status: SessionStatus.interrupted,
        actualDurationSec: actualDuration,
      );
    }
    unawaited(_audio.stop());
    NotificationService.instance.show(
      '잠금 기능이 꺼져 있어 진행 중이던 차단을 종료했습니다',
      '설정에서 "잠금 기능 일시 중지"를 다시 끄면 정상적으로 잠깁니다',
    );
    await _loadTodayTotal();
    state = state.copyWith(
      phase: TimerPhase.idle,
      totalSec: 0,
      elapsedSec: 0,
      clearSessionId: true,
    );
  }

  Future<void> _onPhaseComplete() async {
    final expectedState = state;
    _ticker?.cancel();
    if (state.phase == TimerPhase.focusRunning && !state.remoteMirrored) {
      final expected = state.currentSessionId;
      await PomodoroGameRestBridge.instance.refresh();
      if (state.phase != TimerPhase.focusRunning ||
          state.currentSessionId != expected)
        return;
    }
    final restCompletion = await allowsSelectedRestActivity();
    if (state.currentSessionId != expectedState.currentSessionId ||
        state.phase != expectedState.phase)
      return;
    _keyboardBlock.uninstall(forBreakEnd: true);
    final TimerState completedState = state;
    final int actualDuration = _currentElapsedSec();
    final String? sessionId = completedState.currentSessionId;
    final TimerCompletionAction action = completionActionFor(
      completedState.phase,
    );

    // A completed break ends this Pomodoro run. Publish IDLE and persist the
    // no-auto-start barrier before session I/O so the UI and lock do not stay
    // at 00:00, and returning from a save grace cannot start another focus.
    if (action == TimerCompletionAction.stopIdle) {
      if (!restCompletion) {
        suppressAutoStartUntilExplicitStart();
      }
      state = completedState.copyWith(
        phase: TimerPhase.idle,
        totalSec: 0,
        elapsedSec: 0,
        clearSessionId: true,
        stopReason: 'automatic',
      );
    }
    if (sessionId != null) {
      await _repo.finishSession(
        sessionId,
        status: SessionStatus.completed,
        actualDurationSec: actualDuration,
      );
    }
    if (action == TimerCompletionAction.startBreak) {
      final int completedCount =
          await _settings.getInt(SettingsService.kCompletedFocusCount, 0) + 1;
      await _settings.setInt(
        SettingsService.kCompletedFocusCount,
        completedCount,
      );
      await _loadTodayTotal();
      // 2026-08-30 사용자 요청(2차, 1차 "휴식을 스킵해줘"를 사용자가 곧바로 정정함):
      //   "휴식 스킵이라기보다는 휴식때 컴터가 안잠기게 해줘
      //    1 통화중인 컴터는 안잠긴다
      //    2 통화중이지 않은 컴터는 휴식으로 잠긴다
      //    물론 잠김은 잠김으로 설정한 유저만 그렇고, 그게 아니라면 스킵이 가능하다"
      //
      // 즉 통화 중이라고 무조건 휴식을 없애는 게 아니라, **잠금을 쓰는 사용자**에게는
      // 휴식은 그대로 오되 잠기지만 않아야 한다(그 동작은 이미 shouldStrictLockNow()와
      // break_view/lock_screen의 call-exempt 분기에 구현돼 있다 — 여기서 손대지 않는다).
      // 스킵은 애초에 잠금을 안 쓰는 사용자에게만 의미가 있다: 잠금이 없으면 휴식은
      // 그냥 10분짜리 빈 시간이라 통화 중엔 건너뛰는 편이 낫다.
      //
      // 잠금을 "쓰는" 기준 = 마스터 스위치가 켜져 있고(kLockFeatureDisabled=false),
      // 키보드 차단이든 컴퓨터 잠금이든 하나라도 켜둔 경우.
      final bool lockMasterOff = await _settings.getBool(
        SettingsService.kLockFeatureDisabled,
        false,
      );
      final bool usesLock =
          !lockMasterOff &&
          ((await _settings.getBool(
                SettingsService.kBreakStrictLockEnabled,
                false,
              )) ||
              (await _settings.getBool(
                SettingsService.kBreakLockComputerEnabled,
                false,
              )));
      if (!usesLock && await CallExemptionService.instance.isInCallNow()) {
        AppLogger.instance.info(
          'timer: FOCUS_DONE, call-exempt app active and lock is not in use — skipping break',
        );
        NotificationService.instance.show(
          '통화 중이라 휴식을 건너뛰었어요',
          '잠금을 쓰지 않는 설정이라 통화 중 휴식은 건너뜁니다',
        );
        unawaited(_audio.stop());
        await startFocus();
        return;
      }
      AppLogger.instance.info('timer: FOCUS_DONE -> starting break');
      await _startBreak();
    } else {
      AppLogger.instance.info(
        'timer: BREAK_DONE -> IDLE; next focus requires explicit start',
      );
      unawaited(_audio.stop());
      await _loadTodayTotal();
      await _stampLocalPhaseChange();
    }
  }

  /// Freezes the in-progress break's countdown: the tick timer is
  /// cancelled entirely so `elapsedSec`/the ring/the mm:ss digits genuinely
  /// stop advancing (not a UI-only pause). Only valid during breakRunning —
  /// see the 설정 tab's "휴식 중 일시정지 허용" toggle, which gates whether the
  /// UI even offers this.
  Future<void> pauseBreak() async {
    if (state.phase != TimerPhase.breakRunning || state.isPaused) return;
    if (state.forcedLockProtectionActive) {
      AppLogger.instance.info(
        'timer: break pause rejected after final-focus protection handoff',
      );
      NotificationService.instance.show(
        '강제 잠금 타이머는 지금 중단할 수 없어요',
        '집중 시간의 마지막 1/7부터 보호 중입니다. 휴식이 끝나면 자동으로 풀립니다.',
      );
      return;
    }
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: break pause rejected by active class schedule interval',
      );
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final int elapsed = _currentElapsedSec(nowUtc: nowUtc);
    _ticker?.cancel();
    _ticker = null;
    // Pausing is an explicit ask for control back — lift the keyboard
    // block immediately rather than leaving it up while frozen.
    _keyboardBlock.uninstall();
    state = state.copyWith(
      isPaused: true,
      elapsedSec: elapsed,
      currentSessionPausedAt: nowUtc,
    );
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: break paused');
  }

  // Refresh the boundary from the real session clock, including the fraction
  // of a second between the last ticker publication and a manual action.
  void _refreshFocusElapsedForManualAction() {
    if (state.phase == TimerPhase.focusRunning &&
        !state.isPaused &&
        state.currentSessionStartedAt != null) {
      state = state.copyWith(elapsedSec: _currentElapsedSec());
    }
  }

  /// Explicit CLI/agent pause. Unlike idle pause, this is never auto-resumed
  /// by the activity guard.
  Future<void> pauseFocus({String reason = 'manual'}) async {
    if (state.phase != TimerPhase.focusRunning || state.isPaused) return;
    _refreshFocusElapsedForManualAction();
    if (state.manualActionsProtected ||
        await _activateFinalFocusProtectionIfNeeded(forceRecheck: true)) {
      NotificationService.instance.show(
        '강제 잠금 타이머는 지금 중단할 수 없어요',
        '타이머의 보호 구간에서는 수동으로 일시정지할 수 없습니다.',
      );
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final int elapsed = _currentElapsedSec(nowUtc: nowUtc);
    _ticker?.cancel();
    _ticker = null;
    state = state.copyWith(
      isPaused: true,
      isIdlePaused: false,
      elapsedSec: elapsed,
      currentSessionPausedAt: nowUtc,
    );
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus paused ($reason)');
  }

  /// Resumes an explicitly paused focus session from its saved remaining time.
  Future<void> resumeFocus() async {
    if (!state.remoteMirrored && PomodoroGameRestBridge.instance.restInProgress)
      return;
    if (state.phase != TimerPhase.focusRunning || !state.isPaused) return;
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: focus resume rejected by active class schedule interval',
      );
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final DateTime? pauseStartedAt = state.currentSessionPausedAt;
    final int resumedPausedAccum =
        state.pausedAccumSec +
        (pauseStartedAt == null
            ? 0
            : nowUtc.difference(pauseStartedAt.toUtc()).inSeconds);
    state = state.copyWith(
      isPaused: false,
      isIdlePaused: false,
      pausedAccumSec: resumedPausedAccum,
      currentSessionPausedAt: null,
      elapsedSec: _currentElapsedSec(nowUtc: nowUtc),
    );
    _restartTicker();
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus resumed by local agent command');
  }

  /// Resumes a paused break from exactly where it left off.
  Future<void> resumeBreak() async {
    if (state.phase != TimerPhase.breakRunning || !state.isPaused) return;
    final String? expectedSessionId = state.currentSessionId;
    final DateTime nowUtc = _nowUtc();
    final DateTime? pauseStartedAt = state.currentSessionPausedAt;
    final int resumedPausedAccum =
        state.pausedAccumSec +
        (pauseStartedAt == null
            ? 0
            : nowUtc.difference(pauseStartedAt.toUtc()).inSeconds);
    state = state.copyWith(
      isPaused: false,
      pausedAccumSec: resumedPausedAccum,
      currentSessionPausedAt: null,
      elapsedSec: _currentElapsedSec(nowUtc: nowUtc),
    );
    _restartTicker();
    final bool strictLock = await shouldStrictLockNow();
    final TimerState current = state;
    if (strictLock &&
        shouldReinstallBreakLock(
          expectedSessionId: expectedSessionId,
          currentSessionId: current.currentSessionId,
          breakRunning: current.phase == TimerPhase.breakRunning,
          paused: current.isPaused,
          remainingSec: current.remainingSec,
        )) {
      _keyboardBlock.install(
        maxDuration:
            Duration(seconds: current.remainingSec) +
            _kStrictLockFailsafeMargin,
      );
    }
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: break resumed');
  }

  Future<void> observeAbsence({
    required String expectedSessionId,
    required bool away,
    Duration? completedAbsence,
  }) async {
    if (state.currentSessionId != expectedSessionId ||
        state.phase == TimerPhase.idle)
      return;
    final expectedPhase = state.phase;
    bool isEligible() =>
        state.currentSessionId == expectedSessionId &&
        state.phase == expectedPhase &&
        state.phase != TimerPhase.idle &&
        !state.remoteMirrored &&
        state.blockReasonLabel == null &&
        !state.forcedLockProtectionActive &&
        !state.isPaused;

    state = state.copyWith(isAway: away);

    if (!state.remoteMirrored &&
        state.phase == TimerPhase.focusRunning &&
        state.isPaused &&
        state.isIdlePaused) {
      state = state.copyWith(isPaused: false, isIdlePaused: false);
      final elapsed = _currentElapsedSec(nowUtc: _nowUtc());
      if (elapsed != state.elapsedSec) {
      state = state.copyWith(elapsedSec: elapsed);
    }
      _ensureTickerForCurrentFocus();
      await _stampLocalPhaseChange();
      if (state.currentSessionId != expectedSessionId ||
          state.phase != expectedPhase)
        return;
    }

    if (completedAbsence == null ||
        completedAbsence < const Duration(milliseconds: 300000))
      return;
    if (!isEligible()) return;

    final callCheck =
        await (_absenceIsInCall?.call() ??
            CallExemptionService.instance.isInCallNow());
    if (callCheck || !isEligible()) return;

    final classCheck =
        await (_absenceClassBlocked?.call() ??
            ClassLockPreparationService.shouldBlockPomodoroNow());
    if (classCheck || !isEligible()) return;

    final needed = state.phase == TimerPhase.focusRunning
        ? await _effectiveBreakDurationSec()
        : state.totalSec;

    if (!isEligible()) return;

    if (needed > 0 &&
        needed <= kMaxCasualBreakDurationSec &&
        completedAbsence >= Duration(seconds: needed)) {
      await stopToIdle(
        stopReason: 'auto-idle',
        recordAsManualStop: false,
        suppressAutoStart: true,
        expectedSessionId: expectedSessionId,
      );
    }
  }

  /// Freezes an in-progress focus session's countdown because
  /// [FocusIdleGuardService] detected no mouse/keyboard input for a while —
  /// the away-from-keyboard stretch stops counting as focus time instead of
  /// silently running the clock down to a break the user never earned
  /// (@incident 2026-07-24e: "15분 동안은 내가 작업한게 아니었는데 쉬는 시간이
  /// 작동했네"). Only ever called by the idle guard, never from UI — there is
  /// no manual pause button for focus.
  Future<void> pauseForIdle({bool remoteIdleConfirmed = false}) async {
    if (state.phase != TimerPhase.focusRunning || state.isPaused) return;
    final String? expectedSessionId = state.currentSessionId;
    // 2026-08-30 사용자 요청("통화할때는 우회해줘"): 통화 중에는 유휴로 보지 않는다.
    // 왜 필요했나 — 실측 2026-08-30: 디스코드 통화 중에 자동 일시정지가 하루 35번
    // 걸렸다. 통화는 말로 하는 일이라 키보드/마우스 입력이 없고, 그래서 idle guard가
    // 매번 "자리 비움"으로 판정해 카운트다운을 얼렸다. 사용자 눈에는 앱이 멈춘 것과
    // 구별되지 않아 "포모도로가 freeze했다"는 신고로 이어졌다.
    //
    // 이 앱은 이미 통화 중임을 알고 있었다 — CallExemptionService가 잠금/전체화면
    // 오버레이를 면제하는 데 쓰이고 있었다(strict_lock, break_view). 다만 그 지식을
    // 유휴 판정에는 한 번도 쓰지 않아서, "통화 중이면 사용자가 있는 것"이라는 같은
    // 전제가 한쪽에만 적용돼 있었다. 이 분기가 그 불일치를 없앤다.
    //
    // 비용 걱정 없음: isInCallNow()는 EnumProcesses 전수 스캔이라 매 틱 호출은
    // 피해야 하지만(_callPassthroughCheckEveryNTicks 참고), 이 함수는 idle guard가
    // 실제로 발동할 때만 불린다(하루 수십 회 수준).
    if (await CallExemptionService.instance.isInCallNow()) {
      AppLogger.instance.info(
        'timer: idle detected but a call-exempt app is active — not pausing',
      );
      return;
    }
    // A mirrored focus may pause only after FocusIdleGuardService has
    // confirmed that the peer also exceeded the idle threshold. Local
    // inactivity alone must never pause work happening on the other device.
    if (state.remoteMirrored && !remoteIdleConfirmed) {
      AppLogger.instance.info(
        'timer: local idle detected for a mirrored focus without peer-idle confirmation — not pausing',
      );
      return;
    }
    // CallExemptionService above awaits a process scan. A scheduled break can
    // replace the focus session during that await; never apply the stale idle
    // decision to the newly-started break (or a different focus session).
    if (!shouldCommitIdlePause(
      isFocusRunning: state.phase == TimerPhase.focusRunning,
      currentSessionId: state.currentSessionId,
      expectedSessionId: expectedSessionId,
      isPaused: state.isPaused,
      remoteMirrored: state.remoteMirrored,
      remoteIdleConfirmed: remoteIdleConfirmed,
    )) {
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final int elapsed = _currentElapsedSec(nowUtc: nowUtc);
    _ticker?.cancel();
    _ticker = null;
    state = state.copyWith(
      isPaused: true,
      isIdlePaused: true,
      elapsedSec: elapsed,
      currentSessionPausedAt: nowUtc,
    );
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus auto-paused (idle)');
  }

  Future<void> pauseFromPeer() async {
    if (state.phase != TimerPhase.focusRunning || state.isPaused) return;
    final DateTime nowUtc = _nowUtc();
    final int elapsed = _currentElapsedSec(nowUtc: nowUtc);
    _ticker?.cancel();
    _ticker = null;
    state = state.copyWith(
      isPaused: true,
      isIdlePaused: false,
      elapsedSec: elapsed,
      currentSessionPausedAt: nowUtc,
    );
    // Peer-originated and Selah holds are state changes too. Stamp them so
    // Blue Cloud can publish the pause instead of repeatedly replaying the
    // older running snapshot from the other device.
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus paused by shared peer session');
  }

  Future<void> resumeFromPeer() async {
    if (state.phase != TimerPhase.focusRunning || !state.isPaused) return;
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: peer focus resume rejected by active class schedule interval',
      );
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final DateTime? pauseStartedAt = state.currentSessionPausedAt;
    final int resumedPausedAccum =
        state.pausedAccumSec +
        (pauseStartedAt == null
            ? 0
            : nowUtc.difference(pauseStartedAt.toUtc()).inSeconds);
    state = state.copyWith(
      isPaused: false,
      isIdlePaused: false,
      pausedAccumSec: resumedPausedAccum,
      currentSessionPausedAt: null,
      elapsedSec: _currentElapsedSec(nowUtc: nowUtc),
    );
    _restartTicker();
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus resumed by shared peer session');
  }

  void markSessionAsShared() {
    if (state.phase == TimerPhase.idle || state.remoteMirrored) return;
    state = state.copyWith(remoteMirrored: true);
    AppLogger.instance.info(
      'timer: matching peer startsAt; treating session as shared',
    );
  }

  /// Resumes a focus session paused by [pauseForIdle] the moment the idle
  /// guard sees fresh input — resumes exactly where it left off, no user
  /// action needed.
  Future<void> resumeFromIdle() async {
    if (state.phase != TimerPhase.focusRunning ||
        !state.isPaused ||
        !state.isIdlePaused)
      return;
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: idle focus resume rejected by active class schedule interval',
      );
      return;
    }
    final DateTime nowUtc = _nowUtc();
    final DateTime? pauseStartedAt = state.currentSessionPausedAt;
    final int resumedPausedAccum =
        state.pausedAccumSec +
        (pauseStartedAt == null
            ? 0
            : nowUtc.difference(pauseStartedAt.toUtc()).inSeconds);
    state = state.copyWith(
      isPaused: false,
      isIdlePaused: false,
      pausedAccumSec: resumedPausedAccum,
      currentSessionPausedAt: null,
      elapsedSec: _currentElapsedSec(nowUtc: nowUtc),
    );
    _restartTicker();
    await _stampLocalPhaseChange();
    AppLogger.instance.info('timer: focus resumed (activity detected)');
  }

  /// The idle stretch got long enough (default 15m, see
  /// [SettingsService.kFocusAutoResetThresholdMin]) that resuming a
  /// paused-for-hours session later would be more confusing than useful —
  /// treat it as abandoned and drop back to idle, same as the user hitting
  /// stop. A fresh focus session can be started once they're actually back.
  Future<void> abandonIdleFocus({required String expectedSessionId}) async {
    if (state.phase != TimerPhase.focusRunning ||
        state.currentSessionId != expectedSessionId) {
      return;
    }
    // @incident 2026-08-31 ("포모도로 타이머가 방금 멈추었어"): a session mirrored in
    // from the peer was abandoned 2.2s after it started, and the resulting idle
    // was then pushed back over sync — killing the peer's session too, which is
    // what the user actually saw stop. The local keyboard being idle proves
    // nothing here: when the Mac starts the session the user is sitting at the
    // MAC, so this machine is idle by definition and the guard fires instantly.
    //
    // This is the mirror image of the [remoteMirrored] rule already applied to
    // the pause/resume and re-anchor paths ("the remote never started this
    // session, so it has no standing to..."): a locally-observed idle has no
    // standing to end a session this device did not start. Sessions started
    // here are unaffected — that is the case the guard exists for.
    //
    // FocusIdleGuardService calls this only after its combined local+peer
    // activity age reaches the configured reset threshold. A mirrored
    // session is therefore safe to abandon here: both devices are idle.
    AppLogger.instance.info(
      'timer: focus session abandoned after prolonged idle -> back to IDLE',
    );
    await stopToIdle(
      stopReason: 'auto-idle',
      suppressAutoStart: true,
      expectedSessionId: expectedSessionId,
    );
  }

  Future<void> toggleBreakPause() async {
    if (state.isPaused) {
      await resumeBreak();
    } else {
      await pauseBreak();
    }
  }

  /// User explicitly skips the current break ("건너뛰고 집중 시작").
  Future<void> skipBreak() async {
    if (state.phase != TimerPhase.breakRunning) return;
    if (state.forcedLockProtectionActive) {
      NotificationService.instance.show(
        '강제 잠금 휴식은 건너뛸 수 없어요',
        '집중 시간의 마지막 1/7부터 보호 중입니다. 휴식이 끝나면 자동으로 다음 단계로 넘어갑니다.',
      );
      return;
    }
    if (await ClassLockPreparationService.shouldBlockPomodoroNow()) {
      AppLogger.instance.info(
        'timer: break skip rejected by active class schedule interval',
      );
      return;
    }
    if (state.strictLockEnforced || await shouldStrictLockNow()) {
      NotificationService.instance.show(
        '강제 잠금 휴식은 건너뛸 수 없어요',
        '잠금 시간이 끝나면 자동으로 다음 단계로 넘어갑니다.',
      );
      return;
    }
    _ticker?.cancel();
    _keyboardBlock.uninstall(forBreakEnd: true);
    final String? sessionId = state.currentSessionId;
    if (sessionId != null) {
      final int actualDuration = _currentElapsedSec();
      await _repo.finishSession(
        sessionId,
        status: SessionStatus.interrupted,
        actualDurationSec: actualDuration,
        wasSkipped: true,
      );
    }
    AppLogger.instance.info(
      'timer: break skipped by user -> starting next focus',
    );
    unawaited(_audio.stop());
    await startFocus();
  }

  /// "정기 쉬는 시간" (see ScheduledBreakWatcher) — forces a break to start
  /// RIGHT NOW with a specific duration, regardless of what the normal
  /// focus/break cycle is doing. A running focus session is interrupted
  /// (marked interrupted, not silently discarded — its elapsed time is
  /// still recorded) rather than left to finish first, since the whole
  /// point of a scheduled break is that it happens at a fixed wall-clock
  /// time. No-op if a break is already running (nothing to force).
  Future<void> startScheduledBreak(
    int durationSec, {
    String? label,
    bool strictLock = false,
    bool silentBreak = false,
  }) async {
    // The master switch only needs to veto breaks that could actually trap
    // the user (keyboard/screen lock) — that's what it was built for during
    // the lock-bug incidents. A non-strict break never installs the keyboard
    // hook or locks the screen (see _startBreak/kBreakStrictLockEnabled), so
    // it's just a visual timer + optional sound. Refusing those too silently
    // breaks Mac->Windows break mirroring (SYNC_BLUEPRINT.md §8) any time the
    // switch is left on, which defeats the point of an *emergency* switch by
    // making it a de-facto permanent setting. Only strict/locking breaks are
    // still vetoed here.
    if (strictLock &&
        await _settings.getBool(SettingsService.kLockFeatureDisabled, false)) {
      AppLogger.instance.warn(
        'scheduled_break: lock feature master switch is OFF — refusing to start STRICT scheduled break '
        '(label=$label, would-have-been=${durationSec}s)',
      );
      return;
    }
    if (state.phase == TimerPhase.breakRunning) return;
    if (state.phase == TimerPhase.focusRunning) {
      _ticker?.cancel();
      final String? sessionId = state.currentSessionId;
      if (sessionId != null) {
        final int actualDuration = _currentElapsedSec();
        await _repo.finishSession(
          sessionId,
          status: SessionStatus.interrupted,
          actualDurationSec: actualDuration,
        );
      }
      AppLogger.instance.info(
        'timer: scheduled break interrupting an in-progress focus session',
      );
    }
    await _startBreak(
      durationSecOverride: durationSec,
      reasonLabelOverride: label,
      forceStrictLockOverride: strictLock,
      silentBreakOverride: silentBreak,
    );
  }

  /// Cancels only the exact local scheduled occurrence already started for
  /// the date the user just skipped. The recurring rule remains unchanged and
  /// no manual-stop/auto-start suppression flag is written.
  Future<bool> cancelScheduledBreakForDateException({
    required ScheduledBreakRule rule,
    required DateTime exceptionDate,
  }) async {
    final TimerState current = state;
    final String? sessionId = current.currentSessionId;
    if (current.phase != TimerPhase.breakRunning ||
        sessionId == null ||
        !matchesScheduledBreakExceptionOccurrence(
          rule: rule,
          exceptionDate: exceptionDate,
          activeLabel: current.blockReasonLabel,
          activeStartedAt: current.currentSessionStartedAt,
          activeDurationSec: current.totalSec,
          remoteMirrored: current.remoteMirrored,
        )) {
      return false;
    }
    await stopToIdle(
      stopReason: 'schedule-exception',
      recordAsManualStop: false,
      expectedSessionId: sessionId,
    );
    final bool canceled =
        state.phase == TimerPhase.idle && state.currentSessionId == null;
    if (canceled) {
      AppLogger.instance.info(
        'timer: active scheduled occurrence canceled by one-date exception '
        '(rule=${rule.id}, date=${exceptionDate.year.toString().padLeft(4, '0')}-'
        '${exceptionDate.month.toString().padLeft(2, '0')}-'
        '${exceptionDate.day.toString().padLeft(2, '0')})',
      );
    }
    return canceled;
  }

  /// Mirrors a remote device's break start (Wi-Fi or iCloud channel) — the
  /// user explicitly wants both devices locked into rest at the same time
  /// (SYNC_BLUEPRINT.md §8): "한쪽만 일하고 있다고 해서 다른 PC 세션은 휴식시간이
  /// 안되는 것이 안되길 원해". Unlike a remote FOCUS start (which stays
  /// conservative and only mirrors while locally idle, see
  /// MacSyncService._applyRemote), a break is a rest-enforcement signal, so
  /// this reuses [startScheduledBreak]'s interrupt-an-active-focus-session
  /// behavior. Always called with strictLock=false, so `kLockFeatureDisabled`
  /// never blocks the visual mirroring itself; a remote break signal still
  /// can never lock the keyboard/screen on a machine the user has emergency-
  /// unlocked (see EMERGENCY_PROTOCOL.md), because that gate lives in
  /// `shouldStrictLockNow()` and stays independent of this one. No label
  /// override -> reads as a normal casual break, so the receiving device's
  /// OWN strict-lock/schedule settings decide whether this actually locks,
  /// same as any locally-started break.
  Future<void> startBreakFromRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  }) async {
    if (state.phase == TimerPhase.breakRunning) return;
    await _startBreak(
      startedAt: startedAt,
      remoteMirror: true,
      durationSecOverride: durationSecOverride,
    );
  }

  /// Mirrors a remote device's FOCUS start — see [startFocus]'s
  /// `remoteMirror` param and [TimerState.remoteMirrored]'s doc for why
  /// this distinction exists (@incident 2026-07-29). Kept as a separate
  /// named entry point (rather than exposing `remoteMirror` on the public
  /// [TimerEngineRef] interface) so nothing outside this file can ever
  /// accidentally mark a LOCAL start as remote-originated.
  Future<void> startFocusFromRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  }) async {
    await startFocus(
      startedAt: startedAt,
      remoteMirror: true,
      durationSecOverride: durationSecOverride,
    );
  }

  /// Public read of the durations THIS device would actually use for a
  /// session started right now — i.e. after [DurationOverrideRule] /
  /// Mac `timeOverrides` / 공부 모드 have had their say, not the raw 설정
  /// slider value. [MacSyncService.buildSnapshot] pushes these so the peer
  /// can start a matching-length session of its own instead of falling back
  /// to its own unaware default (@incident 2026-08-27).
  Future<int> effectiveFocusDurationSec() => _effectiveFocusDurationSec();
  Future<int> effectiveBreakDurationSec() => _effectiveBreakDurationSec();

  /// Stops the machine entirely and returns to idle (e.g. user pauses from
  /// the widget's minimal controls).
  Future<void> stopToIdle({
    bool suppressAutoStart = false,
    String stopReason = 'user',
    bool recordAsManualStop = true,
    String? expectedSessionId,
    String? diagnosticId,
  }) async {
    if (stopReason == 'user') {
      _refreshFocusElapsedForManualAction();
      if (!state.manualActionsProtected) {
        await _activateFinalFocusProtectionIfNeeded(forceRecheck: true);
      }
    }
    final TimerStopDiagnosticService diagnostics =
        TimerStopDiagnosticService.instance;
    final TimerState initial = state;
    final String resolvedDiagnosticId =
        diagnosticId ??
        diagnostics.begin(
          action: 'timer-engine-stop',
          phase: initial.phase.name,
          remainingSec: initial.remainingSec,
          sessionId: initial.currentSessionId,
          guarded: false,
          endProtected: state.manualActionsProtected,
        );
    diagnostics.record(
      resolvedDiagnosticId,
      'engine_entered',
      detail: 'reason=$stopReason expectedSession=$expectedSessionId',
    );
    if (expectedSessionId != null &&
        state.currentSessionId != expectedSessionId) {
      diagnostics.record(
        resolvedDiagnosticId,
        'engine_refused',
        detail:
            'reason=session_id_mismatch expected=$expectedSessionId actual=${state.currentSessionId}',
      );
      return;
    }
    final TimerState beforeStop = state;
    if (shouldBlockManualForcedLockAction(
      userRequested: stopReason == 'user',
      protectionActive: beforeStop.manualActionsProtected,
    )) {
      AppLogger.instance.info(
        'timer: manual stop refused during final-focus forced-lock protection '
        '(session=${beforeStop.currentSessionId})',
      );
      diagnostics.record(
        resolvedDiagnosticId,
        'engine_refused',
        detail: 'reason=forced_lock_final_one_seventh',
      );
      NotificationService.instance.show(
        '강제 잠금 타이머는 지금 중단할 수 없어요',
        '집중 시간의 마지막 1/7부터 보호 중입니다. 휴식이 끝나면 자동으로 풀립니다.',
      );
      return;
    }
    if (suppressAutoStart && expectedSessionId == null) {
      suppressAutoStartUntilExplicitStart();
    }
    _ticker?.cancel();
    _ticker = null;
    _keyboardBlock.uninstall(forBreakEnd: true);
    final String? sessionId = state.currentSessionId;
    if (sessionId != null) {
      final int actualDuration = _currentElapsedSec();
      await _repo.finishSession(
        sessionId,
        status: SessionStatus.interrupted,
        actualDurationSec: actualDuration,
      );
    }
    if (expectedSessionId != null &&
        state.currentSessionId != expectedSessionId) {
      _ensureTickerForCurrentFocus();
      diagnostics.record(
        resolvedDiagnosticId,
        'engine_aborted',
        detail:
            'reason=session_changed_after_repository_write actual=${state.currentSessionId}',
      );
      return;
    }
    unawaited(_audio.stop());
    await _loadTodayTotal();
    if (expectedSessionId != null &&
        state.currentSessionId != expectedSessionId) {
      _ensureTickerForCurrentFocus();
      diagnostics.record(
        resolvedDiagnosticId,
        'engine_aborted',
        detail:
            'reason=session_changed_after_stats_reload actual=${state.currentSessionId}',
      );
      return;
    }
    if (suppressAutoStart) suppressAutoStartUntilExplicitStart();
    state = state.copyWith(
      phase: TimerPhase.idle,
      totalSec: 0,
      elapsedSec: 0,
      clearSessionId: true,
      stopReason: stopReason,
    );
    // stopToIdle is called both by a local stop and, from MacSyncService, to
    // mirror a peer's idle. Stamp it as local here; the mirror path in
    // MacSyncService overwrites these keys with the peer's values right after
    // so a mirrored idle still carries the originating device's timestamp.
    await _stampLocalPhaseChange();
    if (stopReason == 'user' && recordAsManualStop) {
      final int stopUpdatedAt = await _settings.getInt(
        SettingsService.kTimerLogicalUpdatedAtMs,
        0,
      );
      await _settings.setInt(
        SettingsService.kTimerLastManualStopUpdatedAtMs,
        stopUpdatedAt,
      );
    }
    AppLogger.instance.info(
      'timer: stopped to IDLE '
      '(reason=$stopReason, recordAsManualStop=$recordAsManualStop, '
      'suppressAutoStart=$suppressAutoStart)',
    );
    diagnostics.record(
      resolvedDiagnosticId,
      'engine_completed',
      detail: 'result=idle reason=$stopReason',
    );
  }

  void _restartTicker() {
    _ticker?.cancel();
    _ticker = null;
    _lastLiveTickAt = _nowUtc();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  void _ensureTickerForCurrentFocus() {
    if (state.phase != TimerPhase.focusRunning ||
        state.isPaused ||
        _ticker != null) {
      return;
    }
    _restartTicker();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _keyboardBlock.uninstall();
    super.dispose();
  }
}

final StateNotifierProvider<TimerEngine, TimerState> timerEngineProvider =
    StateNotifierProvider<TimerEngine, TimerState>((Ref ref) => TimerEngine());
