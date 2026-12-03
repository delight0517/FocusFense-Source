import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'screens/break_view.dart';
import 'screens/break_compact_view.dart';
import 'screens/main_view.dart';
import 'screens/widget_view.dart';
import 'services/app_logger.dart';
import 'services/app_settings_controller.dart';
import 'services/call_exemption_service.dart';
import 'services/class_lock_preparation_service.dart';
import 'services/keyboard_block_service.dart';
import 'services/lock_exception_api_server.dart';
import 'services/pomodoro_game_rest_bridge.dart';
import 'services/pre_break_warning_service.dart';
import 'services/lock_exception_service.dart';
import 'services/presentation_module_service.dart';
import 'services/scheduled_lock_controller.dart';
import 'services/window_behavior_policy_module.dart';
import 'services/module_update_guard.dart';
import 'services/timer_engine.dart';
import 'services/window_mode_controller.dart';
import 'services/windows_watchdog_service.dart';
import 'theme/vintage_theme.dart';
import 'developer_hot_reload_profile.dart';

/// App-wide navigator key — lets code outside the widget tree (the tray
/// menu handler in main.dart, which has no BuildContext of its own) show
/// dialogs, e.g. EmergencyUnlockService's confirm flow.
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

/// Root widget: single MaterialApp whose `home` swaps between the three
/// visual modes based on [windowModeProvider], and reacts to
/// [timerEngineProvider] phase transitions to drive the window itself
/// (see WindowModeController) — e.g. focus-done triggers break-fullscreen.
class AppRoot extends ConsumerStatefulWidget {
  const AppRoot({super.key});

  @override
  ConsumerState<AppRoot> createState() => _AppRootState();
}

class _AppRootState extends ConsumerState<AppRoot> {
  TimerPhase? _lastPhase;
  bool _lastIndependentStrictLockActive = false;

  @override
  void initState() {
    super.initState();
    ref
        .read(timerEngineProvider.notifier)
        .setTemporaryReleaseFinishedHandler(
          _restoreWindowAfterTemporaryRelease,
        );
    ref.read(scheduledLockProvider.notifier).onChanged = _scheduledLockChanged;
    _syncIndependentStrictLockRecovery();
    PresentationModuleService.instance.addListener(_presentationChanged);
    WindowBehaviorPolicyModule.instance.addListener(_presentationChanged);
    if (!DeveloperHotReloadProfile.enabled) {
      unawaited(PresentationModuleService.instance.initialize());
      unawaited(WindowBehaviorPolicyModule.instance.initialize());
    }
  }

  void _presentationChanged() {
    if (mounted) setState(() {});
  }

  void _scheduledLockChanged() {
    if (mounted) setState(() {});
    _syncIndependentStrictLockRecovery();
  }

  void _syncIndependentStrictLockRecovery() {
    final ScheduledLockState lock = ref.read(scheduledLockProvider);
    final bool enforced = lock.isEnforced;
    if (_lastIndependentStrictLockActive == enforced) return;
    _lastIndependentStrictLockActive = enforced;
    unawaited(
      WindowsWatchdogService.instance.setIndependentStrictLockActive(enforced),
    );
  }

  Future<void> _restoreWindowAfterTemporaryRelease() async {
    if (!mounted) return;
    final TimerState current = ref.read(timerEngineProvider);
    if (current.phase != TimerPhase.breakRunning ||
        current.isPaused ||
        current.remainingSec <= 0) {
      return;
    }
    final WindowModeController windowMode = ref.read(
      windowModeProvider.notifier,
    );
    if (KeyboardBlockService.instance.isInstalled) {
      await windowMode.applyBreakMode();
    } else {
      await windowMode.applyBreakCompactMode();
    }
  }

  @override
  void dispose() {
    ref
        .read(timerEngineProvider.notifier)
        .setTemporaryReleaseFinishedHandler(null);
    ref.read(scheduledLockProvider.notifier).onChanged = null;
    PresentationModuleService.instance.removeListener(_presentationChanged);
    WindowBehaviorPolicyModule.instance.removeListener(_presentationChanged);
    // The singleton owns the watcher for the lifetime of the process. Removing
    // this UI listener permits a root remount without disposing live services.
    super.dispose();
  }

  Future<bool> _isBreakExempt() async =>
      await LockExceptionService.instance.isSuspendedNow() ||
      await ClassLockPreparationService.isSuspendedNow() ||
      await CallExemptionService.instance.isInCallNow();

  Future<void> _refreshRestBeforeBreak() async {
    if (DeveloperHotReloadProfile.enabled) return;
    // Read the still-foreground game/site before a fullscreen overlay can
    // replace it. Otherwise the next poll sees Pomodoro, loses the activity,
    // and the very lock being exempted prevents detection from recovering.
    await PomodoroGameRestBridge.instance.refresh();
  }

  bool _isDesktopAccessOverrideActive() =>
      KeyboardBlockService.instance.isSaveGraceActive ||
      KeyboardBlockService.instance.isEmergencyDesktopAccessActive ||
      KeyboardBlockService.instance.isAiWorkDesktopAccessActive;

  @override
  Widget build(BuildContext context) {
    final AppSettingsState appSettings = ref.watch(appSettingsProvider);
    final WindowMode mode = ref.watch(windowModeProvider);
    final bool designPreview = ref.watch(breakDesignPreviewProvider);
    final ScheduledLockState scheduledLock = ref.watch(scheduledLockProvider);
    final TimerState timer = ref.watch(timerEngineProvider);
    if (!DeveloperHotReloadProfile.enabled) {
      LockExceptionApiServer.instance.updateTimerHeartbeat(
        phase: timer.phase.name,
        remainingSec: timer.remainingSec,
        isPaused: timer.isPaused,
        windowMode: mode.name,
      );
    }
    final bool activeBreakLock =
        timer.phase == TimerPhase.breakRunning &&
        !timer.isPaused &&
        !timer.isBreakExpired &&
        !timer.silentBreak &&
        (timer.strictLockEnforced ||
            KeyboardBlockService.instance.isInstalled);
    if ((scheduledLock.isEnforced || activeBreakLock) &&
        !_isDesktopAccessOverrideActive() &&
        mode != WindowMode.breakFullscreen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ScheduledLockState current = ref.read(scheduledLockProvider);
        final TimerState currentTimer = ref.read(timerEngineProvider);
        final bool shouldLock =
            current.isEnforced ||
            (currentTimer.phase == TimerPhase.breakRunning &&
                !currentTimer.isPaused &&
                !currentTimer.isBreakExpired &&
                !currentTimer.silentBreak &&
                (currentTimer.strictLockEnforced ||
                    KeyboardBlockService.instance.isInstalled));
        if (mounted && shouldLock && !_isDesktopAccessOverrideActive()) {
          unawaited(ref.read(windowModeProvider.notifier).applyBreakMode());
        }
      });
    }

    ref.listen<ScheduledLockState>(scheduledLockProvider, (
      ScheduledLockState? previous,
      ScheduledLockState next,
    ) {
      if (!mounted) return;
      final WindowModeController wm = ref.read(windowModeProvider.notifier);
      if (next.isActive && next.temporaryRelease) {
        if (previous?.temporaryRelease != true) {
          unawaited(wm.applyBreakCompactMode());
        }
      } else if (next.isActive &&
          (previous?.isActive != true || previous?.temporaryRelease == true)) {
        unawaited(wm.applyBreakMode());
      } else if (previous?.isActive == true && !next.isActive) {
        final TimerState current = ref.read(timerEngineProvider);
        if (current.phase == TimerPhase.breakRunning &&
            !current.isPaused &&
            current.remainingSec > 0) {
          final TimerEngine engine = ref.read(timerEngineProvider.notifier);
          unawaited(() async {
            if (!await engine.shouldStrictLockNow()) return;
            final TimerState latest = ref.read(timerEngineProvider);
            if (latest.phase != TimerPhase.breakRunning ||
                latest.isPaused ||
                latest.remainingSec <= 0) {
              return;
            }
            KeyboardBlockService.instance.install(
              maxDuration: Duration(seconds: latest.remainingSec),
            );
          }());
        }
        if (current.phase == TimerPhase.breakRunning &&
            !current.isPaused &&
            current.remainingSec > 0 &&
            KeyboardBlockService.instance.isInstalled) {
          unawaited(wm.applyBreakMode());
        } else if (current.phase == TimerPhase.breakRunning &&
            !current.isPaused &&
            current.remainingSec > 0) {
          unawaited(wm.applyBreakCompactMode());
        } else {
          unawaited(wm.applyWidgetMode());
        }
      }
    });

    ref.listen<TimerState>(timerEngineProvider, (
      TimerState? prev,
      TimerState next,
    ) {
      final bool restActive =
          !DeveloperHotReloadProfile.enabled &&
          PomodoroGameRestBridge.instance.restInProgress;
      if (!DeveloperHotReloadProfile.enabled) {
        unawaited(
          PreBreakWarningService.instance.observe(next, restActive: restActive),
        );
      }
      final ScheduledLockState activeScheduledLock = ref.read(
        scheduledLockProvider,
      );
      if (activeScheduledLock.isActive) {
        _lastPhase = next.phase;
        return;
      }
      final TimerPhase? previousPhase = _lastPhase;
      final bool phaseChanged = previousPhase != next.phase;
      final bool breakExpired = next.isBreakExpired;
      // The phase can stay breakRunning during async session persistence even
      // after the countdown reaches zero. Handle that boundary independently
      // of phase changes so the lock cannot remain on screen at 00:00.
      if (!phaseChanged && !breakExpired) return;
      _lastPhase = next.phase;
      final WindowModeController wm = ref.read(windowModeProvider.notifier);
      if (breakExpired) {
        if (!DeveloperHotReloadProfile.enabled) {
          KeyboardBlockService.instance.uninstall(forBreakEnd: true);
          LockExceptionApiServer.instance.setMediaLockActive(false);
        }
        AppLogger.instance.warn(
          'break_view: countdown reached 00:00 — releasing lock and hiding overlay immediately',
        );
        wm.applyWidgetMode();
        return;
      }
      if (next.phase == TimerPhase.breakRunning) {
        ref.read(breakDesignPreviewProvider.notifier).state = false;
        wm.isDesignPreview = false;
        // "학원/공부 스케줄엔 빨간 잠금 화면 없이 조용히" (2026-08-05) — a silent
        // break still runs its timer/stats/music exactly like any other
        // break, it just never takes over the screen. See
        // ScheduledBreakRule.silentBreak's doc.
        //
        // @incident 2026-08-18 ("디코 통화 중인데 왜 잠겼어"): CallExemptionService
        // already exists specifically for "in a call right now" (see its own
        // 2026-08-03/2026-08-03b incident docs) and correctly suppresses the
        // real OS lock screen / strict keyboard lock — but THIS fullscreen
        // break takeover never checked it at all, so a call-exempt break
        // still covered the whole screen (including any screen-share/call
        // window) even though the "real" lock was correctly skipped. From
        // the user's perspective that's indistinguishable from being locked.
        // Treat an exempt break the same as a silent break: keep the timer
        // running normally, just don't take over the screen.
        if (next.silentBreak) {
          if (!DeveloperHotReloadProfile.enabled) {
            LockExceptionApiServer.instance.setMediaLockActive(false);
          }
          // already silent, nothing to check
        } else {
          _refreshRestBeforeBreak().then((_) async {
            // Re-check we're still in the same break before acting — the
            // async gap could have let the break end/skip already.
            if (!mounted) return;
            if (ref.read(timerEngineProvider).phase != TimerPhase.breakRunning)
              return;
            final inCall = DeveloperHotReloadProfile.enabled
                ? false
                : await _isBreakExempt();
            final engine = ref.read(timerEngineProvider.notifier);
            final session = next.currentSessionId;
            final restExempt =
                !DeveloperHotReloadProfile.enabled &&
                await engine.allowsSelectedRestActivity();
            final current = ref.read(timerEngineProvider);
            if (!mounted ||
                current.currentSessionId != session ||
                current.phase != TimerPhase.breakRunning ||
                current.isBreakExpired ||
                current.isPaused)
              return;
            if (restExempt) {
              if (!DeveloperHotReloadProfile.enabled) {
                LockExceptionApiServer.instance.setMediaLockActive(false);
              }
              await wm.applyBreakCompactMode();
              AppLogger.instance.info(
                'break_view: FocusFense rest activity active; compact timer without fullscreen lock',
              );
            } else if (!inCall) {
              if (!DeveloperHotReloadProfile.enabled) {
                LockExceptionApiServer.instance.setMediaLockActive(true);
              }
              await wm.applyBreakMode();
            } else {
              if (!DeveloperHotReloadProfile.enabled) {
                LockExceptionApiServer.instance.setMediaLockActive(false);
              }
              AppLogger.instance.info(
                'break_view: call-exempt app active -> skipping fullscreen break takeover (timer still running)',
              );
            }
          });
        }
      } else if (next.phase == TimerPhase.focusRunning) {
        if (!DeveloperHotReloadProfile.enabled) {
          LockExceptionApiServer.instance.setMediaLockActive(false);
        }
        if (!DeveloperHotReloadProfile.enabled &&
            previousPhase == TimerPhase.breakRunning) {
          KeyboardBlockService.instance.uninstall(forBreakEnd: true);
        }
        // Any transition INTO focusRunning (idle -> focus via the Start
        // button, or break -> focus at break's end/skip) immediately
        // collapses the window back to the small corner widget — the
        // user shouldn't have to manually close/minimize the main window
        // after pressing Start.
        wm.applyWidgetMode();
      } else if (next.phase == TimerPhase.idle &&
          (previousPhase == TimerPhase.breakRunning ||
              ref.read(windowModeProvider) == WindowMode.breakFullscreen)) {
        if (!DeveloperHotReloadProfile.enabled) {
          LockExceptionApiServer.instance.setMediaLockActive(false);
          KeyboardBlockService.instance.uninstall(forBreakEnd: true);
        }
        // A break can drop straight to idle WITHOUT ever passing through
        // focusRunning — TimerEngine's safety-net abort paths
        // (_emergencyEndInsaneBreak for a corrupted/oversized duration,
        // _forceEndBreakDueToLockDisabled for the lock kill switch) both do
        // exactly this. Without this branch the fullscreen break screen
        // stayed stuck showing a break that TimerEngine itself had already
        // ended — found by live-testing the duration sanity guard
        // (2026-07-28, "5시간 쉬는 시간" safety audit).
        wm.applyWidgetMode();
      }
    });

    final bool staleBreakUi =
        (mode == WindowMode.breakFullscreen ||
            mode == WindowMode.breakCompact) &&
        !designPreview &&
        !scheduledLock.isActive &&
        (timer.phase != TimerPhase.breakRunning || timer.remainingSec <= 0);
    if (staleBreakUi) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!DeveloperHotReloadProfile.enabled) {
          KeyboardBlockService.instance.uninstall(forBreakEnd: true);
          LockExceptionApiServer.instance.setMediaLockActive(false);
        }
        AppLogger.instance.warn(
          'app_root: stale break overlay prevented at 00:00 / non-break phase; collapsing to widget mode',
        );
        unawaited(ref.read(windowModeProvider.notifier).applyWidgetMode());
      });
    }

    return MaterialApp(
      navigatorKey: appNavigatorKey,
      navigatorObservers: [ModuleUpdateGuard.instance],
      debugShowCheckedModeBanner: false,
      title: DeveloperHotReloadProfile.enabled
          ? DeveloperHotReloadProfile.windowTitle
          : 'FocusFence',
      theme: VintageTheme.light,
      darkTheme: VintageTheme.dark,
      themeMode: appSettings.themeMode,
      builder: (BuildContext context, Widget? child) {
        return ColoredBox(
          color: Colors.transparent,
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(
                MediaQuery.textScalerOf(context).scale(1) *
                    PresentationModuleService.instance.pack.textScale,
              ),
            ),
            child: child ?? const SizedBox.shrink(),
          ),
        );
      },
      home: staleBreakUi
          ? const WidgetView()
          : switch (mode) {
              WindowMode.widget => const WidgetView(),
              WindowMode.breakCompact => const BreakCompactView(),
              WindowMode.breakFullscreen => BreakView(
                key: ValueKey(designPreview),
                designPreview: designPreview,
              ),
              WindowMode.main => const MainView(),
            },
    );
  }
}
