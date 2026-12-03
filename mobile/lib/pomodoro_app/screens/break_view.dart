import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_settings_controller.dart';
import '../services/app_logger.dart';
import '../services/break_work_through_controller.dart';
import '../services/i18n_service.dart';
import '../services/keyboard_block_service.dart';
import '../services/settings_service.dart';
import '../services/scheduled_lock_controller.dart';
import '../services/system_power_service.dart';
import '../services/timer_engine.dart';
import '../services/window_mode_controller.dart';
import '../theme/vintage_theme.dart';
import '../utils/forced_lock_ring_style.dart';
import '../utils/time_format.dart';
import '../widgets/progress_ring.dart';

/// Base opacity for the block screen's red gradient — deliberately
/// translucent (not 1.0) so the real desktop shows dimly through behind it
/// (user request, 2026-07-28), while every click is still fully captured by
/// this fullscreen always-on-top window regardless of visual alpha.
const double _kBlockScreenAlpha = 1.0;

/// Above this planned duration, a break is treated as a long/overnight
/// block ("밤새 블락") rather than a normal short Pomodoro break — the
/// display switches from a small mm:ss ring to an explicit "N시간 M분 남음"
/// + exact unlock-clock layout, since staring at e.g. "419:59" ticking down
/// in a tiny ring reads as broken, not informative.
const int _kLongBlockThresholdSec = 60 * 60;

/// Fullscreen break overlay — covers the whole primary display,
/// always-on-top, no window chrome, so it reads as an unmissable "lock"
/// screen. No ESC handler or close button. Ordinary breaks offer skip/pause;
/// strict breaks may hand input to the installed 35 Closer Timer.
class BreakView extends ConsumerStatefulWidget {
  const BreakView({super.key, this.designPreview = false});
  final bool designPreview;

  @override
  ConsumerState<BreakView> createState() => _BreakViewState();
}

class _BreakViewState extends ConsumerState<BreakView>
    with SingleTickerProviderStateMixin {
  Future<void> _closeDesignPreview() async {
    final timer = ref.read(timerEngineProvider);
    final engine = ref.read(timerEngineProvider.notifier);
    final controller = ref.read(windowModeProvider.notifier);
    controller.isDesignPreview = false;
    ref.read(breakDesignPreviewProvider.notifier).state = false;
    if (timer.phase == TimerPhase.breakRunning &&
        !timer.isBreakExpired &&
        !ref.read(scheduledLockProvider).isActive) {
      await controller.applyBreakMode();
      if (await engine.shouldStrictLockNow() &&
          engine.currentSnapshot.currentSessionId == timer.currentSessionId &&
          engine.currentSnapshot.phase == TimerPhase.breakRunning &&
          engine.currentSnapshot.remainingSec > 0) {
        KeyboardBlockService.instance.install(
          maxDuration: Duration(seconds: engine.currentSnapshot.remainingSec),
        );
      }
    } else {
      await controller.applyWidgetMode();
    }
  }

  bool _pauseEnabled = true;
  bool _shakeEnabled = true;
  bool _strictLockEnabled = false;
  bool _scheduledLockActive = false;
  bool _35CloserTimerAvailable = false;
  bool _35CloserTimerLaunchInProgress = false;
  bool _breakGeometryLogged = false;

  // Cross-fade between full-block and border-reminder — 0 = fully
  // blocking, 1 = fully faded to the border. Driven by
  // BreakWorkThroughController's onChange callback via forward()/reverse()
  // so the transition eases in/out instead of snapping instantly (per user
  // feedback: the on/off cut felt too abrupt).
  late final AnimationController _workThroughController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  // "컴퓨터 종료" countdown (2026-07-28 user request): the button used to
  // fire `shutdown /t 0` immediately, with no way back from a misclick.
  // Now it starts a visible N-second countdown with a Cancel button;
  // SystemPowerService.shutdown() already schedules via Windows' own
  // `shutdown /t N` (not a Dart Timer) so cancelPendingShutdown()
  // (`shutdown /a`) reliably aborts it even if this UI never gets to run
  // — this local timer only drives the on-screen number/cancel button.
  static const int _kShutdownCountdownSec = 4;
  Timer? _shutdownCountdownTimer;
  int? _shutdownCountdownRemaining;

  void _startShutdownCountdown() {
    SystemPowerService.instance.shutdown(delaySeconds: _kShutdownCountdownSec);
    setState(() => _shutdownCountdownRemaining = _kShutdownCountdownSec);
    _shutdownCountdownTimer?.cancel();
    _shutdownCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final int? remaining = _shutdownCountdownRemaining;
      if (remaining == null || remaining <= 1) {
        _shutdownCountdownTimer?.cancel();
        _shutdownCountdownTimer = null;
        if (mounted) setState(() => _shutdownCountdownRemaining = null);
        return;
      }
      if (mounted) setState(() => _shutdownCountdownRemaining = remaining - 1);
    });
  }

  void _cancelShutdownCountdown() {
    _shutdownCountdownTimer?.cancel();
    _shutdownCountdownTimer = null;
    SystemPowerService.instance.cancelPendingShutdown();
    if (mounted) setState(() => _shutdownCountdownRemaining = null);
  }

  @override
  void dispose() {
    if (!widget.designPreview) BreakWorkThroughController.instance.stop();
    _workThroughController.dispose();
    _shutdownCountdownTimer?.cancel();
    super.dispose();
  }

  // "Shake the mouse to pause" heuristic: accumulate movement distance in
  // a short rolling window; once it crosses the threshold, treat it as a
  // Pause/Resume tap. Resets after each trigger so it can't re-fire until
  // the user shakes again (simple debounce, no gesture-recognition
  // package needed).
  static const double _kShakeThresholdPx = 800;
  static const Duration _kShakeWindow = Duration(milliseconds: 1200);
  Offset? _lastPointerPos;
  double _accumDist = 0;
  DateTime _windowStart = DateTime.now();

  @override
  void initState() {
    super.initState();
    _35CloserTimerAvailable =
        SystemPowerService.instance.is35CloserTimerInstalled;
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final SettingsService s = SettingsService.instance;
    final bool pauseOn = await s.getBool(
      SettingsService.kBreakPauseEnabled,
      true,
    );
    final bool shakeOn = await s.getBool(
      SettingsService.kBreakShakePauseEnabled,
      true,
    );
    final bool strictLockOn =
        await s.getBool(SettingsService.kBreakStrictLockEnabled, false) &&
        !await s.getBool(SettingsService.kLockFeatureDisabled, false);
    final bool scheduledLockOn =
        ref.read(scheduledLockProvider).isEnforced ||
        await s.getString(kScheduledLockActiveSetting, 'false') == 'true';
    await KeyboardBlockService.instance.loadSaveGraceUsage();
    if (!mounted) return;
    setState(() {
      _pauseEnabled = pauseOn;
      _shakeEnabled = shakeOn;
      _strictLockEnabled = strictLockOn;
      _scheduledLockActive = scheduledLockOn;
    });

    // "실제 잠금" strict mode never escalates to the click-through border —
    // it stays fully opaque and blocking for the whole break, matching
    // KeyboardBlockService (which TimerEngine installs/uninstalls) so the
    // visual state and the actual input-blocking state never disagree.
    if (!widget.designPreview &&
        !strictLockOn &&
        !scheduledLockOn &&
        !ref.read(scheduledLockProvider).isEnforced) {
      BreakWorkThroughController.instance.start((bool workThrough) {
        if (!mounted) return;
        if (workThrough) {
          _workThroughController.forward();
        } else {
          _workThroughController.reverse();
        }
      });
    } else if (!widget.designPreview) {
      BreakWorkThroughController.instance.stop();
      _workThroughController.value = 0;
    }
  }

  void _onPointerMoved(PointerEvent event) {
    if (ref.read(scheduledLockProvider).isActive) return;
    if (widget.designPreview) return;
    if (_strictLockEnabled || !_pauseEnabled || !_shakeEnabled) return;
    final DateTime now = DateTime.now();
    if (now.difference(_windowStart) > _kShakeWindow) {
      _windowStart = now;
      _accumDist = 0;
    }
    if (_lastPointerPos != null) {
      _accumDist += (event.position - _lastPointerPos!).distance;
    }
    _lastPointerPos = event.position;

    if (_accumDist > _kShakeThresholdPx) {
      _accumDist = 0;
      _windowStart = now;
      ref.read(timerEngineProvider.notifier).toggleBreakPause();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    // @incident 2026-08-05 ("방금 디코 통화중이었어"): mirrors exactly what the
    // save-grace button already does to get this fullscreen window out of
    // the way (minimizeToTaskbar/applyBreakMode) — but triggered
    // automatically by TimerEngine's periodic call-passthrough check
    // (TimerState.inCallPassthrough) instead of a manual button press. See
    // TimerEngine._checkCallPassthrough's doc for the full mechanism.
    ref.listen<TimerState>(timerEngineProvider, (
      TimerState? previous,
      TimerState next,
    ) {
      if (widget.designPreview) return;
      if (previous == null ||
          previous.inCallPassthrough == next.inCallPassthrough)
        return;
      if (KeyboardBlockService.instance.isAiWorkDesktopAccessActive) return;
      if (next.inCallPassthrough) {
        ref.read(windowModeProvider.notifier).minimizeToTaskbar();
      } else {
        ref.read(windowModeProvider.notifier).applyBreakMode();
      }
    });

    final TimerState liveTimer = ref.watch(timerEngineProvider);
    final ScheduledLockState currentScheduledLock = ref.watch(
      scheduledLockProvider,
    );
    final ScheduledLockState? scheduledLock = currentScheduledLock.isEnforced
        ? currentScheduledLock
        : null;
    if (!widget.designPreview &&
        scheduledLock != null &&
        _workThroughController.value != 0) {
      BreakWorkThroughController.instance.stop();
      _workThroughController.value = 0;
    }
    final TimerState timer = scheduledLock != null
        ? TimerState(
            phase: TimerPhase.breakRunning,
            totalSec: scheduledLock.endsAt!
                .difference(scheduledLock.startedAt!)
                .inSeconds,
            elapsedSec:
                scheduledLock.endsAt!.difference(DateTime.now()).inSeconds < 0
                ? scheduledLock.endsAt!
                      .difference(scheduledLock.startedAt!)
                      .inSeconds
                : scheduledLock.endsAt!
                          .difference(scheduledLock.startedAt!)
                          .inSeconds -
                      scheduledLock.remainingSec,
            blockReasonLabel: scheduledLock.label ?? '컴퓨터 사용 금지 시간',
            strictLockEnforced: KeyboardBlockService.instance.isInstalled,
          )
        : widget.designPreview && liveTimer.phase != TimerPhase.breakRunning
        ? const TimerState(
            phase: TimerPhase.breakRunning,
            totalSec: 300,
            elapsedSec: 60,
          )
        : liveTimer;
    final v = context.vintage;
    final bool paused = timer.isPaused;

    // Both layers stay mounted and cross-fade via _workThroughController
    // (900ms ease) instead of snapping instantly between them — the OS
    // click-through toggle (BreakWorkThroughController) still flips the
    // moment activity is detected, but the VISUAL transition eases in/out
    // so it doesn't feel like an abrupt on/off cut.
    return AnimatedBuilder(
      animation: _workThroughController,
      builder: (BuildContext context, Widget? child) {
        final double t = _workThroughController.value;
        final Widget screen = Stack(
          children: <Widget>[
            IgnorePointer(
              ignoring: t > 0.5,
              child: Opacity(
                opacity: 1 - t,
                child: _blockScreen(
                  v,
                  timer,
                  paused,
                  scheduledLockEnforced: scheduledLock != null,
                ),
              ),
            ),
            IgnorePointer(
              child: Opacity(opacity: t, child: _borderReminder(v, timer)),
            ),
          ],
        );
        if (!widget.designPreview) return screen;
        return Focus(
          autofocus: true,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              _closeDesignPreview();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Stack(
            children: <Widget>[
              IgnorePointer(child: screen),
              Positioned(
                top: 18,
                right: 24,
                child: FilledButton.icon(
                  onPressed: _closeDesignPreview,
                  icon: const Icon(Icons.close),
                  label: const Text('디자인 점검 · 키보드 잠금 없음 · Esc로 닫기'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _blockScreen(
    VintageColors v,
    TimerState timer,
    bool paused, {
    required bool scheduledLockEnforced,
  }) {
    final bool strictVisualLock =
        scheduledLockEnforced ||
        _scheduledLockActive ||
        _strictLockEnabled ||
        KeyboardBlockService.instance.isInstalled;
    // @incident 2026-07-24 round 3 ("스페이스바 몇번에 그냥 없애버렸는데?"):
    // Flutter's standard Material buttons (FilledButton/OutlinedButton)
    // activate on Space/Enter when they hold keyboard focus, not just on
    // click. This screen is a "lock" — the only sanctioned ways out are an
    // explicit mouse click on a button or the global Ctrl+Alt+S hotkey
    // (which is a real OS-level hotkey via BreakHotkeyService, independent
    // of Flutter focus). Whichever button happened to get initial keyboard
    // focus when the break window took focus was silently activatable by
    // spacebar alone — a few presses (focus can shift between rebuilds,
    // e.g. pause<->resume swapping widget types) was enough to land on and
    // fire "건너뛰고 집중 시작". ExcludeFocus removes every descendant from
    // the focus tree entirely, so nothing here can ever be reached or
    // activated by keyboard — mouse click or the hotkey only.
    return ExcludeFocus(
      child: Listener(
        onPointerHover: strictVisualLock ? null : _onPointerMoved,
        onPointerMove: strictVisualLock ? null : _onPointerMoved,
        child: DefaultTextStyle.merge(
          // Prevent an inherited theme/accessibility text style from drawing
          // decorative underlines across the lock-screen labels and controls.
          style: const TextStyle(decoration: TextDecoration.none),
          child: Container(
            // Opaque across the full native window bounds. A translucent fill
            // made the desktop look uncovered even when the window itself had
            // reached every display, so the lock now reads as a solid red
            // screen while keeping its controls and countdown legible.
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  v.breakRed.withValues(alpha: _kBlockScreenAlpha),
                  v.breakRed2.withValues(alpha: _kBlockScreenAlpha),
                ],
              ),
            ),
            child: Stack(
              children: <Widget>[
                _breakContent(v, timer, paused),
                Positioned(
                  top: 8,
                  left: 8,
                  right: 8,
                  child: Align(
                    alignment: Alignment.topRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.topRight,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.3),
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.72),
                            width: 1.5,
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                          child: Semantics(
                            label: t('쉬는 시간', 'Break time'),
                            child: Text(
                              '${t('쉬는 시간', 'Break time')} · '
                              '${timer.totalSec >= _kLongBlockThresholdSec ? formatHm(timer.remainingSec) : formatMmSs(timer.remainingSec)}',
                              style: TextStyle(
                                fontFamily: context.vintageMonoFont,
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                                shadows: const <Shadow>[
                                  Shadow(color: Colors.black54, blurRadius: 8),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Non-blocking reminder: a steady red border with the remaining time
  /// in the top-right corner. Click-through (see BreakWorkThroughController)
  /// so the desktop/other apps underneath stay fully usable; this is purely
  /// visual, hence wrapped in IgnorePointer.
  Widget _borderReminder(VintageColors v, TimerState timer) {
    return Stack(
      children: <Widget>[
        Container(
          decoration: BoxDecoration(
            border: Border.all(
              color: v.breakRed.withValues(alpha: 0.55),
              width: 10,
            ),
          ),
        ),
        Positioned(
          top: 22,
          right: 26,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Text(
                '${timer.blockReasonLabel ?? t("휴식", "Break")} ${formatMmSs(timer.remainingSec)}',
                style: TextStyle(
                  fontFamily: context.vintageSerifFont,
                  fontFamilyFallback: kSerifFallback,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: v.breakRed,
                  shadows: const <Shadow>[
                    Shadow(color: Colors.black45, blurRadius: 6),
                  ],
                ),
              ),
              const SizedBox(height: 2),
              Text(
                t('Ctrl+Alt+S 건너뛰기', 'Ctrl+Alt+S to skip'),
                style: TextStyle(
                  fontSize: 11,
                  color: v.breakRed.withValues(alpha: 0.85),
                  shadows: const <Shadow>[
                    Shadow(color: Colors.black45, blurRadius: 6),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  static const List<Shadow> _kLegibilityShadow = <Shadow>[
    Shadow(color: Colors.black54, blurRadius: 10),
  ];

  Widget _breakContent(VintageColors v, TimerState timer, bool paused) {
    final ScheduledLockState currentScheduledLock = ref.watch(
      scheduledLockProvider,
    );
    final ScheduledLockState? scheduledLock = currentScheduledLock.isEnforced
        ? currentScheduledLock
        : null;
    final bool effectiveScheduledLockActive =
        scheduledLock != null || _scheduledLockActive;
    final bool actualInputLockActive =
        KeyboardBlockService.instance.isInstalled;
    final bool inputLockExpected =
        _strictLockEnabled || effectiveScheduledLockActive;
    final ringStyle = ForcedLockRingStyle.forTimer(timer, v);
    final int saveGraceRemaining =
        KeyboardBlockService.instance.saveGraceDailyRemaining;
    final bool isLongBlock =
        scheduledLock != null ||
        (timer.blockReasonLabel != null &&
            timer.totalSec >= _kLongBlockThresholdSec);
    // Paused state gets its own dark scrim (rather than fading the ring
    // itself) so it reads as a deliberate, fully-opaque "on hold" state
    // instead of a washed-out/half-rendered one. Typography here moves off
    // the vintage Georgia serif — at fullscreen-lock-screen sizes serif
    // reads dated; a bold neutral sans (system default, no fontFamily
    // override) matches modern lock/focus-app conventions instead.
    // Keep the countdown and controls centered in the window's actual layout
    // space. Native display coordinates can use a different DPI scale from
    // Flutter's logical coordinates, which previously pushed this content
    // toward a corner even though the red background covered the display.
    final Rect? primaryRect = ref
        .read(windowModeProvider.notifier)
        .primaryDisplayLocalRect;
    final Widget contentArea = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (_strictLockEnabled || effectiveScheduledLockActive)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: v.paper.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: v.paper.withValues(alpha: 0.5),
                    width: 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      actualInputLockActive
                          ? Icons.lock
                          : Icons.warning_amber_rounded,
                      size: 14,
                      color: v.paper,
                    ),
                    const SizedBox(width: 6),
                    // @incident 2026-07-24 round 4 ("ctrl alt s로 풀수
                    // 있다는 오류"): this used to advertise Ctrl+Alt+S as
                    // the way out. The hotkey is now NOT registered
                    // during strict lock (see main.dart) specifically
                    // because it was bypassing the keyboard block, so
                    // advertising it here would just be wrong.
                    Text(
                      widget.designPreview
                          ? '디자인 점검 · 키보드 잠금 해제됨'
                          : actualInputLockActive
                          ? t(
                              '키보드·마우스 실제 잠금 중',
                              'Keyboard and mouse input are locked',
                            )
                          : inputLockExpected
                          ? t(
                              '잠금 복구 실패 · 키보드·마우스 입력이 차단되지 않았습니다',
                              'Lock restore failed · keyboard and mouse input are not blocked',
                            )
                          : t('예약 보호 화면 중', 'Scheduled protection screen'),
                      style: TextStyle(
                        fontSize: 12,
                        color: v.paper,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Text(
            // Long labeled blocks ("밤새 블락"/6VPN 안전모드 etc.) get their
            // own headline instead of the raw rule label — reads as "this
            // is a deliberate PC-unusable window", not a normal break.
            isLongBlock
                ? t(
                    '지금은 컴퓨터를 사용할 수 없는 시간입니다',
                    'The computer is unavailable right now',
                  )
                : (timer.blockReasonLabel ?? t('쉬는 시간입니다', "It's break time")),
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: isLongBlock ? 32 : 42,
              fontWeight: FontWeight.w700,
              color: v.paper,
              letterSpacing: 0.2,
              shadows: _kLegibilityShadow,
            ),
          ),
          if (timer.blockReasonLabel != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                // The rule's own label as a subtitle explaining WHY it's
                // blocked, so it never reads as an unexplained/confusing
                // lockout (user request) — shown regardless of
                // short/long so every forced block always says why.
                timer.blockReasonLabel!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  color: v.paper.withValues(alpha: 0.9),
                  shadows: _kLegibilityShadow,
                ),
              ),
            ),
          if (isLongBlock) ...<Widget>[
            const SizedBox(height: 18),
            Text(
              '${t('남은 시간', 'Time left')} · ${formatHm(timer.remainingSec)}',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w600,
                color: v.paper,
                shadows: _kLegibilityShadow,
              ),
            ),
            const SizedBox(height: 6),
          ],
          if (timer.blockReasonLabel != null &&
              timer.currentSessionStartedAt != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                t(
                  '컴퓨터는 ${_unlockClockLabel(timer.currentSessionStartedAt!, timer.totalSec)}에 자동으로 풀립니다',
                  'The computer unlocks automatically at ${_unlockClockLabel(timer.currentSessionStartedAt!, timer.totalSec)}',
                ),
                style: TextStyle(
                  fontSize: isLongBlock ? 18 : 14,
                  fontWeight: isLongBlock ? FontWeight.w600 : FontWeight.normal,
                  color: v.paper.withValues(alpha: 0.9),
                  shadows: _kLegibilityShadow,
                ),
              ),
            ),
          const SizedBox(height: 44),
          SizedBox(
            width: 260,
            height: 260,
            child: ProgressRing(
              progress: timer.progress,
              trackColor: v.paper.withValues(alpha: 0.25),
              // Keep the high-contrast ivory ring over the red overlay, but
              // use the shared protected-end gray during the final seventh.
              progressColor: ringStyle.protectedEnd
                  ? ringStyle.color
                  : Colors.white.withValues(alpha: 0.94),
              strokeWidth: 10,
              child: Text(
                // A 7-hour overnight block counting down as raw mm:ss
                // ("419:59") reads as broken, not informative — long
                // blocks show hour+minute here instead.
                isLongBlock
                    ? formatHm(timer.remainingSec)
                    : formatMmSs(timer.remainingSec),
                style: TextStyle(
                  fontFamily: context.vintageMonoFont,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                  fontSize: isLongBlock ? 36 : 56,
                  fontWeight: FontWeight.bold,
                  color: v.paper,
                  shadows: _kLegibilityShadow,
                ),
              ),
            ),
          ),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: paused
                ? Padding(
                    key: const ValueKey<bool>(true),
                    padding: const EdgeInsets.only(top: 22),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: v.paper.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: v.paper.withValues(alpha: 0.5),
                          width: 1,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.pause_circle_filled,
                            size: 18,
                            color: v.paper,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            t('일시정지됨', 'Paused'),
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: v.paper,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : const SizedBox(key: ValueKey<bool>(false), height: 0),
          ),
          const SizedBox(height: 40),
          // Strict mode has no pause/skip button and the Ctrl+Alt+S hotkey
          // isn't registered while active. The installed 35 Closer Timer is
          // the sole app-opening action; it is shown only when installed.
          if (_strictLockEnabled || effectiveScheduledLockActive) ...<Widget>[
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: <Widget>[
                if (_35CloserTimerAvailable)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: v.paper,
                        side: BorderSide(
                          color: v.paper.withValues(alpha: 0.6),
                          width: 1.2,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      onPressed: _35CloserTimerLaunchInProgress
                          ? null
                          : () async {
                              setState(
                                () => _35CloserTimerLaunchInProgress = true,
                              );
                              final bool opened = await ref
                                  .read(windowModeProvider.notifier)
                                  .yieldTo35CloserTimer();
                              if (!mounted) return;
                              setState(
                                () => _35CloserTimerLaunchInProgress = false,
                              );
                              if (!opened) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      t(
                                        '35 Closer Timer를 열지 못했습니다. 잠금은 유지됩니다.',
                                        'Could not open 35 Closer Timer. The break lock remains active.',
                                      ),
                                    ),
                                  ),
                                );
                              }
                            },
                      icon: const Icon(Icons.timer_outlined, size: 16),
                      label: Text(
                        t('35 Closer Timer 열기', 'Open 35 Closer Timer'),
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                if (KeyboardBlockService.instance.saveGraceAvailable)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: v.paper,
                        side: BorderSide(
                          color: v.paper.withValues(alpha: 0.6),
                          width: 1.2,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      onPressed: () async {
                        final TimerState cur = ref.read(timerEngineProvider);
                        final ScheduledLockState activeScheduled = ref.read(
                          scheduledLockProvider,
                        );
                        final int remainingSec = activeScheduled.isEnforced
                            ? activeScheduled.remainingSec
                            : cur.remainingSec;
                        final bool started = await KeyboardBlockService.instance
                            .startSaveGrace(
                              reinstallMaxDuration:
                                  Duration(seconds: remainingSec) +
                                  const Duration(minutes: 1),
                              // @incident 2026-08-04: re-check exemptions (call
                              // exemption, chat/API lock exception, no-lock
                              // schedule) right before re-locking, not just at
                              // the original break start — see startSaveGrace's
                              // doc.
                              shouldReinstall: () async {
                                final ScheduledLockState liveLock = ref.read(
                                  scheduledLockProvider,
                                );
                                if (liveLock.isEnforced) {
                                  await ref
                                      .read(scheduledLockProvider.notifier)
                                      .reconcileNow();
                                  return ref
                                      .read(scheduledLockProvider)
                                      .isEnforced;
                                }
                                return ref
                                    .read(timerEngineProvider.notifier)
                                    .shouldStrictLockNow();
                              },
                              // @incident 2026-08-06 ("눌러도 아무 일도 안 일어나"):
                              // unblocking the keyboard alone does nothing if
                              // this fullscreen window is still covering
                              // everything and staying topmost/focused — the
                              // user has nowhere to actually click into.
                              // Keep a compact countdown visible throughout
                              // the grace window; never hide the timer in the
                              // taskbar while the keyboard is released.
                              onGraceStarted: () => ref
                                  .read(windowModeProvider.notifier)
                                  .applyBreakCompactMode(),
                              onGraceEnded: () {
                                if (!mounted) return;
                                final controller = ref.read(
                                  windowModeProvider.notifier,
                                );
                                final ScheduledLockState liveLock = ref.read(
                                  scheduledLockProvider,
                                );
                                if (KeyboardBlockService.instance.isInstalled ||
                                    liveLock.isEnforced) {
                                  controller.applyBreakMode();
                                } else {
                                  controller.applyBreakCompactMode();
                                }
                              },
                            );
                        if (!started && mounted) {
                          final String? reason = KeyboardBlockService
                              .instance
                              .lastSaveGraceFailure;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '${t('저장 허용을 시작하지 못했어요. 키보드 잠금은 유지됩니다.', 'Could not release the input lock. The lock remains active.')}${reason == null ? '' : ' ($reason)'}',
                              ),
                            ),
                          );
                        }
                        setState(() {});
                      },
                      icon: const Icon(Icons.save_outlined, size: 16),
                      label: Text(
                        t(
                          '저장 허용 (2분, 이 PC 남은 $saveGraceRemaining/3회)',
                          'Save (2 min, $saveGraceRemaining/3 left on this PC)',
                        ),
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                if (KeyboardBlockService.instance.saveGraceUsageLoaded &&
                    !KeyboardBlockService.instance.saveGraceAvailable &&
                    !KeyboardBlockService.instance.isSaveGraceActive &&
                    KeyboardBlockService.instance.saveGraceDailyRemaining == 0)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Text(
                      t(
                        '이 PC의 오늘 저장 허용 3회를 모두 사용했어요',
                        'This PC has used all 3 save allowances for today',
                      ),
                      style: TextStyle(
                        fontSize: 11,
                        color: v.paper.withValues(alpha: 0.82),
                      ),
                    ),
                  ),
                if (_shutdownCountdownRemaining == null)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: v.paper,
                      side: BorderSide(
                        color: v.paper.withValues(alpha: 0.6),
                        width: 1.2,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    onPressed: _startShutdownCountdown,
                    icon: const Icon(Icons.power_settings_new, size: 16),
                    label: Text(
                      t('컴퓨터 종료', 'Shut down'),
                      style: const TextStyle(fontSize: 13),
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: v.paper.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: v.paper.withValues(alpha: 0.6),
                        width: 1.2,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          t(
                            '$_shutdownCountdownRemaining초 후 종료',
                            'Shutting down in ${_shutdownCountdownRemaining}s',
                          ),
                          style: TextStyle(
                            fontSize: 13,
                            color: v.paper,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 10),
                        TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: v.paper,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: _cancelShutdownCountdown,
                          child: Text(
                            t('취소', 'Cancel'),
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: v.paper,
                side: BorderSide(
                  color: v.paper.withValues(alpha: 0.6),
                  width: 1.2,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () =>
                  ref.read(windowModeProvider.notifier).yieldToAiWork(),
              icon: const Icon(Icons.smart_toy_outlined, size: 16),
              label: Text(
                t('AI 작업 허용 · 빨간 화면 숨기기', 'Allow AI work · Hide red screen'),
                style: const TextStyle(fontSize: 13),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              t(
                widget.designPreview
                    ? '점검 중에는 키보드를 사용할 수 있습니다. 잠금 종료 시각은 유지됩니다.'
                    : actualInputLockActive
                    ? '휴식 타이머와 키보드·마우스 잠금이 유지됩니다. AI가 주입한 입력은 계속 사용할 수 있습니다.'
                    : '휴식 타이머는 유지되지만 키보드·마우스 입력 잠금은 복구되지 않았습니다.',
                widget.designPreview
                    ? 'Keyboard input is available during inspection. The original deadline is preserved.'
                    : actualInputLockActive
                    ? 'The break timer and physical keyboard and mouse locks stay active. Injected AI input remains available.'
                    : 'The break timer continues, but the keyboard and mouse input lock was not restored.',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: v.paper.withValues(alpha: 0.78),
              ),
            ),
          ],
          if (!_strictLockEnabled && !effectiveScheduledLockActive) ...<Widget>[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (_pauseEnabled) ...<Widget>[
                  paused
                      ? FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: v.paper,
                            foregroundColor: v.breakRed2,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 14,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: () => ref
                              .read(timerEngineProvider.notifier)
                              .toggleBreakPause(),
                          icon: const Icon(Icons.play_arrow, size: 18),
                          label: Text(
                            t('계속하기', 'Resume'),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        )
                      : OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: v.paper,
                            side: BorderSide(color: v.paper, width: 1.4),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 14,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: () => ref
                              .read(timerEngineProvider.notifier)
                              .toggleBreakPause(),
                          icon: const Icon(Icons.pause, size: 18),
                          label: Text(
                            t('일시정지', 'Pause'),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                  const SizedBox(width: 16),
                ],
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: v.paper,
                    side: BorderSide(color: v.paper, width: 1.4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 28,
                      vertical: 14,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  onPressed: () =>
                      ref.read(timerEngineProvider.notifier).skipBreak(),
                  child: Text(
                    t('건너뛰고 집중 시작', 'Skip and start focusing'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Text(
              t('Ctrl+Alt+S 로 언제든 건너뛰기 가능', 'Ctrl+Alt+S to skip anytime'),
              style: TextStyle(
                fontSize: 12,
                color: v.paper.withValues(alpha: 0.7),
              ),
            ),
          ],
        ],
      ),
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // Place content on the primary monitor only when its native display
        // rect is inside Flutter's actual layout bounds. If DPI scaling makes
        // those coordinate spaces differ, fall back to the visible window
        // center instead of placing the timer outside the view.
        final bool primaryRectFits =
            primaryRect != null &&
            primaryRect.left >= 0 &&
            primaryRect.top >= 0 &&
            primaryRect.right <= constraints.maxWidth &&
            primaryRect.bottom <= constraints.maxHeight;
        if (!_breakGeometryLogged) {
          _breakGeometryLogged = true;
          final double dpr = MediaQuery.devicePixelRatioOf(context);
          AppLogger.instance.info(
            'break geometry: constraints=${constraints.maxWidth.toStringAsFixed(1)}x${constraints.maxHeight.toStringAsFixed(1)} '
            'dpr=${dpr.toStringAsFixed(2)} primaryRect=${primaryRect == null ? 'null' : '${primaryRect.left.toStringAsFixed(1)},${primaryRect.top.toStringAsFixed(1)} ${primaryRect.width.toStringAsFixed(1)}x${primaryRect.height.toStringAsFixed(1)}'} '
            'fits=$primaryRectFits',
          );
        }
        return Stack(
          children: <Widget>[
            Positioned.fill(
              child: AnimatedOpacity(
                opacity: paused ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 200),
                child: Container(color: Colors.black.withValues(alpha: 0.45)),
              ),
            ),
            primaryRectFits
                ? Positioned.fromRect(rect: primaryRect, child: contentArea)
                : Positioned.fill(child: contentArea),
          ],
        );
      },
    );
  }
}

/// Wall-clock time [startedAt] + [totalSec] will land on — the "언제 unlock
/// 되는지" label for a "컴퓨터 사용 금지 시간" block (see
/// TimerState.blockReasonLabel).
String _unlockClockLabel(DateTime startedAt, int totalSec) {
  final DateTime unlockAt = startedAt.add(Duration(seconds: totalSec));
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(unlockAt.hour)}:${two(unlockAt.minute)}';
}
