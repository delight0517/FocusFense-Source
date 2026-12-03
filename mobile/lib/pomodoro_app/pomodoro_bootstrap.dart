import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../router/app_router.dart';
import '../services/bedtime_slowdown_policy.dart';
import 'screens/break_view.dart';
import 'screens/main_view.dart';
import 'services/app_logger.dart';
import 'services/app_settings_controller.dart';
import 'services/auto_timer_service.dart';
import 'services/cloud_account_service.dart';
import 'services/database_service.dart';
import 'services/focus_idle_guard_service.dart';
import 'services/human_input_presence_service.dart';
import 'services/keyboard_block_service.dart';
import 'services/lock_exception_api_server.dart';
import 'services/mac_sync_service.dart';
import 'services/notification_service.dart';
import 'services/scheduled_break_service.dart';
import 'services/scheduled_lock_controller.dart';
import 'services/session_duration_controller.dart';
import 'services/timer_engine.dart';
import 'services/wake_lock_service.dart';
import 'services/window_mode_controller.dart';
import 'services/world_clock_service.dart';
import 'theme/vintage_theme.dart';

class _EmbeddedTimerEngineRef implements TimerEngineRef {
  _EmbeddedTimerEngineRef(this.container);
  final ProviderContainer container;

  @override
  TimerState currentState() => container.read(timerEngineProvider);

  @override
  TimerPhase currentPhase() => currentState().phase;

  @override
  SessionDurations currentDurations() =>
      container.read(sessionDurationsProvider);

  @override
  Future<void> startFocus({DateTime? startedAt}) => container
      .read(timerEngineProvider.notifier)
      .startFocus(startedAt: startedAt);

  @override
  Future<void> startFocusRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  }) => container
      .read(timerEngineProvider.notifier)
      .startFocusFromRemote(
        startedAt: startedAt,
        durationSecOverride: durationSecOverride,
      );

  @override
  Future<void> stopToIdle({
    bool suppressAutoStart = false,
    String stopReason = 'user',
    bool recordAsManualStop = true,
  }) => container
      .read(timerEngineProvider.notifier)
      .stopToIdle(
        suppressAutoStart: suppressAutoStart,
        stopReason: stopReason,
        recordAsManualStop: recordAsManualStop,
      );

  @override
  void suppressAutoStartUntilExplicitStart() => container
      .read(timerEngineProvider.notifier)
      .suppressAutoStartUntilExplicitStart();

  @override
  Future<void> startBreakRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  }) => container
      .read(timerEngineProvider.notifier)
      .startBreakFromRemote(
        startedAt: startedAt,
        durationSecOverride: durationSecOverride,
      );

  @override
  Future<int> effectiveFocusDurationSec() =>
      container.read(timerEngineProvider.notifier).effectiveFocusDurationSec();

  @override
  Future<int> effectiveBreakDurationSec() =>
      container.read(timerEngineProvider.notifier).effectiveBreakDurationSec();

  @override
  Future<void> pauseRemote() =>
      container.read(timerEngineProvider.notifier).pauseFromPeer();

  @override
  Future<void> resumeRemote() =>
      container.read(timerEngineProvider.notifier).resumeFromPeer();

  @override
  void markSessionAsShared() =>
      container.read(timerEngineProvider.notifier).markSessionAsShared();

  @override
  Future<void> alignRemoteStart(DateTime startedAt, {int? durationSec}) =>
      container
          .read(timerEngineProvider.notifier)
          .alignRunningSessionStart(startedAt, durationSec: durationSec);
}

class PomodoroBootstrap {
  PomodoroBootstrap._();

  static const MethodChannel _miniChannel = MethodChannel(
    'focus_fense/pomodoro_mini_overlay',
  );
  static const FlutterSecureStorage _secure = FlutterSecureStorage();
  static const String _ffTokenKey = 'focus_fense_brainwire_jwt_v1';
  static const String _ffAccountKey = 'focus_fense_brainwire_account_v1';

  static bool _preInitialized = false;
  static bool _initialized = false;
  static final ValueNotifier<bool> readyNotifier = ValueNotifier<bool>(false);

  static bool get isDbReady => readyNotifier.value;

  /// Must run before runApp on Windows so timerEngineProvider and port 8790
  /// are ready before the first frame paints (avoids widget-tree swaps / AXTree corruption).
  static Future<void> preInitDbAndApi() async {
    if (_preInitialized || !Platform.isWindows) return;
    _preInitialized = true;
    try {
      await DatabaseService.instance.init();
      // Restore an in-flight 2-minute save window before any startup path can reinstall a break hook.
      await KeyboardBlockService.instance.loadSaveGraceUsage();
      await LockExceptionApiServer.instance.start();
      readyNotifier.value = true;
    } catch (e) {
      AppLogger.instance.warn('pomodoro_bootstrap: preInit failed: $e');
    }
  }

  static Future<void> initialize(ProviderContainer container) async {
    if (_initialized || !Platform.isWindows) return;
    _initialized = true;

    try {
      await preInitDbAndApi();
      await container
          .read(scheduledBreakRulesProvider.notifier)
          .ensureNightlySafeModeRule();
      await container
          .read(scheduledLockProvider.notifier)
          .restoreFromSettings();
      final KeyboardBlockService keyboardBlock = KeyboardBlockService.instance;
      final bool resumedSaveGrace = await keyboardBlock.resumeRestoredSaveGrace(
        shouldReinstall: () async {
          final lock = container.read(scheduledLockProvider);
          if (lock.isEnforced) {
            await container.read(scheduledLockProvider.notifier).reconcileNow();
            return container.read(scheduledLockProvider).isEnforced;
          }
          return container
              .read(timerEngineProvider.notifier)
              .shouldStrictLockNow();
        },
        onGraceStarted: () => unawaited(
          container.read(windowModeProvider.notifier).applyBreakCompactMode(),
        ),
        onGraceEnded: () {
          final lock = container.read(scheduledLockProvider);
          final timer = container.read(timerEngineProvider);
          final controller = container.read(windowModeProvider.notifier);
          if (keyboardBlock.isInstalled || lock.isEnforced) {
            unawaited(controller.applyBreakMode());
          } else if (timer.phase == TimerPhase.breakRunning &&
              !timer.isPaused &&
              timer.remainingSec > 0) {
            unawaited(controller.applyBreakCompactMode());
          }
        },
      );
      if (resumedSaveGrace) {
        AppLogger.instance.info(
          'pomodoro_bootstrap: resumed persisted save-grace countdown',
        );
      }
      await BedtimeSlowdownService.instance.evaluateNow(
        scheduledLock: container.read(scheduledLockProvider),
      );
      unawaited(WorldClockService.instance.start());
      try {
        await NotificationService.instance.init();
      } catch (e) {
        AppLogger.instance.warn(
          'pomodoro_bootstrap: notification init skipped: $e',
        );
      }
      try {
        HumanInputPresenceService.instance.install();
      } catch (e) {
        AppLogger.instance.warn(
          'pomodoro_bootstrap: input presence skipped: $e',
        );
      }

      WakeLockService.instance.start(
        ensureOwnedLock: () => container
            .read(timerEngineProvider.notifier)
            .ensureWakeOwnedStrictLock(WakeLockService.label),
        begin: (int seconds) async {
          final engine = container.read(timerEngineProvider.notifier);
          await engine.startScheduledBreak(
            seconds,
            label: WakeLockService.label,
            strictLock: true,
          );
          return container.read(timerEngineProvider).blockReasonLabel ==
              WakeLockService.label;
        },
        stop: () => container
            .read(timerEngineProvider.notifier)
            .stopToIdle(stopReason: 'automatic', recordAsManualStop: false),
        ownsBreak: () =>
            container.read(timerEngineProvider).blockReasonLabel ==
                WakeLockService.label &&
            container.read(timerEngineProvider).phase ==
                TimerPhase.breakRunning,
        anyBreak: () =>
            container.read(timerEngineProvider).phase ==
            TimerPhase.breakRunning,
        hasActiveFocus: () =>
            container.read(timerEngineProvider).phase ==
            TimerPhase.focusRunning,
      );
      await WakeLockService.instance.refresh();

      ScheduledBreakWatcher.instance.start(
        isBreakRunning: () =>
            container.read(timerEngineProvider).phase ==
            TimerPhase.breakRunning,
        onShouldStartBreak:
            (
              int durationSec, {
              String? label,
              bool strictLock = false,
              bool silentBreak = false,
              DateTime? occurrenceStartedAt,
              DateTime? occurrenceEndsAt,
              String? occurrenceKey,
              String? ruleId,
            }) {
              if (strictLock &&
                  !silentBreak &&
                  occurrenceStartedAt != null &&
                  occurrenceEndsAt != null) {
                unawaited(
                  container
                      .read(scheduledLockProvider.notifier)
                      .activate(
                        ruleId: ruleId ?? 'strict_scheduled_lock',
                        label: label,
                        startedAt: occurrenceStartedAt,
                        endsAt: occurrenceEndsAt,
                        occurrenceKey: occurrenceKey,
                      ),
                );
                return;
              }
              container
                  .read(timerEngineProvider.notifier)
                  .startScheduledBreak(
                    durationSec,
                    label: label,
                    strictLock: strictLock,
                    silentBreak: silentBreak,
                  );
            },
      );
      await ScheduledBreakWatcher.instance.checkNow();

      AutoTimerService.instance.start(
        () {
          final st = container.read(timerEngineProvider);
          if (st.phase == TimerPhase.idle) {
            unawaited(
              container.read(timerEngineProvider.notifier).startFocus(),
            );
          }
        },
        isIdle: () =>
            container.read(timerEngineProvider).phase == TimerPhase.idle,
      );

      FocusIdleGuardService.instance.start(
        isTimerRunning: () =>
            container.read(timerEngineProvider).phase != TimerPhase.idle,
        currentSessionId: () =>
            container.read(timerEngineProvider).currentSessionId,
        isBreakRunning: () =>
            container.read(timerEngineProvider).phase ==
            TimerPhase.breakRunning,
        isRemoteMirrored: () =>
            container.read(timerEngineProvider).remoteMirrored,
        onPresence: (sessionId, away, completedAbsence) => container
            .read(timerEngineProvider.notifier)
            .observeAbsence(
              expectedSessionId: sessionId,
              away: away,
              completedAbsence: completedAbsence,
            ),
      );

      await CloudAccountService.instance.start(
        _EmbeddedTimerEngineRef(container),
      );
      await syncBlueCloudFromFocusFence();

      _miniChannel.setMethodCallHandler((MethodCall call) async {
        if (call.method == 'openPomodoro') {
          final BuildContext? ctx = appRootNavigatorKey.currentContext;
          if (ctx != null && ctx.mounted) {
            GoRouter.of(ctx).go('/pomodoro');
          }
        }
      });

      _pushOverlaySnapshot(container);
      _miniSyncTimer?.cancel();
      _miniSyncTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _pushOverlaySnapshot(container),
      );
    } catch (e) {
      AppLogger.instance.warn('pomodoro_bootstrap: init failed: $e');
    }
  }

  static Timer? _miniSyncTimer;
  static String? _lastMiniOverlaySignature;

  static void _pushOverlaySnapshot(ProviderContainer container) {
    if (!Platform.isWindows || !isDbReady) return;
    try {
      final TimerState timer = container.read(timerEngineProvider);
      final ScheduledLockState scheduledLock = container.read(
        scheduledLockProvider,
      );
      final bool breakLockActive =
          timer.phase == TimerPhase.breakRunning &&
          !timer.isPaused &&
          !timer.isBreakExpired &&
          !timer.silentBreak &&
          timer.remainingSec > 0 &&
          (timer.strictLockEnforced ||
              KeyboardBlockService.instance.isInstalled);
      final bool shouldFullscreenLock =
          (scheduledLock.isEnforced || breakLockActive) &&
          !KeyboardBlockService.instance.isSaveGraceActive &&
          !KeyboardBlockService.instance.isEmergencyDesktopAccessActive;
      LockExceptionApiServer.instance.updateTimerHeartbeat(
        phase: timer.phase.name,
        remainingSec: timer.remainingSec,
        isPaused: timer.isPaused,
        windowMode: shouldFullscreenLock ? 'breakFullscreen' : 'main',
      );
      unawaited(
        BedtimeSlowdownService.instance.publishFromPomodoro(
          scheduledLock: scheduledLock,
          timerPhase: timer.phase.name,
          timerRemainingSec: timer.remainingSec,
          timerPaused: timer.isPaused,
        ),
      );
      final int configuredFocusSec = container
          .read(sessionDurationsProvider)
          .focusSec;
      unawaited(
        updateMiniOverlay(
          timer: timer,
          scheduledLock: scheduledLock,
          locked: shouldFullscreenLock,
          configuredFocusSec: configuredFocusSec,
        ),
      );
    } catch (_) {}
  }

  static Future<void> syncBlueCloudFromFocusFence() async {
    if (!Platform.isWindows) return;
    try {
      final String? jwt = await _secure.read(key: _ffTokenKey);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? username = prefs.getString(_ffAccountKey);
      await CloudAccountService.instance.syncFromFocusFenceBlueCloud(
        jwt: jwt,
        username: username,
      );
    } catch (e) {
      AppLogger.instance.warn(
        'pomodoro_bootstrap: bluecloud bridge failed: $e',
      );
    }
  }

  static Future<void> updateMiniOverlay({
    required TimerState timer,
    required ScheduledLockState scheduledLock,
    required bool locked,
    int configuredFocusSec = 3600,
  }) async {
    if (!Platform.isWindows) return;
    final String label = scheduledLock.isEnforced
        ? (scheduledLock.label ?? '야간 잠금')
        : switch (timer.phase) {
            TimerPhase.focusRunning => timer.isPaused ? '집중 일시정지' : '집중 중',
            TimerPhase.breakRunning =>
              timer.isPaused
                  ? '휴식 일시정지'
                  : (KeyboardBlockService.instance.isSaveGraceActive
                        ? '저장 허용 · 휴식'
                        : '쉬는 시간'),
            TimerPhase.idle => 'FocusFence 타이머',
          };
    final int resolvedRemainingSec = scheduledLock.isEnforced
        ? scheduledLock.remainingSec
        : timer.remainingSec;
    final int resolvedTotalSec = timer.totalSec > 0
        ? timer.totalSec
        : (configuredFocusSec > 0 ? configuredFocusSec : 3600);
    final String sig =
        '${timer.phase.name}|$label|$resolvedRemainingSec|$resolvedTotalSec|${timer.isPaused}|$locked';
    if (_lastMiniOverlaySignature == sig) return;
    _lastMiniOverlaySignature = sig;
    try {
      await _miniChannel.invokeMethod<void>('update', <String, Object?>{
        'visible': true,
        'phase': timer.phase.name,
        'label': label,
        'remainingSec': resolvedRemainingSec,
        'totalSec': resolvedTotalSec,
        'isPaused': timer.isPaused,
        'locked': locked,
      });
    } catch (_) {}
  }
}

class PomodoroEmbeddedTab extends ConsumerWidget {
  const PomodoroEmbeddedTab({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ValueListenableBuilder<bool>(
      valueListenable: PomodoroBootstrap.readyNotifier,
      builder: (BuildContext context, bool ready, Widget? _) {
        if (!ready) {
          return const Center(child: CircularProgressIndicator());
        }
        return const _PomodoroEmbeddedTabReady();
      },
    );
  }
}

class _PomodoroEmbeddedTabReady extends ConsumerWidget {
  const _PomodoroEmbeddedTabReady();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppSettingsState appSettings = ref.watch(appSettingsProvider);
    final Brightness b = switch (appSettings.themeMode) {
      ThemeMode.dark => Brightness.dark,
      ThemeMode.light => Brightness.light,
      ThemeMode.system => MediaQuery.platformBrightnessOf(context),
    };
    return Theme(
      data: b == Brightness.dark ? VintageTheme.dark : VintageTheme.light,
      child: const MainView(),
    );
  }
}

class PomodoroOverlayWrapper extends ConsumerStatefulWidget {
  const PomodoroOverlayWrapper({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<PomodoroOverlayWrapper> createState() =>
      _PomodoroOverlayWrapperState();
}

class _PomodoroOverlayWrapperState
    extends ConsumerState<PomodoroOverlayWrapper> {
  bool _wasFullscreenLocked = false;
  DateTime? _lastFullscreenVerifyAt;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows || !PomodoroBootstrap.isDbReady) {
      return widget.child;
    }
    final TimerState timer = ref.watch(timerEngineProvider);
    final ScheduledLockState scheduledLock = ref.watch(scheduledLockProvider);

    final bool breakLockActive =
        timer.phase == TimerPhase.breakRunning &&
        !timer.isPaused &&
        !timer.isBreakExpired &&
        !timer.silentBreak &&
        timer.remainingSec > 0 &&
        (timer.strictLockEnforced || KeyboardBlockService.instance.isInstalled);

    final bool shouldFullscreenLock =
        (scheduledLock.isEnforced || breakLockActive) &&
        !KeyboardBlockService.instance.isSaveGraceActive &&
        !KeyboardBlockService.instance.isEmergencyDesktopAccessActive;

    LockExceptionApiServer.instance.updateTimerHeartbeat(
      phase: timer.phase.name,
      remainingSec: timer.remainingSec,
      isPaused: timer.isPaused,
      windowMode: shouldFullscreenLock ? 'breakFullscreen' : 'main',
    );

    final int configuredFocusSec = ref.watch(sessionDurationsProvider).focusSec;
    unawaited(
      PomodoroBootstrap.updateMiniOverlay(
        timer: timer,
        scheduledLock: scheduledLock,
        locked: shouldFullscreenLock,
        configuredFocusSec: configuredFocusSec,
      ),
    );

    final bool shouldVerifyFullscreen =
        shouldFullscreenLock &&
        (_lastFullscreenVerifyAt == null ||
            DateTime.now().difference(_lastFullscreenVerifyAt!) >=
                const Duration(seconds: 5));
    if (shouldFullscreenLock != _wasFullscreenLocked ||
        shouldVerifyFullscreen) {
      final bool transitioned = shouldFullscreenLock != _wasFullscreenLocked;
      _wasFullscreenLocked = shouldFullscreenLock;
      if (shouldFullscreenLock) {
        _lastFullscreenVerifyAt = DateTime.now();
      } else {
        _lastFullscreenVerifyAt = null;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (shouldFullscreenLock) {
          if (transitioned) {
            LockExceptionApiServer.instance.setMediaLockActive(true);
            final int sec = scheduledLock.isEnforced
                ? scheduledLock.remainingSec
                : timer.remainingSec;
            if (sec > 0) {
              KeyboardBlockService.instance.install(
                maxDuration: Duration(seconds: sec),
              );
            }
          }
          if (transitioned || !await windowManager.isFullScreen()) {
            if (await windowManager.isMinimized()) {
              await windowManager.restore();
            }
            await windowManager.show();
            await windowManager.setFullScreen(true);
            await windowManager.setAlwaysOnTop(true);
            await windowManager.focus();
            if (!await windowManager.isFullScreen()) {
              await Future<void>.delayed(const Duration(milliseconds: 120));
              await windowManager.setFullScreen(true);
              await windowManager.setAlwaysOnTop(true);
            }
          }
        } else {
          KeyboardBlockService.instance.uninstall(forBreakEnd: true);
          LockExceptionApiServer.instance.setMediaLockActive(false);
          await windowManager.setFullScreen(false);
          await windowManager.setAlwaysOnTop(false);
        }
      });
    }

    if (shouldFullscreenLock) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: VintageTheme.dark,
        home: const BreakView(designPreview: false),
      );
    }
    return widget.child;
  }
}
