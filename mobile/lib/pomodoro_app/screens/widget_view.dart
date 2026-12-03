import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../services/game_session_watcher.dart';
import '../services/pomodoro_game_rest_bridge.dart';
import '../services/pre_break_warning_service.dart';
import '../services/app_settings_controller.dart';
import '../services/i18n_service.dart';
import '../services/idle_hide_controller.dart';
import '../services/settings_service.dart';
import '../services/timer_engine.dart';
import '../utils/forced_lock_ring_style.dart';

import '../services/window_mode_controller.dart';
import '../theme/vintage_theme.dart';
import '../utils/time_format.dart';
import '../widgets/progress_ring.dart';
import '../widgets/mini_timer_idle_status.dart';
import '../widgets/game_rest_status.dart';

/// Small always-on-top corner widget (default/idle & focus-running mode).
///
/// @incident 2026-07-22: this used to resize the real OS window on every
/// hover in/out, which visibly jittered and made the ring appear to shift
/// position (see WindowModeController's note on kWidgetSize). Fixed: the
/// native window is now a single fixed size/position for all of widget
/// mode. Only in-app layout changes on hover, and the ring's Positioned
/// coordinates are IDENTICAL in both states — untouched, it's just the
/// ring + mm:ss; hovering fades/slides in a side panel (phase/today
/// total/controls) to its right, like a drawer unfolding beside a fixed
/// anchor, never moving the ring itself.
class SaveBeforeBreakNotice extends StatelessWidget {
  const SaveBeforeBreakNotice({
    super.key,
    required this.remainingSeconds,
    this.onOpen,
  });
  final int remainingSeconds;
  final VoidCallback? onOpen;
  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    label: '곧 쉬는 시간이 시작됩니다. 작업을 저장해 주세요.',
    child: Material(
      color: const Color(0xFF7F1D2D),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: SizedBox(
          width: kWidgetSize.width,
          height: kWidgetSize.height,
          child: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF9E2639), Color(0xFF671729)],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.notifications_active_outlined,
                        color: Color(0xFFFFD5D9),
                        size: 15,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '휴식 시작 전',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.9),
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(
                    formatMmSs(remainingSeconds),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 24,
                      height: 1.05,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 1),
                  const Text(
                    '작업을 저장해 주세요',
                    style: TextStyle(
                      color: Color(0xFFFFD5D9),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      letterSpacing: 0.2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Drag surface shared with warning states so a full-window notice never
/// disables moving the floating timer.
class MiniTimerDragSurface extends StatelessWidget {
  const MiniTimerDragSurface({
    super.key,
    required this.child,
    required this.onDragStart,
    required this.onDragEnd,
  });
  final Widget child;
  final VoidCallback onDragStart;
  final VoidCallback onDragEnd;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onPanStart: (_) => onDragStart(),
    onPanEnd: (_) => onDragEnd(),
    child: child,
  );
}

class WidgetView extends ConsumerStatefulWidget {
  const WidgetView({super.key});

  @override
  ConsumerState<WidgetView> createState() => _WidgetViewState();
}

class _WidgetViewState extends ConsumerState<WidgetView> {
  bool _hovering = false;
  double _hoverOpacity = 0.85;

  @override
  void initState() {
    super.initState();
    _loadOpacitySettings();
    PomodoroGameRestBridge.instance.activityChanges.addListener(
      _gameRestChanged,
    );
  }

  void _gameRestChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    PomodoroGameRestBridge.instance.activityChanges.removeListener(
      _gameRestChanged,
    );
    super.dispose();
  }

  Future<void> _loadOpacitySettings() async {
    final SettingsService s = SettingsService.instance;
    final double hover = await s.getDouble(
      SettingsService.kWidgetOpacityHover,
      0.85,
    );
    if (mounted) {
      setState(() {
        _hoverOpacity = hover;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final TimerState timer = ref.watch(timerEngineProvider);
    final GameSessionState gameSession = ref.watch(gameSessionProvider);
    final v = context.vintage;
    final bool gameRest = PomodoroGameRestBridge.instance.active;
    if (PomodoroGameRestBridge.instance.restInProgress) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: _openMainTimer,
        child: MiniTimerDragSurface(
          onDragStart: _startDragging,
          onDragEnd: () => ref.read(windowModeProvider.notifier).savePosition(),
          child: GameRestStatus(
            elapsedSeconds: PomodoroGameRestBridge.instance.restElapsedSec,
            activityActive: gameRest,
            remainingSeconds: PomodoroGameRestBridge.instance.restRemainingSec,
            forecast: PomodoroGameRestBridge.instance.gameForecast,
          ),
        ),
      );
    }
    final saveWarning = needsSaveBeforeBreak(timer, restActive: gameRest);
    if (saveWarning) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: _openMainTimer,
        child: MiniTimerDragSurface(
          onDragStart: _startDragging,
          onDragEnd: () => ref.read(windowModeProvider.notifier).savePosition(),
          child: SaveBeforeBreakNotice(
            remainingSeconds: timer.remainingSec,
            onOpen: _openMainTimer,
          ),
        ),
      );
    }
    final bool showPanel =
        _hovering || timer.phase == TimerPhase.idle || timer.isPaused;

    final ringStyle = ForcedLockRingStyle.forTimer(timer, v);
    final bool manualStop = ref
        .read(timerEngineProvider.notifier)
        .autoStartSuppressed;
    final String phaseLabel = switch (timer.phase) {
      TimerPhase.idle =>
        manualStop
            ? t('중지됨 · 직접 시작', 'Stopped · start manually')
            : t('대기 중', 'Idle'),
      TimerPhase.focusRunning =>
        timer.isAway
            ? t('자리비움 · 시간 진행 중', 'Away · timer running')
            : timer.isPaused
            ? t('일시정지', 'Paused')
            : t('집중', 'Focus'),
      TimerPhase.breakRunning => t('휴식', 'Break'),
    };

    const double ringBoxSize = 64;
    const double ringDiameter = 56;
    const double leftInset = 12;

    return Material(
      color: Colors.transparent,
      child: MouseRegion(
        onEnter: (_) {
          IdleHideController.instance.recordInteraction();
          setState(() => _hovering = true);
        },
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTap: _openMainTimer,
          onPanStart: (_) => _startDragging(),
          onPanEnd: (_) => ref.read(windowModeProvider.notifier).savePosition(),
          // The native window is a single fixed size (kWidgetSize) for the
          // whole time it's in widget mode — never resized on hover (see
          // WindowModeController's note). Everything below is pure in-app
          // layout inside that fixed box.
          child: SizedBox(
            width: kWidgetSize.width,
            height: kWidgetSize.height,
            child: Stack(
              children: <Widget>[
                // Keep enough contrast at rest for the mini timer to be
                // findable without hover. At 0.18 opacity it blended into
                // bright/dark desktops and looked like it had disappeared.
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _hovering ? _hoverOpacity : 0.68,
                      duration: const Duration(milliseconds: 150),
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[
                              v.paper.withValues(alpha: 0.92),
                              v.bg.withValues(alpha: 0.88),
                            ],
                          ),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: v.rule.withValues(alpha: 0.9),
                            width: 1.1,
                          ),
                          boxShadow: <BoxShadow>[
                            BoxShadow(
                              color: v.ink.withValues(alpha: 0.10),
                              blurRadius: 12,
                              offset: const Offset(0, 5),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                // The ring: IDENTICAL Positioned coordinates in every state
                // — this is what stops it from ever visibly shifting.
                Positioned(
                  left: leftInset,
                  top: (kWidgetSize.height - ringBoxSize) / 2,
                  width: ringBoxSize,
                  height: ringBoxSize,
                  child: _ring(v, timer, ringStyle, ringDiameter),
                ),
                // Side panel: fades + slides in from behind the ring on
                // hover only, like a drawer unfolding — ring itself never
                // moves to make room for it (the window is already sized
                // to fit both).
                Positioned(
                  left: leftInset + ringBoxSize + 10,
                  right: 10,
                  top: 0,
                  bottom: 0,
                  child: IgnorePointer(
                    ignoring: !showPanel,
                    child: AnimatedSlide(
                      offset: showPanel ? Offset.zero : const Offset(-0.12, 0),
                      duration: const Duration(milliseconds: 150),
                      curve: Curves.easeOut,
                      child: AnimatedOpacity(
                        opacity: showPanel ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 150),
                        child: timer.phase == TimerPhase.idle
                            ? Center(
                                child: MiniTimerIdleStatus(
                                  gameRestActive: gameRest,
                                  restLabel:
                                      PomodoroGameRestBridge.instance.restLabel,
                                  restElapsedSec: PomodoroGameRestBridge
                                      .instance
                                      .restElapsedSec,
                                  manualStop: manualStop,
                                  color: v.ink,
                                  onStart: () => ref
                                      .read(timerEngineProvider.notifier)
                                      .startFocus(),
                                ),
                              )
                            : _sidePanel(v, timer, phaseLabel),
                      ),
                    ),
                  ),
                ),
                // "PC방 이용시간" 배지 — 게임 보상 세션이 실제로 활성일 때만,
                // hover 여부와 무관하게 항상 보이도록 별도 레이어로 겹쳐 둔다.
                if (gameSession.active)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 2,
                    child: IgnorePointer(
                      child: _gameRewardBadge(v, gameSession),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _startDragging() {
    IdleHideController.instance.recordInteraction();
    windowManager.startDragging();
  }

  void _openMainTimer() {
    IdleHideController.instance.recordInteraction();
    unawaited(ref.read(windowModeProvider.notifier).applyMainMode());
  }

  Widget _gameRewardBadge(VintageColors v, GameSessionState session) {
    final int sec = session.remainingSec;
    final String label =
        '🎮 ${(sec ~/ 3600).toString().padLeft(2, '0')}:${((sec % 3600) ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: context.vintageMonoFont,
            fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
            fontSize: 9.5,
            fontWeight: FontWeight.bold,
            color: Colors.white,
          ),
        ),
      ),
    );
  }

  /// The ring badge — same widget, same position, in both idle and hover
  /// states. A frosted circular backdrop guarantees contrast whether it's
  /// sitting over bare desktop (idle) or the paper card (hover).
  ///
  /// @incident 2026-07: theme-colored ink/rule text on a nominally
  /// transparent background reads fine on SOME desktops but disappears
  /// entirely on others (dark ink over a dark wallpaper/window, light ink
  /// over a bright one) — contrast can't depend on what happens to be
  /// behind the widget on any given desktop. Fixed with a small frosted
  /// backdrop: a blurred + darkened circle sits behind the ring, and the
  /// ring/text use fixed white-on-dark-shadow styling instead of the
  /// theme's ink color, so it stays legible against literally anything.
  Widget _ring(
    VintageColors v,
    TimerState timer,
    ForcedLockRingStyle ringStyle,
    double diameter,
  ) {
    return ClipOval(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
        child: Container(
          width: diameter,
          height: diameter,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.black.withValues(alpha: 0.32),
          ),
          child: ProgressRing(
            progress: timer.progress,
            trackColor: Colors.white.withValues(alpha: 0.35),
            progressColor: ringStyle.color,
            progressColorEnd: ringStyle.endColor,
            strokeWidth: 5,
            child: Text(
              timer.phase == TimerPhase.idle
                  ? PomodoroGameRestBridge.instance.active
                        ? '휴식 ${formatMmSs(PomodoroGameRestBridge.instance.restElapsedSec)}'
                        : ref
                              .read(timerEngineProvider.notifier)
                              .autoStartSuppressed
                        ? t('중지', 'Stopped')
                        : t('대기', 'Idle')
                  : formatMmSs(timer.remainingSec),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: context.vintageMonoFont,
                fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: Colors.white,
                shadows: <Shadow>[Shadow(color: Colors.black87, blurRadius: 5)],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sidePanel(VintageColors v, TimerState timer, String phaseLabel) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        Text(
          phaseLabel,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: context.vintageSerifFont,
            fontFamilyFallback: kSerifFallback,
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: v.ink,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          t(
            '오늘 ${formatHm(timer.todayFocusSec)}',
            'Today ${formatHm(timer.todayFocusSec)}',
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 10.5, color: v.inkSoft),
        ),
        const SizedBox(height: 6),
        _controls(v, timer),
      ],
    );
  }

  Widget _controls(VintageColors v, TimerState timer) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _iconBtn(v, Icons.open_in_full, t('타이머 열기', 'Open timer'), () {
          ref.read(windowModeProvider.notifier).applyMainMode();
        }),
        const SizedBox(width: 6),
        if (timer.phase == TimerPhase.idle)
          _iconBtn(v, Icons.play_arrow, t('시작', 'Start'), () {
            ref.read(timerEngineProvider.notifier).startFocus();
          })
        else if (!timer.manualActionsProtected)
          _iconBtn(v, Icons.stop, t('중지', 'Stop'), () {
            ref
                .read(timerEngineProvider.notifier)
                .stopToIdle(suppressAutoStart: true);
          }),
      ],
    );
  }

  // Enlarged hit target (28x28, was a bare 15x15 icon) — the previous size
  // was reported as too small/unreliable to actually click.
  Widget _iconBtn(
    VintageColors v,
    IconData icon,
    String tooltip,
    VoidCallback onTap,
  ) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: v.bg.withValues(alpha: 0.6),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () {
            IdleHideController.instance.recordInteraction();
            onTap();
          },
          child: SizedBox(
            width: 28,
            height: 28,
            child: Icon(icon, size: 16, color: v.ink),
          ),
        ),
      ),
    );
  }
}
