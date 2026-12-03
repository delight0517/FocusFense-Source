import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'anomaly_guard_service.dart';
import 'app_logger.dart';
import 'human_input_presence_service.dart';
import 'keyboard_lock_policy.dart';
import 'mouse_overlay_policy.dart';
import 'settings_service.dart';

// Shared with the system-thread mouse hook. The callback may only touch this
// compile-time address and plain native memory; it must not read Dart state.
const int _kMouseBlockDataAddr = 0x00004B0000010000;

int _lowLevelMouseBlockProc(int nCode, int wParam, int lParam) {
  if (nCode >= 0) {
    final Pointer<MSLLHOOKSTRUCT> info = Pointer<MSLLHOOKSTRUCT>.fromAddress(
      lParam,
    );
    // Apply the same boundary to physical and injected events. Pointer
    // movement remains available; clicks and other actions pass only inside
    // the active compact timer window during strict lock.
    final Pointer<Int32> data = Pointer<Int32>.fromAddress(
      _kMouseBlockDataAddr,
    );
    final int mouseMode = data[0];
    final int x = info.ref.pt.x;
    final int y = info.ref.pt.y;
    if (shouldPassLockedMouseMessage(
      message: wParam,
      x: x,
      y: y,
      left: mouseMode == 0 ? null : data[1],
      top: mouseMode == 0 ? null : data[2],
      right: mouseMode == 0 ? null : data[3],
      bottom: mouseMode == 0 ? null : data[4],
    )) {
      return 0;
    }
    return 1;
  }
  return 0;
}

int _lowLevelKeyboardProc(int nCode, int wParam, int lParam) {
  // The lock allows only Enter and Escape. Apply the same allowlist to
  // physical and injected key events; `nCode < 0` must pass through untouched
  // per the WH_KEYBOARD_LL contract.
  if (nCode >= 0) {
    final Pointer<KBDLLHOOKSTRUCT> info = Pointer<KBDLLHOOKSTRUCT>.fromAddress(
      lParam,
    );
    if (!shouldPassLockedKeyboardKey(info.ref.vkCode)) return 1;
  }
  return 0;
}

/// System-wide keyboard block for "실제 잠금" break mode. Only Enter/Escape
/// key events and mouse actions within the compact Pomodoro window pass.
///
/// Implemented as `WH_KEYBOARD_LL` and `WH_MOUSE_LL` hooks (the same mechanism kiosk-mode
/// apps use) rather than the real Windows lock screen, because the real
/// lock screen hides the app entirely (see LockScreenService's doc comment
/// — that's exactly why it's disabled elsewhere in this app).
///
/// The lock remains active while allowing Enter/Escape, pointer movement,
/// and clicks within the compact timer. Other keyboard and mouse actions are
/// blocked. The only paths
/// that clear the HUMAN block are:
/// 1. The break's own natural end ([TimerEngine._onPhaseComplete]).
/// 2. A failsafe timer that force-uninstalls after the break's planned
///    duration + margin, independent of any other app logic — covers a
///    bug where the normal end-of-break path never runs.
/// 3. The app's top-level uncaught-error handler (`main.dart`) — covers a
///    crash anywhere else in the app mid-break.
/// 4. 35 Closer Timer emergency desktop access from BreakView
///    detection; it releases the hook and minimizes the red window.
/// 5. Ctrl+Alt+Delete — a hardware-level sequence no software hook can
///    ever intercept, by Windows design. If everything above somehow
///    failed, the user can still use the installed companion to end the process, and
///    Windows auto-removes a process's hooks the moment it exits. This
///    isn't a feature of this app — it's a guarantee already built into
///    Windows itself, and is the reason a true, no-manual-escape lock like
///    this can never actually strand the computer.
/// Per-PC, local-calendar-day allowance for the short save-unlock window.
/// This record is stored only in this installation's local settings database.
class SaveGraceDailyQuota {
  const SaveGraceDailyQuota({required this.dateKey, required this.usedCount});

  static const int dailyLimit = 3;

  final String dateKey;
  final int usedCount;

  int get remaining => dailyLimit - usedCount;

  static String dateKeyFor(DateTime now) =>
      '${now.year.toString().padLeft(4, '0')}-'
      '${now.month.toString().padLeft(2, '0')}-'
      '${now.day.toString().padLeft(2, '0')}';

  factory SaveGraceDailyQuota.empty(DateTime now) =>
      SaveGraceDailyQuota(dateKey: dateKeyFor(now), usedCount: 0);

  factory SaveGraceDailyQuota.fromJson(Object? value) {
    if (value is! Map || value['date'] is! String || value['count'] is! int) {
      throw const FormatException('Invalid local save-grace quota.');
    }
    final String date = value['date'] as String;
    final int count = value['count'] as int;
    final DateTime? parsedDate = DateTime.tryParse(date);
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date) ||
        parsedDate == null ||
        dateKeyFor(parsedDate) != date ||
        count < 0 ||
        count > dailyLimit) {
      throw const FormatException('Invalid local save-grace quota.');
    }
    return SaveGraceDailyQuota(dateKey: date, usedCount: count);
  }

  SaveGraceDailyQuota forLocalDay(DateTime now) {
    final String today = dateKeyFor(now);
    return dateKey == today ? this : SaveGraceDailyQuota.empty(now);
  }

  SaveGraceDailyQuota consume(DateTime now) {
    final SaveGraceDailyQuota today = forLocalDay(now);
    if (today.remaining <= 0) {
      throw StateError('daily_save_grace_limit_reached');
    }
    return SaveGraceDailyQuota(
      dateKey: today.dateKey,
      usedCount: today.usedCount + 1,
    );
  }

  Map<String, Object> toJson() => <String, Object>{
    'date': dateKey,
    'count': usedCount,
  };
}

class KeyboardBlockService {
  KeyboardBlockService._();
  static final KeyboardBlockService instance = KeyboardBlockService._();

  int _hHook = 0;
  int _hMouseHook = 0;
  NativeCallable<HOOKPROC>? _callable;
  NativeCallable<HOOKPROC>? _mouseCallable;
  bool _mouseBlockPageReserved = false;
  bool _mouseOverlayInputEnabled = false;
  Map<String, int>? _lastMouseOverlayBounds;
  DateTime? _lastMouseOverlayBoundsAt;
  String? _lastMouseOverlayBoundsError;
  Timer? _mouseBoundsTimer;
  Timer? _failsafeTimer;
  Timer? _graceReinstallTimer;
  bool _saveGraceActive = false;
  DateTime? _saveGraceUntil;
  bool _saveGraceUsageLoaded = false;
  SaveGraceDailyQuota? _saveGraceDailyQuota;
  bool _saveGraceRestorePending = false;
  Duration? _restoredGraceMaxDuration;
  String? _lastSaveGraceFailure;
  bool _emergencyDesktopAccess = false;
  String? _expectedEmergencyProcessName;
  bool _aiWorkDesktopAccess = false;

  bool get isInstalled => areKeyboardLockHooksComplete(
    keyboardHookHandle: _hHook,
    mouseHookHandle: _hMouseHook,
  );
  bool designPreviewActive = false;

  Map<String, Object?> get mouseOverlayStatus => <String, Object?>{
    'hookInstalled': _hMouseHook != 0,
    'passThroughEnabled': _mouseOverlayInputEnabled,
    'bounds': _lastMouseOverlayBounds,
    'boundsUpdatedAt': _lastMouseOverlayBoundsAt?.toIso8601String(),
    'lastBoundsError': _lastMouseOverlayBoundsError,
    'compactOverlay': _compactMouseOverlay,
    'desktopMouseAllowedForAiWork': _aiWorkDesktopAccess,
  };

  /// Whether this PC has a local save-grace use remaining for today.
  bool get saveGraceAvailable {
    if (!_saveGraceUsageLoaded || _saveGraceActive) return false;
    return saveGraceDailyRemaining > 0;
  }

  int get saveGraceDailyRemaining {
    final SaveGraceDailyQuota? quota = _saveGraceDailyQuota;
    if (quota == null) return 0;
    return quota.forLocalDay(DateTime.now()).remaining;
  }

  String? get lastSaveGraceFailure => _lastSaveGraceFailure;

  bool get saveGraceUsageLoaded => _saveGraceUsageLoaded;

  Future<void> loadSaveGraceUsage() async {
    if (_saveGraceUsageLoaded) return;
    try {
      final SettingsService settings = SettingsService.instance;
      final String? raw = await settings.getString(
        SettingsService.kSaveGraceDailyUsageV1,
      );
      if (raw != null) {
        final Object? decoded = jsonDecode(raw);
        final SaveGraceDailyQuota quota = SaveGraceDailyQuota.fromJson(decoded);
        _saveGraceDailyQuota = quota.forLocalDay(DateTime.now());
      } else {
        // One-time conservative migration: a legacy use today consumes one
        // local slot; the former server quota is never consulted.
        final int legacyUsedAt = await settings.getInt(
          SettingsService.kSaveGraceLastUsedAtMs,
          0,
        );
        final DateTime now = DateTime.now();
        final DateTime? legacyDate = legacyUsedAt > 0
            ? DateTime.fromMillisecondsSinceEpoch(legacyUsedAt)
            : null;
        _saveGraceDailyQuota = SaveGraceDailyQuota(
          dateKey: SaveGraceDailyQuota.dateKeyFor(now),
          usedCount:
              legacyDate != null &&
                  SaveGraceDailyQuota.dateKeyFor(legacyDate) ==
                      SaveGraceDailyQuota.dateKeyFor(now)
              ? 1
              : 0,
        );
        await _persistSaveGraceQuota(_saveGraceDailyQuota!);
      }
      await _loadPersistedSaveGraceLease(settings);
      _saveGraceUsageLoaded = true;
    } catch (error) {
      // Fail closed: a corrupt/unreadable local quota must not grant uses.
      AppLogger.instance.warn(
        'keyboard_block: could not load save-grace quota: $error',
      );
    }
  }

  Future<void> _persistSaveGraceQuota(SaveGraceDailyQuota quota) =>
      SettingsService.instance.setString(
        SettingsService.kSaveGraceDailyUsageV1,
        jsonEncode(quota.toJson()),
      );

  static const Duration _kSaveGraceDuration = Duration(minutes: 2);
  static const int _kSaveGraceLeaseVersion = 1;

  Future<void> _loadPersistedSaveGraceLease(SettingsService settings) async {
    final String? raw = await settings.getString(
      SettingsService.kSaveGraceActiveLeaseV1,
    );
    if (raw == null || raw.isEmpty) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map ||
          decoded['version'] != _kSaveGraceLeaseVersion ||
          decoded['untilMs'] is! int ||
          decoded['reinstallMaxDurationSec'] is! int) {
        throw const FormatException('Invalid persisted save-grace lease.');
      }
      final int untilMs = decoded['untilMs'] as int;
      final int maxDurationSec = decoded['reinstallMaxDurationSec'] as int;
      final int remainingMs = untilMs - DateTime.now().millisecondsSinceEpoch;
      if (remainingMs <= 0 ||
          remainingMs > _kSaveGraceDuration.inMilliseconds ||
          maxDurationSec <= 0 ||
          maxDurationSec > _kAbsoluteMaxLockDuration.inSeconds) {
        await _clearPersistedSaveGraceLease(settings);
        return;
      }
      _saveGraceActive = true;
      _saveGraceUntil = DateTime.fromMillisecondsSinceEpoch(untilMs);
      _restoredGraceMaxDuration = Duration(seconds: maxDurationSec);
      _saveGraceRestorePending = true;
      AppLogger.instance.info(
        'keyboard_block: restored save-grace lease with '
        '${(remainingMs / 1000).ceil()}s remaining after app restart',
      );
    } catch (error) {
      // A malformed lease must never create an unlock window.
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _restoredGraceMaxDuration = null;
      _saveGraceRestorePending = false;
      await _clearPersistedSaveGraceLease(settings);
      AppLogger.instance.warn(
        'keyboard_block: invalid save-grace lease cleared: $error',
      );
    }
  }

  Future<void> _persistSaveGraceLease({
    required DateTime until,
    required Duration reinstallMaxDuration,
  }) {
    final int requestedSeconds = reinstallMaxDuration.inSeconds;
    final int maxDurationSec = requestedSeconds < 1
        ? 1
        : requestedSeconds > _kAbsoluteMaxLockDuration.inSeconds
        ? _kAbsoluteMaxLockDuration.inSeconds
        : requestedSeconds;
    return SettingsService.instance.setString(
      SettingsService.kSaveGraceActiveLeaseV1,
      jsonEncode(<String, Object>{
        'version': _kSaveGraceLeaseVersion,
        'untilMs': until.millisecondsSinceEpoch,
        'reinstallMaxDurationSec': maxDurationSec,
      }),
    );
  }

  Future<void> _clearPersistedSaveGraceLease([SettingsService? settings]) =>
      (settings ?? SettingsService.instance).setString(
        SettingsService.kSaveGraceActiveLeaseV1,
        '',
      );

  /// Resume a previously granted save window after app restart. The absolute
  /// expiry remains authoritative, so restarting never resets it to two minutes.
  Future<bool> resumeRestoredSaveGrace({
    required Future<bool> Function()? shouldReinstall,
    required void Function()? onGraceStarted,
    required void Function()? onGraceEnded,
  }) async {
    if (!_saveGraceRestorePending ||
        !_saveGraceActive ||
        _saveGraceUntil == null ||
        _restoredGraceMaxDuration == null) {
      return false;
    }
    final Duration remaining = _saveGraceUntil!.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      final Duration maxDuration = _restoredGraceMaxDuration!;
      _saveGraceRestorePending = false;
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _restoredGraceMaxDuration = null;
      await _clearPersistedSaveGraceLease();
      bool proceed = true;
      try {
        proceed = shouldReinstall == null || await shouldReinstall();
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: expired restored save-grace lock recheck failed: $error',
        );
        proceed = false;
      }
      if (proceed) install(maxDuration: maxDuration);
      onGraceEnded?.call();
      return false;
    }
    final Duration maxDuration = _restoredGraceMaxDuration!;
    _saveGraceRestorePending = false;
    onGraceStarted?.call();
    _scheduleSaveGraceReinstall(
      delay: remaining,
      reinstallMaxDuration: maxDuration,
      shouldReinstall: shouldReinstall,
      onGraceEnded: onGraceEnded,
    );
    return true;
  }

  void _scheduleSaveGraceReinstall({
    required Duration delay,
    required Duration reinstallMaxDuration,
    required Future<bool> Function()? shouldReinstall,
    required void Function()? onGraceEnded,
  }) {
    _graceReinstallTimer?.cancel();
    _graceReinstallTimer = Timer(delay, () async {
      bool proceed = true;
      try {
        proceed = shouldReinstall == null || await shouldReinstall();
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: save-grace lock recheck failed: $error',
        );
        proceed = false;
      }
      try {
        await _clearPersistedSaveGraceLease();
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: could not clear expired save-grace lease: $error',
        );
      }
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _restoredGraceMaxDuration = null;
      _saveGraceRestorePending = false;
      if (!proceed) {
        AppLogger.instance.info(
          'keyboard_block: save grace ended but an exemption applies now '
          '(e.g. still on a call) — staying unlocked',
        );
        onGraceEnded?.call();
        return;
      }
      AppLogger.instance.info('keyboard_block: save grace ended — re-locking');
      install(maxDuration: reinstallMaxDuration);
      onGraceEnded?.call();
    });
  }

  bool get isSaveGraceActive => _saveGraceActive;
  int get saveGraceRemainingSeconds {
    if (!_saveGraceActive || _saveGraceUntil == null) return 0;
    final int milliseconds = _saveGraceUntil!
        .difference(DateTime.now())
        .inMilliseconds;
    return milliseconds <= 0 ? 0 : (milliseconds + 999) ~/ 1000;
  }

  bool get isEmergencyDesktopAccessActive => _emergencyDesktopAccess;
  bool get isAiWorkDesktopAccessActive => _aiWorkDesktopAccess;
  String? get expectedEmergencyProcessName => _expectedEmergencyProcessName;

  /// Keep the strict lock installed while an authorized AI task uses the
  /// compact timer handoff. Mouse clicks remain confined to the timer and
  /// only Enter/Escape pass the keyboard hook.
  void allowAiWorkDesktopAccess() {
    if (!isInstalled) return;
    _aiWorkDesktopAccess = true;
    _mouseOverlayInputEnabled = true;
    _mouseBoundsTimer?.cancel();
    _mouseBoundsTimer = null;
    _refreshMouseOverlayBounds();
    _mouseBoundsTimer ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _refreshMouseOverlayBounds(),
    );
    AppLogger.instance.info(
      'keyboard_block: AI compact-timer handoff enabled; mouse remains timer-confined and only Enter/Escape keys pass',
    );
  }

  void cancelAiWorkDesktopAccess() {
    _aiWorkDesktopAccess = false;
  }

  /// Called after the red break window is shown and focused. Only mouse
  /// events whose screen coordinates are inside this app's overlay may reach
  /// it (including the 35 Closer Timer action). Every other mouse event,
  /// physical or injected, is swallowed.
  bool _compactMouseOverlay = false;

  void allowMouseInsideOverlay({bool compact = false}) {
    _compactMouseOverlay = compact;
    if (_hMouseHook == 0 || !_mouseBlockPageReserved) return;
    _mouseOverlayInputEnabled = true;
    _refreshMouseOverlayBounds();
    _mouseBoundsTimer ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _refreshMouseOverlayBounds(),
    );
  }

  /// When the overlay is hidden for AI desktop work, no mouse input is
  /// allowed through.
  void blockMouseOutsideOverlay() {
    _mouseOverlayInputEnabled = false;
    _writeMouseOverlayBounds(null);
    _recordMouseBounds(null, error: 'overlay_pass_through_disabled');
  }

  void _refreshMouseOverlayBounds() {
    if (!_mouseOverlayInputEnabled || !_mouseBlockPageReserved) return;
    try {
      if (_compactMouseOverlay) {
        final title = 'Vintage Pomodoro'.toNativeUtf16();
        final bounds = calloc<RECT>();
        final processId = calloc<Uint32>();
        try {
          final window = FindWindow(nullptr, title);
          if (window != 0 &&
              GetWindowThreadProcessId(window, processId) != 0 &&
              processId.value == GetCurrentProcessId() &&
              IsWindowVisible(window) != 0 &&
              IsIconic(window) == 0 &&
              GetWindowRect(window, bounds) != 0) {
            _writeMouseOverlayBounds(bounds.ref);
          } else {
            _writeMouseOverlayBounds(null);
            _recordMouseBounds(null, error: 'compact_overlay_not_visible');
          }
        } finally {
          calloc.free(title);
          calloc.free(bounds);
          calloc.free(processId);
        }
        return;
      }
      // Do not derive this from GetForegroundWindow(): Windows may change
      // foreground ownership while the break overlay is still visible (for
      // example, during companion-app activation). Clearing the rectangle in
      // that case swallowed every physical click, including the emergency
      // controls. Break mode covers the complete virtual desktop, so use the
      // same desktop coordinate space as MSLLHOOKSTRUCT.pt instead.
      const int smXVirtualScreen = 76;
      const int smYVirtualScreen = 77;
      const int smCxVirtualScreen = 78;
      const int smCyVirtualScreen = 79;
      final int left = GetSystemMetrics(smXVirtualScreen);
      final int top = GetSystemMetrics(smYVirtualScreen);
      final int width = GetSystemMetrics(smCxVirtualScreen);
      final int height = GetSystemMetrics(smCyVirtualScreen);
      if (width <= 0 || height <= 0) {
        _writeMouseOverlayBounds(null);
        _recordMouseBounds(null, error: 'virtual_screen_bounds_unavailable');
        AppLogger.instance.warn(
          'keyboard_block: virtual desktop bounds unavailable; keeping physical mouse blocked',
        );
        return;
      }
      final Pointer<RECT> bounds = calloc<RECT>();
      try {
        bounds.ref
          ..left = left
          ..top = top
          ..right = left + width
          ..bottom = top + height;
        _writeMouseOverlayBounds(bounds.ref);
        _recordMouseBounds(<String, int>{
          'left': bounds.ref.left,
          'top': bounds.ref.top,
          'right': bounds.ref.right,
          'bottom': bounds.ref.bottom,
        });
      } finally {
        calloc.free(bounds);
      }
    } catch (error) {
      _writeMouseOverlayBounds(null);
      _recordMouseBounds(null, error: '$error');
      AppLogger.instance.warn(
        'keyboard_block: could not refresh mouse pass-through bounds: $error',
      );
    }
  }

  void _recordMouseBounds(Map<String, int>? bounds, {String? error}) {
    _lastMouseOverlayBounds = bounds;
    _lastMouseOverlayBoundsAt = DateTime.now();
    _lastMouseOverlayBoundsError = error;
  }

  void _writeMouseOverlayBounds(RECT? bounds) {
    if (!_mouseBlockPageReserved) return;
    final Pointer<Int32> data = Pointer<Int32>.fromAddress(
      _kMouseBlockDataAddr,
    );
    if (bounds == null) {
      data[0] = 0;
      data[1] = 0;
      data[2] = 0;
      data[3] = 0;
      data[4] = 0;
      return;
    }
    data[1] = bounds.left;
    data[2] = bounds.top;
    data[3] = bounds.right;
    data[4] = bounds.bottom;
    data[0] = 1;
  }

  /// Keep the desktop reachable only while the expected app owns foreground.
  /// A periodic lock check or save-grace callback must not reinstall the hook
  /// during this deliberate handoff.
  void allowEmergencyDesktopAccess({required String expectedProcessName}) {
    _emergencyDesktopAccess = true;
    _expectedEmergencyProcessName = expectedProcessName.toLowerCase();
    HumanInputPresenceService.instance.suspendForEmergencyDesktop();
    _saveGraceActive = false;
    _saveGraceUntil = null;
    _graceReinstallTimer?.cancel();
    _graceReinstallTimer = null;
    uninstall();
  }

  /// End the emergency desktop exception as soon as the expected app loses
  /// foreground. The caller re-evaluates lock policy and restores the break.
  void resumeAfterEmergencyDesktopWork() {
    if (!_emergencyDesktopAccess) return;
    _emergencyDesktopAccess = false;
    _expectedEmergencyProcessName = null;
    HumanInputPresenceService.instance.resumeAfterEmergencyDesktop();
    AppLogger.instance.info(
      'keyboard_block: emergency desktop access ended after companion-app input',
    );
  }

  void resetSaveGraceForNewBreak() {
    HumanInputPresenceService.instance.resumeAfterEmergencyDesktop();
    _emergencyDesktopAccess = false;
    _expectedEmergencyProcessName = null;
    _saveGraceActive = false;
    _saveGraceUntil = null;
    _aiWorkDesktopAccess = false;
    _graceReinstallTimer?.cancel();
    _graceReinstallTimer = null;
  }

  /// Two-minute window where the keyboard block lifts
  /// so the user can save unsaved work in whatever else was open before
  /// the lock re-engages automatically — for the case where a break (or a
  /// crash/restart mid-break) caught them with unsaved changes elsewhere.
  /// Can be used twice per local calendar day on this PC, including across
  /// breaks and app restarts. Persistence completes before the keyboard is
  /// unblocked; no server/account quota is consulted.
  ///
  /// [shouldReinstall] is re-checked right before the grace period actually
  /// re-locks — @incident 2026-08-04 ("디스코드로 통화 중인데 잠금이 됨"): the
  /// initial break-start correctly skipped locking because a call-exempt
  /// app was running (see [TimerEngine.shouldStrictLockNow], which already
  /// covers this via [CallExemptionService]), but the save-grace reinstall
  /// timer lived entirely inside this exemption-unaware service and just
  /// blindly re-locked when the grace period ended — even though the same
  /// call was still ongoing. Every OTHER re-lock path (break start,
  /// `resumeBreak`) already goes through that same exemption check; this
  /// was the one path that didn't. Defaults to always-reinstall (old
  /// behavior) if the caller doesn't pass one, so this stays optional.
  /// @incident 2026-08-06 ("4분만 저장을 눌러도 아무런 일이 일어나지 않아"):
  /// this used to only lift the keyboard hook. That's real and correct, but
  /// the fullscreen red [BreakView] window itself is a normal always-on-top
  /// window, not something the keyboard hook has any control over — it kept
  /// covering the whole screen and staying focused/topmost the entire time,
  /// so there was nothing for the user to actually click into. Pressing the
  /// button silently unblocked typing into a screen the user could never
  /// reach, which reads as "nothing happened" — because from the user's
  /// side, nothing visible did. [onGraceStarted]/[onGraceEnded] let the
  /// caller (BreakView) get the window out of the way for the grace window
  /// and bring it back when the keyboard actually re-locks — see
  /// break_view.dart's use of these.
  Future<bool> startSaveGrace({
    required Duration reinstallMaxDuration,
    Future<bool> Function()? shouldReinstall,
    void Function()? onGraceStarted,
    void Function()? onGraceEnded,
  }) {
    _lastSaveGraceFailure = null;
    if (!saveGraceAvailable) {
      AppLogger.instance.info(
        'keyboard_block: save grace unavailable — '
        'localLoaded=$_saveGraceUsageLoaded '
        'remaining=$saveGraceDailyRemaining active=$_saveGraceActive',
      );
      return Future<bool>.value(false);
    }
    final SaveGraceDailyQuota? previousQuota = _saveGraceDailyQuota;
    final SaveGraceDailyQuota nextQuota;
    try {
      nextQuota = (previousQuota ?? SaveGraceDailyQuota.empty(DateTime.now()))
          .consume(DateTime.now());
    } on StateError {
      return Future<bool>.value(false);
    }
    _saveGraceDailyQuota = nextQuota;
    _saveGraceActive = true;
    return _startSaveGraceAfterPersist(
      nextQuota: nextQuota,
      previousQuota: previousQuota,
      reinstallMaxDuration: reinstallMaxDuration,
      shouldReinstall: shouldReinstall,
      onGraceStarted: onGraceStarted,
      onGraceEnded: onGraceEnded,
    );
  }

  Future<bool> _startSaveGraceAfterPersist({
    required SaveGraceDailyQuota nextQuota,
    required SaveGraceDailyQuota? previousQuota,
    required Duration reinstallMaxDuration,
    required Future<bool> Function()? shouldReinstall,
    required void Function()? onGraceStarted,
    required void Function()? onGraceEnded,
  }) async {
    const Duration graceDuration = _kSaveGraceDuration;
    final DateTime graceUntil = DateTime.now().add(graceDuration);
    try {
      await _persistSaveGraceQuota(nextQuota);
      await _persistSaveGraceLease(
        until: graceUntil,
        reinstallMaxDuration: reinstallMaxDuration,
      );
    } catch (error) {
      _saveGraceDailyQuota =
          previousQuota ?? SaveGraceDailyQuota.empty(DateTime.now());
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _saveGraceRestorePending = false;
      _restoredGraceMaxDuration = null;
      try {
        await _clearPersistedSaveGraceLease();
      } catch (_) {}
      try {
        await _persistSaveGraceQuota(_saveGraceDailyQuota!);
      } catch (rollbackError) {
        AppLogger.instance.warn(
          'keyboard_block: could not roll back save-grace quota after lease persistence failed: $rollbackError',
        );
      }
      AppLogger.instance.error(
        'keyboard_block: could not persist save-grace quota/lease; leaving lock active: $error',
      );
      return false;
    }
    AppLogger.instance.info(
      'keyboard_block: save grace started (${graceDuration.inSeconds}s) — unblocking keyboard to save work',
    );
    _saveGraceUntil = graceUntil;
    _restoredGraceMaxDuration = reinstallMaxDuration;
    _saveGraceRestorePending = false;
    if (!uninstall()) {
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _restoredGraceMaxDuration = null;
      _saveGraceRestorePending = false;
      try {
        await _clearPersistedSaveGraceLease();
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: could not clear save-grace lease after native unlock failed: $error',
        );
      }
      _saveGraceDailyQuota =
          previousQuota ?? SaveGraceDailyQuota.empty(DateTime.now());
      try {
        await _persistSaveGraceQuota(_saveGraceDailyQuota!);
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: could not roll back save-grace usage after native unlock failed: $error',
        );
      }
      AppLogger.instance.warn(
        'keyboard_block: save grace not started because a native input hook remained installed',
      );
      return false;
    }
    onGraceStarted?.call();
    _scheduleSaveGraceReinstall(
      delay: graceDuration,
      reinstallMaxDuration: reinstallMaxDuration,
      shouldReinstall: shouldReinstall,
      onGraceEnded: onGraceEnded,
    );
    return true;
  }

  // Independent second layer against a "말도 안되는 차단" duration
  // (2026-07-28 user report) — TimerEngine already sanitizes every break's
  // duration before it ever reaches here, but this hook is the ACTUAL
  // thing that blocks the keyboard, so it never trusts a caller-supplied
  // duration unconditionally either: no matter what maxDuration a future
  // call site passes (a bug there, a caller this file doesn't know about
  // yet), the keyboard can never stay blocked longer than this.
  static const Duration _kAbsoluteMaxLockDuration = Duration(hours: 9);

  /// Installs the hook (or extends the existing one's failsafe deadline if
  /// already installed) for at most [maxDuration] — always self-removes
  /// after that, regardless of whether [uninstall] is ever called.
  bool install({required Duration maxDuration}) {
    if (designPreviewActive) return false;
    if (_emergencyDesktopAccess) return false;
    if (_saveGraceActive) {
      final DateTime? until = _saveGraceUntil;
      if (until != null && until.isAfter(DateTime.now())) {
        AppLogger.instance.info(
          'keyboard_block: lock install deferred until the active save-grace lease expires',
        );
        return false;
      }
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _saveGraceRestorePending = false;
      _restoredGraceMaxDuration = null;
      _graceReinstallTimer?.cancel();
      _graceReinstallTimer = null;
      unawaited(_clearPersistedSaveGraceLease());
    }
    AppLogger.instance.info(
      'keyboard_block: install() called, current _hHook=$_hHook',
    );
    Duration effectiveMaxDuration = maxDuration;
    if (maxDuration > _kAbsoluteMaxLockDuration || maxDuration.isNegative) {
      AppLogger.instance.error(
        'keyboard_block: requested failsafe ${maxDuration.inSeconds}s is outside the sane range — '
        'clamping to ${_kAbsoluteMaxLockDuration.inSeconds}s regardless of caller.',
      );
      effectiveMaxDuration = _kAbsoluteMaxLockDuration;
    }
    _failsafeTimer?.cancel();
    _failsafeTimer = Timer(effectiveMaxDuration, () {
      AppLogger.instance.warn(
        'keyboard_block: failsafe timeout reached — force-uninstalling',
      );
      uninstall();
    });

    if (areKeyboardLockHooksComplete(
      keyboardHookHandle: _hHook,
      mouseHookHandle: _hMouseHook,
    )) {
      AppLogger.instance.info(
        'keyboard_block: both hooks already installed (_hHook=$_hHook, _hMouseHook=$_hMouseHook) — failsafe extended only',
      );
      return true; // already installed, just extended the failsafe above
    }
    if (_hHook != 0 || _hMouseHook != 0) {
      // Recover cleanly from any partial state left by an earlier failed
      // installation before attempting the two-hook transaction again.
      if (!uninstall()) {
        AppLogger.instance.error(
          'keyboard_block: partial hook cleanup failed; refusing duplicate hook install',
        );
        _failsafeTimer?.cancel();
        _failsafeTimer = null;
        return false;
      }
      _failsafeTimer = Timer(effectiveMaxDuration, () {
        AppLogger.instance.warn(
          'keyboard_block: failsafe timeout reached — force-uninstalling',
        );
        uninstall();
      });
    }

    // Count only real hook-install attempts. The timer refreshes this method
    // once per second while a lock is active; an already-installed hook is a
    // normal renewal and must not trigger an anomaly on every refresh.
    AnomalyGuardService.instance.checkRate(
      'keyboard_lock_install',
      maxCalls: 8,
      window: const Duration(minutes: 5),
      description: '키보드 잠금(실제 잠금) 설치',
    );

    try {
      // @incident 2026-08-24 — ROOT CAUSE of the repeating hard crash that
      // killed the whole app (and with it the break) every time a strict-lock
      // break started. Windows Event Log showed 12 crashes in 24h, all with
      // the identical signature (`vintage_pomodoro.exe` / `flutter_windows.dll`,
      // exception `0xc0000409`, fault offset `0xf539d9`), and every one landed
      // within seconds of this install() — e.g. `keyboard_block: install()
      // called` logged 0s before the crash, `strict_lock: ... locking for this
      // break` 1s before.
      //
      // This used to be `NativeCallable.isolateLocal`, whose documented
      // contract is: "The returned function address can only be invoked on the
      // mutator (main) thread of the current isolate. It will ABORT THE PROCESS
      // if invoked on any other thread." That deliberate abort is exactly
      // `0xc0000409` (STATUS_STACK_BUFFER_OVERRUN, how `__fastfail` surfaces).
      // A `WH_KEYBOARD_LL` proc is invoked by Windows off its own message
      // pump, which in a Flutter Windows app is NOT the thread the Dart
      // mutator runs on — so the very first real keystroke after installing
      // the hook killed the process, by design, every time.
      //
      // So this was never a Flutter engine bug to be fixed by upgrading (the
      // upgrade was considered and rejected for this reason) — it was an FFI
      // API-contract violation. `isolateGroupBound` is the constructor whose
      // contract is "can be invoked from any thread" while still supporting a
      // synchronous return value, which a hook proc requires (`.listener`
      // only supports void returns, so it cannot be used here).
      //
      // NOTE the same violation still exists, dormant, in
      // [HumanInputPresenceService] — its hook is disabled in main.dart for
      // this identical crash signature, and its doc comment blames the engine.
      // If that feature is ever revived, it needs this same change; do not
      // just re-enable install() there.
      //
      // `exceptionalReturn: 0` is deliberately the FAIL-OPEN direction: if the
      // callback ever throws, the keystroke is allowed through rather than
      // swallowed, so a bug here can never strand the user with a keyboard
      // that won't type. Combined with the failsafe timer above, a failure
      // degrades to "the lock didn't lock", never to "the machine is stuck".
      final Pointer<NativeType> mousePage = VirtualAlloc(
        Pointer<Void>.fromAddress(_kMouseBlockDataAddr),
        0x10000,
        MEM_COMMIT | MEM_RESERVE,
        PAGE_READWRITE,
      );
      if (mousePage.address != _kMouseBlockDataAddr) {
        if (mousePage.address != 0) VirtualFree(mousePage, 0, MEM_RELEASE);
        AppLogger.instance.warn(
          'keyboard_block: could not reserve mouse state page at fixed address — lock not installed (GetLastError=${GetLastError()})',
        );
        _failsafeTimer?.cancel();
        _failsafeTimer = null;
        return false;
      }
      _mouseBlockPageReserved = true;
      _writeMouseOverlayBounds(null);
      final NativeCallable<HOOKPROC> mouseCallable =
          NativeCallable<HOOKPROC>.isolateGroupBound(
            _lowLevelMouseBlockProc,
            exceptionalReturn: 0,
          );
      final int hMod = GetModuleHandle(nullptr);
      final int mouseHook = SetWindowsHookEx(
        WH_MOUSE_LL,
        mouseCallable.nativeFunction,
        hMod,
        0,
      );
      if (mouseHook == 0) {
        AppLogger.instance.warn(
          'keyboard_block: mouse SetWindowsHookEx failed (GetLastError=${GetLastError()})',
        );
        mouseCallable.close();
        _releaseMouseHookState();
        _failsafeTimer?.cancel();
        _failsafeTimer = null;
        return false;
      }
      _mouseCallable = mouseCallable;
      _hMouseHook = mouseHook;

      final NativeCallable<HOOKPROC> callable =
          NativeCallable<HOOKPROC>.isolateGroupBound(
            _lowLevelKeyboardProc,
            exceptionalReturn: 0,
          );
      final int hook = SetWindowsHookEx(
        WH_KEYBOARD_LL,
        callable.nativeFunction,
        hMod,
        0,
      );
      if (hook == 0) {
        AppLogger.instance.warn(
          'keyboard_block: keyboard SetWindowsHookEx failed (GetLastError=${GetLastError()})',
        );
        callable.close();
        _releaseMouseHookState();
        _failsafeTimer?.cancel();
        _failsafeTimer = null;
        return false;
      }
      _callable = callable;
      _hHook = hook;
      allowMouseInsideOverlay();
      AppLogger.instance.info(
        'keyboard_block: keyboard and mouse installed (max ${effectiveMaxDuration.inSeconds}s failsafe)',
      );
      return isInstalled;
    } catch (e) {
      AppLogger.instance.warn('keyboard_block: install failed: $e');
      _releaseMouseHookState();
      if (_hHook != 0) {
        try {
          UnhookWindowsHookEx(_hHook);
        } catch (_) {}
      }
      _hHook = 0;
      _callable?.close();
      _callable = null;
      _failsafeTimer?.cancel();
      _failsafeTimer = null;
      return false;
    }
  }

  /// Keys whose "released" event this hook can swallow, leaving the rest of
  /// Windows convinced they are still held down. Modifiers plus Space —
  /// Space is included because Photoshop treats held-Space as the hand/pan
  /// tool, which is what a stuck Space actually looks like to the user.
  static const List<int> _kStickyKeys = <int>[
    VK_SHIFT,
    VK_LSHIFT,
    VK_RSHIFT,
    VK_CONTROL,
    VK_LCONTROL,
    VK_RCONTROL,
    VK_MENU,
    VK_LMENU,
    VK_RMENU,
    VK_LWIN,
    VK_RWIN,
    VK_SPACE,
  ];

  /// Synthesizes a key-up for every modifier/Space key Windows still believes
  /// is held, clearing state this hook may have stranded.
  ///
  /// @incident 2026-08-24 ("가끔 포토샵의 단축키 및 키보드가 먹통이 되거든 그래서
  /// 포토샵 재시작을 할 때가 있어"): [_lowLevelKeyboardProc] blocks every
  /// key except Enter/Escape, including WM_KEYUP for modifiers —
  /// it filters on the virtual-key allowlist, never on the message type. So if a
  /// break began (or this hook was torn down) while a key was physically held,
  /// the matching release never reached any other application, and every app
  /// went on believing that key was still down. Photoshop leans on held
  /// modifiers for tool modes (Space = pan, Alt = eyedropper, Ctrl = move), so
  /// a stranded key there reads exactly as "shortcuts and the keyboard stopped
  /// working", curable only by restarting the app — which is the reported
  /// symptom. The 12 same-day crashes (see install()) made this far more
  /// likely, since a process death mid-break strands whatever was held with no
  /// chance to clean up.
  ///
  /// The synthetic key-up is also checked by the Enter/Escape allowlist and
  /// will be blocked while strict lock remains installed. Releasing a key the user genuinely is holding is harmless — they are
  /// physically still holding it, so the next repeat re-presses it.
  static void releaseStuckModifiers({required String reason}) {
    final List<int> stuck = <int>[];
    for (final int vk in _kStickyKeys) {
      // High-order bit set => key is currently down as far as Windows knows.
      if (GetAsyncKeyState(vk) & 0x8000 != 0) stuck.add(vk);
    }
    if (stuck.isEmpty) return;

    final Pointer<INPUT> inputs = calloc<INPUT>(stuck.length);
    try {
      for (int i = 0; i < stuck.length; i++) {
        final INPUT input = inputs[i];
        input.type = INPUT_KEYBOARD;
        input.ki.wVk = stuck[i];
        input.ki.dwFlags = KEYEVENTF_KEYUP;
      }
      SendInput(stuck.length, inputs, sizeOf<INPUT>());
      AppLogger.instance.info(
        'keyboard_block: released ${stuck.length} stuck key(s) $stuck ($reason) — '
        'prevents the held-key-during-lock case that leaves Photoshop etc. unresponsive',
      );
    } catch (e) {
      AppLogger.instance.warn(
        'keyboard_block: releaseStuckModifiers failed: $e',
      );
    } finally {
      calloc.free(inputs);
    }
  }

  /// [forBreakEnd] additionally cancels any pending save-grace
  /// re-install timer — used when the break itself is ending (natural end,
  /// skip, pause, crash handler), so a grace window started right before
  /// the break ended doesn't reach back in and re-lock a screen that isn't
  /// showing a break anymore. Internal calls (the grace timer calling back
  /// into [install]) don't set this.
  bool uninstall({bool forBreakEnd = false}) {
    if (forBreakEnd) {
      unawaited(
        SettingsService.instance.setInt(
          SettingsService.kTemporaryInputReleaseUntilMs,
          0,
        ),
      );
      _emergencyDesktopAccess = false;
      _expectedEmergencyProcessName = null;
      _aiWorkDesktopAccess = false;
      HumanInputPresenceService.instance.resumeAfterEmergencyDesktop();
      _saveGraceActive = false;
      _saveGraceUntil = null;
      _restoredGraceMaxDuration = null;
      _saveGraceRestorePending = false;
      unawaited(_clearPersistedSaveGraceLease());
      _graceReinstallTimer?.cancel();
      _graceReinstallTimer = null;
    }
    if (!_releaseMouseHookState()) return false;
    if (_hHook == 0) {
      _failsafeTimer?.cancel();
      _failsafeTimer = null;
      AppLogger.instance.info(
        'keyboard_block: uninstall() called but _hHook already 0 (no-op)',
      );
      return _hMouseHook == 0;
    }
    try {
      final int removed = UnhookWindowsHookEx(_hHook);
      if (removed == 0) {
        AppLogger.instance.warn(
          'keyboard_block: UnhookWindowsHookEx returned false; lock remains installed',
        );
        return false;
      }
      AppLogger.instance.info('keyboard_block: keyboard hook uninstalled');
    } catch (e) {
      AppLogger.instance.warn('keyboard_block: uninstall failed: $e');
      return false;
    }
    _hHook = 0;
    _callable?.close();
    _callable = null;
    _failsafeTimer?.cancel();
    _failsafeTimer = null;
    // Must run AFTER the hook is gone, or the synthetic key-ups would be
    // handed to our own proc while it is still blocking. See
    // releaseStuckModifiers' incident note.
    releaseStuckModifiers(reason: 'lock released');
    return _hMouseHook == 0;
  }

  bool _releaseMouseHookState() {
    _mouseBoundsTimer?.cancel();
    _mouseBoundsTimer = null;
    if (_hMouseHook != 0) {
      try {
        if (UnhookWindowsHookEx(_hMouseHook) == 0) {
          AppLogger.instance.warn(
            'keyboard_block: mouse UnhookWindowsHookEx returned false; mouse lock remains installed',
          );
          return false;
        }
      } catch (error) {
        AppLogger.instance.warn(
          'keyboard_block: mouse hook uninstall failed: $error',
        );
        return false;
      }
      _hMouseHook = 0;
    }
    _mouseCallable?.close();
    _mouseCallable = null;
    _mouseOverlayInputEnabled = false;
    _writeMouseOverlayBounds(null);
    _recordMouseBounds(null, error: 'mouse_hook_uninstalled');
    if (_mouseBlockPageReserved) {
      VirtualFree(
        Pointer<Void>.fromAddress(_kMouseBlockDataAddr),
        0,
        MEM_RELEASE,
      );
      _mouseBlockPageReserved = false;
    }
    return true;
  }
}
