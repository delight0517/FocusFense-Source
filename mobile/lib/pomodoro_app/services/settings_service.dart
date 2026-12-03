import 'dart:convert';

import 'session_repository.dart';
import 'module_update_guard.dart';
import '../utils/shared_settings_merge.dart';
import 'app_logger.dart';

/// Typed convenience wrapper over the `settings` key/value table.
class SettingsService {
  SettingsService._();
  static final SettingsService instance = SettingsService._();

  final SessionRepository _repo = SessionRepository.instance;

  static const String kFocusDurationSec = 'focus_duration_sec';
  static const String kBreakDurationSec = 'break_duration_sec';
  static const String kSaveGraceLastUsedAtMs = 'save_grace_last_used_at_ms';
  static const String kSaveGraceDailyUsageV1 = 'save_grace_daily_usage_v1';
  // Absolute deadline for the active 2-minute save window, restored on app restart.
  static const String kSaveGraceActiveLeaseV1 = 'save_grace_active_lease_v1';
  // Absolute expiry for a user-requested temporary strict-break input release.
  // Persisted so restore/sleep cannot silently shorten or extend the lease.
  static const String kTemporaryInputReleaseUntilMs =
      'temporary_input_release_until_ms';
  static const String kSharedSettingsConflictsV1 =
      'shared_settings_conflicts_v1';
  // Keep an expired Pomodoro idle across sleep and app restart. It is cleared
  // only by an explicit local focus start, not by returning to the keyboard.
  static const String kAutoStartSuppressedAfterCompletion =
      'auto_start_suppressed_after_completion';
  static const int kDefaultSaveGraceDurationSec = 120;
  // Master kill switch (2026-07-28 user request: "에러가 계속 나서 너무 긴 시간을
  // 계속 블락해 — 완전히 안정화되기 전까지는 꺼줘") — while true, NO lock can
  // engage: strict lock (keyboard block) never installs, no scheduled/
  // labeled break (nightly safe mode, "컴퓨터 사용 금지 시간" rules, etc.) is
  // ever fired, and an already-active locked/labeled break gets force-ended
  // on the next tick. Normal short unlabeled Pomodoro breaks are NOT
  // affected — this is specifically for the "blocks for way too long"
  // failure mode, not the basic timer. Default false; user toggles back on
  // via 설정 once they trust the duration bugs are actually fixed.
  static const String kLockFeatureDisabled = 'lock_feature_disabled';
  static const String kWidgetOpacityIdle = 'widget_opacity_idle';
  static const String kWidgetOpacityHover = 'widget_opacity_hover';
  static const String kWidgetX = 'widget_x';
  static const String kWidgetY = 'widget_y';
  static const String kBreakMusicEnabled = 'break_music_enabled';
  static const String kBreakMusicVolume = 'break_music_volume';
  static const String kBreakMusicPath = 'break_music_path';
  static const String kBreakMusicSource =
      'break_music_source'; // 'local'|'youtube'|'spotify'
  static const String kBreakMusicYoutubePlaylist =
      'break_music_youtube_playlist';
  static const String kBreakMusicSpotifyUrl = 'break_music_spotify_url';
  static const String kThemeMode = 'theme_mode'; // light|dark|system
  // App display language — 'ko'|'en'. See I18n/t() in i18n_service.dart and
  // AppSettingsController.setLanguage(). Default 'ko' when unset (existing
  // installs), but a fresh install picks up the OS locale on first launch
  // (see AppSettingsController._load()).
  static const String kAppLanguage = 'app_language';
  static const String kAutostartEnabled = 'autostart_enabled';
  // See CloudAccountService — brainwire blue-cloud account (username +
  // password), stored in plaintext here matching the same tradeoff the old
  // Worker documented ("deliberately weak auth ... personal tool, not a
  // security-sensitive account system") rather than pretending this needs
  // real secret storage.
  static const String kCloudAccountUsername = 'cloud_account_username';
  // Stable Brainwire account identity. Unlike username, this survives alias
  // changes and resolves merged accounts to their active cloudUserId.
  static const String kCloudAccountUserId = 'cloud_account_user_id';
  // Guards applying a pulled cloud-account settings snapshot — same
  // updatedAt-gating pattern as kNoLockScheduleUpdatedAt / kScheduledBreakRulesUpdatedAt,
  // so a stale pull (e.g. right after this device itself just pushed) never
  // clobbers a newer local edit. Stores the remote `updatedAt` (ISO string)
  // last actually applied.
  static const String kCloudAccountLastAppliedRemoteUpdatedAt =
      'cloud_account_last_applied_remote_updated_at';
  // 2026-09-07: switched CloudAccountService's transport from the
  // cloud-account-storage Worker (username+PIN) to brainwire's blue-cloud
  // account system (email/username+password, JWT) so Windows shares the
  // SAME single cloud source Mac/iOS already use — see the hub mailbox
  // request `pomodoro_switch-to-bluecloud-only-sync.md`. Token is cached so
  // start() doesn't need the password on every launch; re-login with the
  // saved password only happens if a pull/push gets a 401 (expired/rotated).
  static const String kCloudAccountToken = 'cloud_account_brainwire_token';
  static const String kCloudAccountPassword =
      'cloud_account_brainwire_password';
  static const String kCloudAccountRev = 'cloud_account_brainwire_rev';
  static const String kCloudAccountDiagnosticAckIds =
      'cloud_account_diagnostic_ack_ids';
  // 'password' | 'google' (2026-09-07b) — which login method produced the
  // current token, so a 401 (expired/rotated token) knows whether a silent
  // background re-login is even possible (password: yes; google: no, needs
  // the user to click "Google로 로그인" again — a browser round-trip can't
  // happen unattended). Empty when logged out.
  static const String kCloudAccountAuthMethod =
      'cloud_account_brainwire_auth_method';
  // Default false: the widget stays visible at all times. When true,
  // restores the old behavior of hiding the widget after 5 idle minutes
  // (see IdleHideController).
  static const String kIdleAutoHideEnabled = 'idle_auto_hide_enabled';
  // Default true: mirrors 6VPN's always-on-in-background behavior — never
  // quit the app on minimize/close, no matter how idle it's been. When
  // false, restores the older behavior where an idle window with
  // auto-timer off actually exits on minimize/close (see main.dart's
  // _shouldQuitInsteadOfHide, @incident 2026-07-24d) instead of always
  // staying resident in the tray.
  static const String kAlwaysRunInBackground = 'always_run_in_background';
  static const String kFirstLaunchAutostartDone = 'first_launch_autostart_done';
  static const String kBreakPauseEnabled = 'break_pause_enabled';
  static const String kBreakShakePauseEnabled = 'break_shake_pause_enabled';
  static const String kBreakLockComputerEnabled = 'break_lock_computer_enabled';
  // "실제 잠금" break mode (2026-07-24): keyboard input is genuinely blocked
  // system-wide (WH_KEYBOARD_LL hook, see KeyboardBlockService) instead of
  // relying on the real Windows lock screen (which hides remaining-time
  // info — see kBreakLockComputerEnabled's doc). Off by default.
  // "오늘 많이 쓴 앱" 목록에서 사용자가 직접 숨긴 앱들 (2026-08-04 user request) —
  // kDefaultIgnoredSystemApps(app_tag_heuristics.dart)와 별개로, 사용자가 굳이
  // 태그를 매기고 싶지 않은 앱(개인 사정으로 카운팅하기 애매한 것들)을 추가로 숨길
  // 수 있게 함. CSV — CallExemptionService/NoLockSlot 등 이 저장소 전반의 관례.
  static const String kIgnoredAppsCsv = 'ignored_apps_csv';
  // "동결 설정" (2026-08-20 텔레그램 피드백: "포모도로 타이머가 마지막 2분이
  // 되었을때는, 그 타이머의 색이 동결된 색이 되어서 타이머 수정이 어렵게 해줘") —
  // 켜져 있고 남은 시간이 2분 이하면, 타이머 탭의 다이얼 색이 마지막 진행중 색으로
  // 고정되고(더 이상 focusGreen/breakRed 그라데이션을 안 따라감) "+25분" 연장
  // 버튼이 ConfirmGuardButton으로 감싸져 한 번 더 눌러야 실행됨 — 마지막 순간의
  // 실수 조작을 막기 위한 의도적 마찰. kBreakStrictLockEnabled(키보드 차단)와는
  // 별개 토글 — 그쪽을 안 켜도 이 동결/마찰만 켤 수 있음.
  static const String kFreezeLastTwoMinutesEnabled =
      'freeze_last_two_minutes_enabled';
  static const String kBreakStrictLockEnabled = 'break_strict_lock_enabled';
  // Bumped every time kBreakStrictLockEnabled is changed locally — lets
  // mac_sync_service/icloud_sync_service tell "the other device's copy of
  // this setting is actually newer" from "this is the same old value being
  // echoed back", the same updatedAt-gating pattern already used for the
  // no-lock schedule and the scheduled-break/duration-override rule sets.
  // See @incident 2026-08-04 ("윈도우 쪽에 강제 lock 모드를 해도 맥 쪽에는 자동으로
  // 적용이 안돼") — the setting was being PUSHED to the peer already, but
  // never had an updatedAt of its own, so there was no safe way to apply an
  // incoming value without risking an out-of-order overwrite.
  static const String kBreakStrictLockUpdatedAt =
      'break_strict_lock_updated_at';
  // Set once the user has clicked through the "이 잠금은 스스로 못 풀 수 있다" warning
  // dialog the first time they turn kBreakStrictLockEnabled on (2026-07-31, MVP_LAUNCH_
  // CHECKLIST.md Q4-1) — after that, later toggles don't nag again.
  static const String kBreakStrictLockWarningAcknowledged =
      'break_strict_lock_warning_acknowledged';
  // In-app "panic button" for strict lock (2026-07-31, MVP_LAUNCH_CHECKLIST.md Q4-2) — see
  // EmergencyUnlockService. Mirrors the field names scripts/emergency_unlock.ps1 already
  // writes directly to the DB, so both paths produce compatible audit trails.
  static const String kEmergencyUnlockApplyAtEpochMs =
      'emergency_unlock_apply_at_epoch_ms';
  static const String kEmergencyPrevLockFeatureDisabled =
      'emergency_prev_lock_feature_disabled';
  static const String kEmergencyPrevBreakStrictLockEnabled =
      'emergency_prev_break_strict_lock_enabled';
  static const String kEmergencyPrevAutoTimerEnabled =
      'emergency_prev_auto_timer_enabled';
  // Restricts kBreakLockComputerEnabled to a time-of-day/day-of-week
  // window (e.g. only lock during weekday work hours) instead of always.
  static const String kBreakLockScheduleEnabled = 'break_lock_schedule_enabled';
  static const String kBreakLockScheduleStartMin =
      'break_lock_schedule_start_min'; // minutes since midnight
  static const String kBreakLockScheduleEndMin = 'break_lock_schedule_end_min';
  static const String kBreakLockScheduleDays =
      'break_lock_schedule_days'; // "1,2,3,4,5" (1=Mon..7=Sun)
  // Bumped every time any of the three schedule fields above change locally —
  // same updatedAt-gating pattern as kBreakStrictLockUpdatedAt, added
  // 2026-08-12 so mac_sync_service/icloud_sync_service can apply an incoming
  // remote schedule value without risking an out-of-order overwrite. See
  // SYNC_BLUEPRINT.md §7.
  static const String kBreakLockScheduleUpdatedAt =
      'break_lock_schedule_updated_at';
  // JSON array of LockExceptionIntent — chat/API-driven "don't lock during
  // this window" overrides. See LockExceptionService.
  static const String kLockExceptionsJson = 'lock_exceptions_json';
  // Daily maximum local time for the post-wake input lock. Opt-in because
  // older installations did not have a cutoff; when enabled, a lock may run
  // only until this local wall-clock minute and is absent after that point.
  static const String kWakeLockEnabled = 'wake_lock_enabled';
  static const String kWakeLockMinutes = 'wake_lock_minutes';
  static const String kWakeLockCutoffEnabled = 'wake_lock_cutoff_enabled';
  static const String kWakeLockCutoffMinute = 'wake_lock_cutoff_minute';
  // "통화 중 강제 잠금 해제" (2026-08-03 user request, @incident "디코 통화 중인데
  // 컴터 잠궜어") — if the foreground app matches kCallExemptionApps at the
  // moment a break would lock the screen/keyboard, skip that lock entirely.
  // See CallExemptionService, consulted by both LockScreenService and
  // TimerEngine._shouldStrictLockNow.
  static const String kCallExemptionEnabled = 'call_exemption_enabled';
  // Comma-separated, case-insensitive exe names.
  static const String kCallExemptionApps = 'call_exemption_apps';
  // "클로드로 작업 중일 땐 자동 잠금/자동 타이머 재시작 끼어들지 않기" (2026-08-18 user
  // request, @incident "포모도로 타이머가 10분 동안 4번 시작됨" — 사용자 추정: 클로드로
  // 작업하느라 그런 것 같다). Same shape as kCallExemptionEnabled/kCallExemptionApps
  // but for dev-tool apps (terminal/IDE/Claude Code) — see
  // DevWorkExemptionService, consulted by AutoTimerService (don't
  // auto-start a new focus session) and TimerEngine._shouldStrictLockNow
  // (don't strict-lock a break) while a dev-tool app is in the foreground.
  static const String kDevWorkExemptionEnabled = 'dev_work_exemption_enabled';
  // Comma-separated, case-insensitive exe names.
  static const String kDevWorkExemptionApps = 'dev_work_exemption_apps';
  // Cross-platform key name kept as-is (not snake_case) — shared verbatim
  // with the Mac/iPhone sync contract, see MAC_SYNC_HANDOFF.md.
  static const String kSyncApiBaseUrl = 'sync.apiBaseUrl';
  static const String kSyncApiToken = 'sync.apiToken';
  static const String kSyncDeviceId = 'sync.deviceId';
  static const String kSyncEnabled = 'sync.enabled';
  static const String kSyncLastAppliedRemoteUpdatedAt =
      'sync.lastAppliedRemoteUpdatedAt';
  // v2 blue-cloud field-merge (2026-09-03, SYNC_V2_BLUECLOUD.md): the LOGICAL
  // time the timer phase last changed, and which device originated that
  // change — NOT the moment a snapshot was serialized. A snapshot that
  // re-states an unchanged phase must carry the SAME updatedAt every time, so
  // the worker's field-merge can reject a stale device re-asserting an old
  // state with a fresh clock. Written on every local phase transition
  // (TimerEngine) and overwritten with the peer's values whenever a phase is
  // mirrored in (MacSyncService). `kTimerLogicalUpdatedBy` holds 'local' as a
  // sentinel until buildSnapshot swaps in this device's real id.
  static const String kTimerLogicalUpdatedAtMs = 'sync.timerLogicalUpdatedAtMs';
  static const String kTimerLogicalUpdatedBy = 'sync.timerLogicalUpdatedBy';
  // Persist an explicit Stop tombstone so an older running snapshot cannot
  // resurrect that session after this app restarts.
  static const String kTimerLastManualStopUpdatedAtMs =
      'sync.timerLastManualStopUpdatedAtMs';
  // Off by default — pulling remote state can only ever push+log until the
  // user explicitly opts into letting a remote device's start/stop also
  // drive this one. See MacSyncService.
  static const String kSyncMirrorRemoteEnabled = 'sync.mirrorRemoteEnabled';
  // Master switch for the "Mac/Windows 설정 동기화" toggle (2026-08-12 user
  // request) — separate from kSyncMirrorRemoteEnabled, which is about live
  // timer-state mirroring (start/stop). Missing preference state defaults to
  // enabled so an authenticated account restores shared settings on existing
  // installs. An explicit false remains respected by MacSyncService and can
  // be selected by the user.
  static const String kSyncSettingsSyncEnabled = 'sync.settingsSyncEnabled';
  static const String kAutoTimerEnabled = 'auto_timer_enabled';
  static const String kAutoTimerThresholdMin = 'auto_timer_threshold_min';
  // "자리비움 자동 일시정지" (2026-07-24: 사용자가 자리를 비운 15분이 그대로 집중
  // 시간으로 카운트되어 휴식이 시작돼버린 문제 수정). 포커스 진행 중에만 적용 —
  // 휴식은 원래 자리를 비우는 시간이라 그대로 둠. See FocusIdleGuardService.
  static const String kFocusAutoPauseEnabled = 'focus_auto_pause_enabled';
  static const String kFocusAutoPauseThresholdMin =
      'focus_auto_pause_threshold_min';
  // Legacy long-idle observation threshold. Older releases used it to discard
  // a paused focus session; current behavior retains the session and only
  // logs once after this interval so sleep cannot erase remaining time.
  static const String kFocusAutoResetThresholdMin =
      'focus_auto_reset_threshold_min';
  // Comma-separated, lowercase exe names (e.g. "claude.exe,powershell.exe").
  // Input that lands while one of these owns the foreground window doesn't
  // count as "user is present" for the idle guard above — an AI coding
  // assistant driving its own terminal/desktop app while the user is
  // actually away (@incident 2026-07-24f) generates real OS-level
  // SendInput events that GetLastInputInfo can't tell apart from a human,
  // so foreground-app is the only independent signal available. See
  // FocusIdleGuardService.
  static const String kFocusPresenceExcludedApps =
      'focus_presence_excluded_apps';
  // Daily goal ("오늘 목표"): a target minute count scoped to one specific
  // tag — only focus time tagged with kDailyGoalTag counts toward it (see
  // SessionRepository.tagFocusSecondsSince). Empty tag = no goal set.
  static const String kDailyGoalTag = 'daily_goal_tag';
  static const String kDailyGoalMin = 'daily_goal_min';
  // Weekly counterpart, same tag scope as kDailyGoalTag (e.g. "3D 작업"
  // 하루 3시간 + 일주일 15시간 — both targets tracked together).
  static const String kWeeklyGoalMin = 'weekly_goal_min';
  // JSON array of NoLockSlot — recurring weekly "don't lock during break"
  // windows, by day-of-week + time range. See NoLockScheduleService.
  static const String kNoLockScheduleSlotsJson = 'no_lock_schedule_slots_json';
  // Monotonic-ish local timestamp that marks the last change to the no-lock
  // schedule. Used so sync can tell when the shared schedule really changed.
  static const String kNoLockScheduleUpdatedAt = 'no_lock_schedule_updated_at';
  // Drive-folder sync channel (see IcloudSyncService) — the user requested
  // this as the Mac/Windows offline fallback on 2026-11-15. Explicit opt-out
  // remains persisted per device.
  static const String kIcloudSyncEnabled = 'icloud_sync.enabled';
  // User override for the iCloud Drive root folder, in case auto-detection
  // picks the wrong one or the install is non-standard. Empty = auto-detect.
  static const String kIcloudSyncFolderOverride = 'icloud_sync.folder_override';
  // @deprecated 2026-08-12: this channel-private key used to gate mirroring
  // independently of the Wi-Fi channel's own key ([kSyncLastAppliedRemoteUpdatedAt])
  // — that split was the root cause of a same-Mac-event double-mirror bug
  // (see MacSyncService.claimRemoteUpdate's doc). Both channels now share
  // [kSyncLastAppliedRemoteUpdatedAt] for this gate; kept here (unused) only
  // so any value already persisted on a user's machine doesn't orphan-error,
  // not read or written anywhere anymore.
  static const String kIcloudSyncLastAppliedRemoteUpdatedAt =
      'icloud_sync.lastAppliedRemoteUpdatedAt';
  // "정기 쉬는 시간" — JSON array of ScheduledBreakRule. Independent of the
  // normal focus/break Pomodoro cycle: fires an auto-break at a fixed time
  // of day (optionally repeating every N hours). See ScheduledBreakService.
  static const String kScheduledBreakRulesJson = 'scheduled_break_rules_json';
  // Last-change marker for the rule list above — same updatedAt-gating
  // pattern as kNoLockScheduleUpdatedAt, so a remote device's synced rule
  // set only overwrites the 'remote'-sourced subset when it's actually
  // newer (2026-07-29 user request: schedules should be fully synced).
  static const String kScheduledBreakRulesUpdatedAt =
      'scheduled_break_rules_updated_at';
  // "시간대별 커스텀 집중/휴식 시간" — JSON array of DurationOverrideRule. During
  // an active window, TimerEngine uses that rule's focusMin/breakMin
  // instead of kFocusDurationSec/kBreakDurationSec. See DurationOverrideService.
  static const String kDurationOverrideRulesJson =
      'duration_override_rules_json';
  static const String kPomodoroSchedulesJson = 'pomodoro_schedules_v1_json';
  // 완료한 집중 세션의 누적 횟수(계속 증가만 함, 리셋 없음) — Mac이 이 값을 4로 나눈
  // 나머지로 긴 휴식 타이밍을 판단함(sessionsUntilLongBreak=4). Windows는 긴 휴식
  // 주기 자체를 로컬에서 구현하지 않지만, 이 카운트를 정확히 실어 보내야 Mac이
  // "이번엔 긴 휴식이어야 하는데 짧게 뜬다" 류 불일치를 겪지 않음 (2026-08-03,
  // Mac 쪽 요청 — requests/2026-07-31_completedFocusCount-not-in-windows-snapshot.md).
  static const String kCompletedFocusCount = 'completed_focus_count';
  // "월드 타임" 보정 오프셋(ms) — 로컬 시계가 실제 시각보다 얼마나 빠른/느린지.
  // 마지막으로 성공한 측정값을 영구 저장해서 재시작해도 0으로 리셋되지 않게 함.
  // See WorldClockService.
  static const String kWorldClockOffsetMs = 'world_clock_offset_ms';
  static const String kDurationOverrideRulesUpdatedAt =
      'duration_override_rules_updated_at';
  // "Mac의 시간대별 기본 타이머" (2026-08-05 Mac request,
  // requests/open/2026-08-05_time-of-day-overrides-please-implement-on-windows.md)
  // — raw JSON of Mac's own `settings.timeOverrides` shape
  // (`{updatedAt, slots:[{id,enabled,label,startHour,startMinute,endHour,
  // endMinute,focusMin,breakMin}]}`), stored and echoed back VERBATIM
  // (never reconstructed from Windows' own [DurationOverrideRule] model) so
  // a round-trip never drops Mac-only fields (`enabled`, `label`) — same
  // "store what you received, echo it back as-is" lesson as the lockMode
  // schema-mismatch incident (2026-07-31). See [TimeOverrideService].
  static const String kMacTimeOverridesJson = 'mac_time_overrides_json';
  // "Mac에서 온 잠금 시간대" (approved 2026-08-04, see
  // requests/done/2026-07-31_lockmode-schema-mismatch-fixed-on-mac.md) —
  // raw JSON array of Mac's `settings.lockMode.activeWindows[]`
  // (`[{startMin,endMin,label}]`), echoed back verbatim on every push, same
  // "never invent/lose data" pattern as [kMacTimeOverridesJson]. See
  // [MacLockWindow].
  static const String kMacLockWindowsJson = 'mac_lock_windows_json';
  // "앱 감지 기반 자동 공부 모드" (2026-07-28, 사용자 요청): 공부 태그가 붙은 앱을
  // 연달아(기본 2번, ~6분) 계속 쓰고 있으면 진행 중인 집중 세션을 자동으로 늘려줌
  // (기본 25→50분, 다음 휴식도 5→10분). 짧게 켰다 끄면(연속 조건 미달) 그냥 무시됨.
  // 시간대별 override(예: 밤 10시 이후 25/5 안전장치)가 활성 중이면 이 기능은 아예
  // 관여하지 않음 — 안전장치가 항상 우선. See StudyModeService.
  static const String kStudyModeEnabled = 'study_mode_enabled';
  static const String kStudyModeTag =
      'study_mode_tag'; // default '공부' — legacy, see kStudyModePresetsJson
  static const String kStudyModeExtendedFocusMin =
      'study_mode_extended_focus_min'; // default 50
  static const String kStudyModeExtendedBreakMin =
      'study_mode_extended_break_min'; // default 10
  static const String kStudyModeCommitSamples =
      'study_mode_commit_samples'; // default 2 (~6분, 3분 샘플 주기 기준)
  // "공부모드1 공부모드2 가능하게 해주고 그 안에도 여러 태그 가능하게 해줘" (2026-08-04) —
  // JSON list of StudyModePreset (id/name/tags/enabled), replacing the single
  // kStudyModeTag. See StudyModePresetService — on first read with no
  // presets stored yet, the legacy kStudyModeEnabled/kStudyModeTag pair is
  // migrated into one preset so an existing setup isn't silently dropped.
  static const String kStudyModePresetsJson = 'study_mode_presets_json';
  // 게임 보상 모드 ("살아있는 PC방", 2026-07-28): 오늘/이번 주 목표(kDailyGoalTag /
  // kDailyGoalMin / kWeeklyGoalMin, DailyGoalController)를 달성하면 지정한 게임
  // 앱을 쓸 수 있는 "이용권"(분 단위)을 적립해준다. 실제 차단/해제는 6VPN 쪽
  // GameRewardBridgeService가 담당 — 여기 설정은 적립/사용 규칙만 다룬다. See
  // GameRewardController.
  static const String kGameRewardEnabled = 'game_reward_enabled';
  // 오늘 목표 달성 시 적립되는 분 (하루 1회만 적립).
  static const String kGameRewardDailyMin = 'game_reward_daily_min';
  // 주간 목표 달성 시 추가로 적립되는 보너스 분 (그 주 1회만 적립).
  static const String kGameRewardWeeklyBonusMin =
      'game_reward_weekly_bonus_min';
  // 이월 적립 가능한 최대 보유량(분) — 이 이상은 적립되지 않고 버려짐(클램프).
  static const String kGameRewardMaxBankMin = 'game_reward_max_bank_min';
  // 하루에 실제로 쓸 수 있는 최대 사용량(분) — 보유량이 많아도 이 이상은 그날 못 씀.
  static const String kGameRewardDailyCapMin = 'game_reward_daily_cap_min';
  // 쉼표로 구분된 소문자 exe 이름 목록 (예: "steam.exe,valorant.exe") — 이 앱들이
  // 포그라운드일 때만 보유량이 소모되고 6VPN 쪽에 임시 해제 요청을 보낸다.
  static const String kGameRewardExeList = 'game_reward_exe_list';
  // ---- 지갑 상태 (키 이름은 과거 호환용으로 "Min"이지만 실제로는 초 단위 정수를
  // 저장한다 — 분 단위로만 저장하면 짧은 폴링 주기(수 초)마다 반올림 오차가
  // 누적돼 실제 소모량과 크게 어긋나기 때문. GameRewardController만 다룸) ----
  static const String kGameRewardBankMin = 'game_reward_bank_sec';
  static const String kGameRewardUsedTodayMin = 'game_reward_used_today_sec';
  static const String kGameRewardUsedTodayDate =
      'game_reward_used_today_date'; // yyyy-MM-dd
  static const String kGameRewardEarnedDailyDate =
      'game_reward_earned_daily_date'; // yyyy-MM-dd
  static const String kGameRewardEarnedWeekKey =
      'game_reward_earned_week_key'; // e.g. "2026-W31"

  Future<int> getInt(String key, int fallback) async {
    final String? v = await _repo.getSetting(key);
    if (v == null) return fallback;
    return int.tryParse(v) ?? fallback;
  }

  Future<int> getSaveGraceDurationSec() async {
    return kDefaultSaveGraceDurationSec;
  }

  Future<double> getDouble(String key, double fallback) async {
    final String? v = await _repo.getSetting(key);
    if (v == null) return fallback;
    return double.tryParse(v) ?? fallback;
  }

  Future<bool> getBool(String key, bool fallback) async {
    final String? v = await _repo.getSetting(key);
    if (v == null) return fallback;
    return v == '1' || v == 'true';
  }

  Future<String?> getString(String key, [String? fallback]) async {
    final String? v = await _repo.getSetting(key);
    return v ?? fallback;
  }

  // Consumer settings shared across Windows, macOS, and iOS clients. Credentials, device paths,
  // screen coordinates, and runtime bookkeeping never enter this contract.
  static const Map<String, String> sharedKeys = {
    kFocusDurationSec: 'focus_duration_sec',
    kBreakDurationSec: 'break_duration_sec',
    kWidgetOpacityIdle: 'widget_opacity_idle',
    kWidgetOpacityHover: 'widget_opacity_hover',
    kBreakMusicEnabled: 'break_music_enabled',
    kBreakMusicVolume: 'break_music_volume',
    kBreakMusicSource: 'break_music_source',
    kBreakMusicYoutubePlaylist: 'break_music_youtube_playlist',
    kBreakMusicSpotifyUrl: 'break_music_spotify_url',
    kThemeMode: 'theme_mode',
    kAppLanguage: 'language',
    kAutostartEnabled: 'autostart_enabled',
    kAutoTimerEnabled: 'auto_timer_enabled',
    kAutoTimerThresholdMin: 'auto_timer_threshold_min',
    kBreakPauseEnabled: 'break_pause_enabled',
    kBreakShakePauseEnabled: 'break_shake_pause_enabled',
    kBreakLockComputerEnabled: 'break_lock_computer_enabled',
    kWakeLockEnabled: 'wake_lock_enabled',
    kWakeLockMinutes: 'wake_lock_minutes',
    kWakeLockCutoffEnabled: 'wake_lock_cutoff_enabled',
    kWakeLockCutoffMinute: 'wake_lock_cutoff_minute',
  };
  static const Set<String> sharedBools = {
    kBreakMusicEnabled,
    kAutostartEnabled,
    kAutoTimerEnabled,
    kBreakPauseEnabled,
    kBreakShakePauseEnabled,
    kBreakLockComputerEnabled,
    kWakeLockEnabled,
    kWakeLockCutoffEnabled,
  };
  static const Set<String> sharedNumbers = {
    kFocusDurationSec,
    kBreakDurationSec,
    kWidgetOpacityIdle,
    kWidgetOpacityHover,
    kBreakMusicVolume,
    kWakeLockMinutes,
    kWakeLockCutoffMinute,
    kAutoTimerThresholdMin,
  };

  Future<void> _set(String key, String value) =>
      ModuleUpdateGuard.instance.runGuarded<void>('settings-write', () async {
        if (await _repo.getSetting(key) == value) return;
        await _repo.setSetting(key, value);
        if (sharedKeys.containsKey(key)) {
          final int now =
              DateTime.now().millisecondsSinceEpoch +
              await getInt(kWorldClockOffsetMs, 0);
          await _repo.setSetting('shared_settings_updated_at', '$now');
          await _repo.setSetting(
            _sharedSettingUpdatedAtKey(sharedKeys[key]!),
            '$now',
          );
        }
      });

  static String _sharedSettingUpdatedAtKey(String wireKey) =>
      'shared_setting_updated_at:$wireKey';

  Future<Map<String, Object?>> sharedSettingsSnapshot() async {
    if (await getInt('shared_settings_contract_version', 0) < 4) {
      final int now =
          DateTime.now().millisecondsSinceEpoch +
          await getInt(kWorldClockOffsetMs, 0);
      await _repo.setSetting('shared_settings_updated_at', '$now');
      await _repo.setSetting('shared_settings_contract_version', '4');
    }
    final Map<String, Object?> result = <String, Object?>{
      'contractVersion': 4,
      'updatedAt': await getInt('shared_settings_updated_at', 0),
      'updatedAtByKey': <String, int>{},
    };
    final Map<String, int> updatedAtByKey = <String, int>{};
    for (final entry in sharedKeys.entries) {
      final String? raw = await _repo.getSetting(entry.key);
      if (raw == null) {
        continue;
      }
      final String stampKey = _sharedSettingUpdatedAtKey(entry.value);
      int fieldStamp = await getInt(stampKey, 0);
      if (fieldStamp == 0) {
        // One-time compatibility migration: before contract v3, only the
        // whole-settings timestamp existed. Seed existing values with that
        // timestamp so a delayed v2 snapshot cannot roll them back.
        fieldStamp = await getInt('shared_settings_updated_at', 0);
        if (fieldStamp > 0) await _repo.setSetting(stampKey, '$fieldStamp');
      }
      updatedAtByKey[entry.value] = fieldStamp;
      result[entry.value] = sharedBools.contains(entry.key)
          ? (raw == '1' || raw == 'true')
          : sharedNumbers.contains(entry.key)
          ? num.tryParse(raw)
          : raw;
    }
    result['updatedAtByKey'] = updatedAtByKey;
    return result;
  }

  Future<bool> applySharedSettings(
    Object? raw, {
    bool preferIncomingOnAccountRestore = false,
  }) => ModuleUpdateGuard.instance.runGuarded<bool>(
    'settings-sync-write',
    () => _applySharedSettings(
      raw,
      preferIncomingOnAccountRestore: preferIncomingOnAccountRestore,
    ),
  );

  Future<bool> _applySharedSettings(
    Object? raw, {
    required bool preferIncomingOnAccountRestore,
  }) async {
    if (raw is! Map) return false;
    final int localBundleStamp = await getInt('shared_settings_updated_at', 0);
    final Map<String, int> localFieldStamps = <String, int>{};
    for (final String wireKey in sharedKeys.values) {
      final int localStamp = await getInt(
        _sharedSettingUpdatedAtKey(wireKey),
        0,
      );
      if (localStamp > 0) localFieldStamps[wireKey] = localStamp;
    }
    final Map<String, String> localValues = <String, String>{};
    for (final String key in sharedKeys.keys) {
      final String? value = await _repo.getSetting(key);
      if (value != null) localValues[key] = value;
    }
    final Map<String, int> acceptedStamps = newerSharedSettingStamps(
      rawSnapshot: raw,
      sharedKeys: sharedKeys.values,
      localUpdatedAtByKey: localFieldStamps,
      localValuesByKey: <String, String>{
        for (final entry in sharedKeys.entries)
          if (localValues.containsKey(entry.key))
            entry.value: localValues[entry.key]!,
      },
      localBundleUpdatedAt: localBundleStamp,
      preferIncomingOnAccountRestore: preferIncomingOnAccountRestore,
    );
    final Map<String, int> validAcceptedStamps = <String, int>{};
    for (final entry in sharedKeys.entries) {
      final int? fieldStamp = acceptedStamps[entry.value];
      final Object? value = raw[entry.value];
      if (fieldStamp == null || !_isValidSharedValue(entry.key, value)) {
        continue;
      }
      validAcceptedStamps[entry.value] = fieldStamp;
    }
    final int conflictDetectedAt =
        DateTime.now().millisecondsSinceEpoch +
        await getInt(kWorldClockOffsetMs, 0);
    final List<Map<String, Object?>> conflicts = sharedSettingConflicts(
      rawSnapshot: raw,
      sharedKeys: sharedKeys.values,
      acceptedStamps: validAcceptedStamps,
      localValuesByKey: <String, String>{
        for (final entry in sharedKeys.entries)
          if (localValues.containsKey(entry.key))
            entry.value: localValues[entry.key]!,
      },
      localUpdatedAtByKey: localFieldStamps,
      localBundleUpdatedAt: localBundleStamp,
      detectedAt: conflictDetectedAt,
      preferIncomingOnAccountRestore: preferIncomingOnAccountRestore,
      validIncomingKeys: <String>{
        for (final entry in sharedKeys.entries)
          if (_isValidSharedValue(entry.key, raw[entry.value])) entry.value,
      },
    );
    await _retainSharedSettingConflicts(conflicts);
    if (validAcceptedStamps.isEmpty) return false;

    bool changed = false;
    int latestProcessedFieldStamp = localBundleStamp;
    bool processedField = false;
    for (final entry in sharedKeys.entries) {
      final Object? value = raw[entry.value];
      final int incomingFieldStamp = validAcceptedStamps[entry.value] ?? 0;
      if (incomingFieldStamp == 0) continue;
      final Object remoteValue = value!;
      final String fieldStampKey = _sharedSettingUpdatedAtKey(entry.value);
      final String text = remoteValue is bool
          ? (remoteValue ? '1' : '0')
          : '$remoteValue';
      final int stampToStore;
      if (preferIncomingOnAccountRestore) {
        final int now =
            DateTime.now().millisecondsSinceEpoch +
            await getInt(kWorldClockOffsetMs, 0);
        final int previousStamp =
            localFieldStamps[entry.value] ?? localBundleStamp;
        stampToStore = <int>[
          incomingFieldStamp,
          now,
          previousStamp + 1,
        ].reduce((int a, int b) => a > b ? a : b);
      } else {
        stampToStore = incomingFieldStamp;
      }
      if (await _repo.getSetting(entry.key) != text) {
        await _repo.setSetting(entry.key, text);
        changed = true;
      }
      await _repo.setSetting(fieldStampKey, '$stampToStore');
      processedField = true;
      if (stampToStore > latestProcessedFieldStamp) {
        latestProcessedFieldStamp = stampToStore;
      }
    }
    if (processedField) {
      await _repo.setSetting(
        'shared_settings_updated_at',
        '$latestProcessedFieldStamp',
      );
    }
    if (preferIncomingOnAccountRestore && processedField) {
      AppLogger.instance.info(
        'settings_sync: restored ${validAcceptedStamps.length} shared preference field(s) from authenticated account snapshot',
      );
    }
    return changed;
  }

  bool _isValidSharedValue(String key, Object? value) {
    if (value == null) return false;
    if (sharedBools.contains(key)) return value is bool;
    if (key == kWakeLockCutoffMinute) {
      return value is num &&
          value.isFinite &&
          value % 1 == 0 &&
          value >= 0 &&
          value <= 1439;
    }
    if (sharedNumbers.contains(key)) return value is num;
    return value is String;
  }

  Future<void> _retainSharedSettingConflicts(
    List<Map<String, Object?>> conflicts,
  ) async {
    if (conflicts.isEmpty) return;
    final List<Map<String, Object?>> history =
        await getSharedSettingConflictHistory();
    for (final Map<String, Object?> conflict in conflicts) {
      final bool alreadyRecorded = history.any(
        (Map<String, Object?> item) =>
            item['key'] == conflict['key'] &&
            item['localUpdatedAt'] == conflict['localUpdatedAt'] &&
            item['incomingUpdatedAt'] == conflict['incomingUpdatedAt'],
      );
      if (!alreadyRecorded) history.add(conflict);
    }
    if (history.length > 100) {
      history.removeRange(0, history.length - 100);
    }
    await _repo.setSetting(kSharedSettingsConflictsV1, jsonEncode(history));
    AppLogger.instance.warn(
      'settings_sync: retained ${conflicts.length} conflicting shared setting value(s) locally',
    );
  }

  /// Locally retained settings that differed from a newer incoming value.
  /// This excludes credentials and other device-local settings by design.
  Future<List<Map<String, Object?>>> getSharedSettingConflictHistory() async {
    final String? raw = await _repo.getSetting(kSharedSettingsConflictsV1);
    if (raw == null || raw.isEmpty) return <Map<String, Object?>>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return <Map<String, Object?>>[];
      return decoded
          .whereType<Map>()
          .map((Map item) => item.cast<String, Object?>())
          .toList();
    } on FormatException {
      return <Map<String, Object?>>[];
    }
  }

  Future<void> setInt(String key, int value) => _set(key, '$value');
  Future<void> setDouble(String key, double value) => _set(key, '$value');
  Future<void> setBool(String key, bool value) => _set(key, value ? '1' : '0');
  Future<void> setString(String key, String value) => _set(key, value);
}
