import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/daily_goal_controller.dart';
import '../../services/session_duration_controller.dart';
import '../../services/session_repository.dart';
import '../../services/settings_navigation_controller.dart';
import '../../services/settings_service.dart';
import '../../services/app_settings_controller.dart';
import '../../services/i18n_service.dart';
import '../../services/timer_engine.dart';
import '../../utils/forced_lock_ring_style.dart';
import '../../services/timer_stop_diagnostic_service.dart';
import '../../services/pomodoro_game_rest_bridge.dart';
import '../../widgets/game_rest_status.dart';
import '../../theme/vintage_theme.dart';
import '../../utils/time_format.dart';
import '../../widgets/confirm_guard_button.dart';
import '../../widgets/focusfense_promo_card.dart';
import '../../widgets/progress_ring.dart';
import '../../widgets/timer_schedule_quick_access.dart';

/// 타이머 tab: the classic kitchen-timer "dial" as the primary visual —
/// a large centered [ProgressRing] with the Start/Stop control and quick
/// duration presets/steppers directly beneath it, so the user doesn't
/// need to dig into 설정 to change today's session length.
class TimerTab extends ConsumerWidget {
  const TimerTab({super.key});

  static const double kDialSize = 240;

  // "동결 설정" 활성 색 (2026-08-20 피드백) — 마지막 2분 동안 dial/시간 텍스트가
  // 이 고정색으로 바뀌어 "지금은 건드리지 말라"는 신호를 줌. 기존 focusGreen/
  // breakRed와 뚜렷이 구분되는 차분한 청회색.
  static const Color kFrozenColor = Color(0xFF5C7A99);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    final TimerState timer = ref.watch(timerEngineProvider);
    final SessionDurations durations = ref.watch(sessionDurationsProvider);
    final DailyGoal goal = ref.watch(dailyGoalProvider);
    final bool idle = timer.phase == TimerPhase.idle;
    final ringStyle = ForcedLockRingStyle.forTimer(timer, v);
    final bool forcedLockEndProtected = ringStyle.protectedEnd;

    final String phaseLabel = switch (timer.phase) {
      TimerPhase.idle => t('대기 중', 'Idle'),
      TimerPhase.focusRunning => t('집중 중', 'Focusing'),
      TimerPhase.breakRunning => t('휴식 중', 'On break'),
    };
    // Idle: show a full, uncolored track sized to the configured focus
    // duration (classic "set and see the dial" look) rather than 0
    // progress, plus its static mm:ss preview.
    final double displayProgress = idle ? 1.0 : timer.progress;
    final int centerSeconds = idle ? durations.focusSec : timer.remainingSec;

    // @design 2026-08-04: this tab's content is naturally short (a dial +
    // a couple of button rows), but the main window can be resized/
    // maximized much taller — found during a UI review pass that a
    // maximized window left the whole tab pinned to the top with a large
    // dead zone below it, unbalanced and looking unfinished. LayoutBuilder
    // + a minHeight constraint centers the content vertically whenever
    // there's slack, while still scrolling normally if the window is ever
    // shorter than the content (narrow laptop screen, etc.).
    return ListenableBuilder(
      listenable: PomodoroGameRestBridge.instance.activityChanges,
      builder: (context, child) {
        final rest = PomodoroGameRestBridge.instance;
        if (rest.restInProgress) {
          return Center(
            child: GameRestStatus(
              compact: false,
              elapsedSeconds: rest.restElapsedSec,
              activityActive: rest.active,
              remainingSeconds: rest.restRemainingSec,
              forecast: rest.gameForecast,
              activityTitle: rest.restLabel,
            ),
          );
        }
        return child!;
      },
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 28,
                        horizontal: 20,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          idle
                              ? GestureDetector(
                                  onTap: () => _startFocus(ref),
                                  child: Text(
                                    phaseLabel,
                                    style: TextStyle(
                                      fontFamily: context.vintageSerifFont,
                                      fontFamilyFallback: kSerifFallback,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16,
                                      color: v.brass2,
                                    ),
                                  ),
                                )
                              : _PhaseLockInfo(
                                  phaseLabel: phaseLabel,
                                  timer: timer,
                                ),
                          const SizedBox(height: 18),
                          _FreezeGate(
                            builder: (BuildContext context, bool freezeEnabled) {
                              final bool frozen =
                                  forcedLockEndProtected ||
                                  (freezeEnabled &&
                                      !idle &&
                                      timer.remainingSec > 0 &&
                                      timer.remainingSec <= 120);
                              final Color dialColor = ringStyle.dialColor(
                                idle: idle,
                                frozen: frozen,
                                frozenColor: kFrozenColor,
                                idleColor: v.rule,
                              );
                              final Widget ring = SizedBox(
                                width: kDialSize,
                                height: kDialSize,
                                child: ProgressRing(
                                  progress: displayProgress,
                                  trackColor: v.rule,
                                  progressColor: dialColor,
                                  progressColorEnd: ringStyle.dialEndColor(
                                    idle: idle,
                                    frozen: frozen,
                                  ),
                                  strokeWidth: 14,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Text(
                                        formatMmSs(centerSeconds),
                                        style: TextStyle(
                                          fontFamily: context.vintageMonoFont,
                                          fontFeatures: const <FontFeature>[
                                            FontFeature.tabularFigures(),
                                          ],
                                          fontSize: 44,
                                          fontWeight: FontWeight.bold,
                                          color: forcedLockEndProtected
                                              ? ringStyle.color
                                              : (frozen ? kFrozenColor : v.ink),
                                        ),
                                      ),
                                      if (!idle)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 4,
                                          ),
                                          child: Text(
                                            t(
                                              '오늘 ${formatHm(timer.todayFocusSec)}',
                                              'Today ${formatHm(timer.todayFocusSec)}',
                                            ),
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: v.inkSoft,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              );
                              return forcedLockEndProtected
                                  ? Tooltip(
                                      message: t(
                                        '강제 잠금 타이머의 마지막 1/7 구간입니다. 중지하거나 건너뛸 수 없으며, 남은 시간이 끝나면 자동으로 풀립니다.',
                                        'Final one-seventh of the forced lock. Stop and skip are disabled; it unlocks automatically when the timer ends.',
                                      ),
                                      child: ring,
                                    )
                                  : ring;
                            },
                          ),
                          const SizedBox(height: 24),
                          idle
                              ? FilledButton(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: v.brass,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 40,
                                      vertical: 16,
                                    ),
                                  ),
                                  onPressed: () => _startFocus(ref),
                                  child: Text(
                                    t('집중 시작', 'Start focus'),
                                    style: const TextStyle(fontSize: 16),
                                  ),
                                )
                              : _StopControls(
                                  timer: timer,
                                  forcedLockEndProtected:
                                      forcedLockEndProtected,
                                  extraChildren: <Widget>[
                                  ],
                                ),
                          if (goal.isSet) ...<Widget>[
                            const SizedBox(height: 24),
                            _goalProgressCard(v, timer, goal),
                          ],
                          const SizedBox(height: 20),
                          TimerScheduleQuickAccess(
                            onOpenDurations: () =>
                                ref
                                        .read(
                                          settingsSectionRequestProvider
                                              .notifier,
                                        )
                                        .state =
                                    '타이머 & 목표',
                            onOpenLocks: () =>
                                ref
                                        .read(
                                          settingsSectionRequestProvider
                                              .notifier,
                                        )
                                        .state =
                                    '휴식 & 잠금',
                          ),
                          const SizedBox(height: 32),
                          Divider(color: v.rule),
                          const SizedBox(height: 16),
                          Text(
                            t('세션 길이', 'Session length'),
                            style: TextStyle(
                              fontFamily: context.vintageSerifFont,
                              fontFamilyFallback: kSerifFallback,
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: v.brass2,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            idle
                                ? t(
                                    '변경하면 다음 세션부터 바로 적용되고, 다음 실행 시에도 기억됩니다',
                                    'Changes apply from the next session, and are remembered next time too',
                                  )
                                : t(
                                    '진행 중인 세션에는 영향을 주지 않습니다',
                                    "Won't affect the session in progress",
                                  ),
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: <Widget>[
                              _presetChip(
                                context,
                                ref,
                                v,
                                '60 / 10',
                                60,
                                10,
                                durations,
                              ),
                              _presetChip(
                                context,
                                ref,
                                v,
                                '25 / 5',
                                25,
                                5,
                                durations,
                              ),
                              _presetChip(
                                context,
                                ref,
                                v,
                                '50 / 10',
                                50,
                                10,
                                durations,
                              ),
                              _presetChip(
                                context,
                                ref,
                                v,
                                '15 / 3',
                                15,
                                3,
                                durations,
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 24,
                            runSpacing: 12,
                            alignment: WrapAlignment.center,
                            children: <Widget>[
                              _stepper(
                                context,
                                v,
                                t('집중(분)', 'Focus (min)'),
                                durations.focusMin,
                                5,
                                180,
                                (int m) {
                                  ref
                                      .read(sessionDurationsProvider.notifier)
                                      .setFocusMinutes(m);
                                },
                              ),
                              _stepper(
                                context,
                                v,
                                t('휴식(분)', 'Break (min)'),
                                durations.breakMin,
                                1,
                                60,
                                (int m) {
                                  ref
                                      .read(sessionDurationsProvider.notifier)
                                      .setBreakMinutes(m);
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const Positioned(
                left: 16,
                right: 16,
                bottom: 12,
                child: FocusFensePromoCard(),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _goalProgressCard(VintageColors v, TimerState timer, DailyGoal goal) {
    final String tag = goal.tag!;
    final DateTime now = DateTime.now();
    final DateTime todayStart = DateTime(now.year, now.month, now.day);
    final DateTime weekStart = todayStart.subtract(
      Duration(days: now.weekday - 1),
    );
    final int liveSec =
        (timer.phase == TimerPhase.focusRunning &&
            timer.currentSessionTags.contains(tag))
        ? timer.elapsedSec
        : 0;

    return FutureBuilder<List<int>>(
      // Re-fetches from DB only when a session actually starts/stops (key
      // changes), not every tick — the live top-up below covers ticking.
      key: ValueKey<String>(
        'goal-$tag-${timer.phase}-${timer.currentSessionId}',
      ),
      future: Future.wait(<Future<int>>[
        SessionRepository.instance.tagFocusSecondsSince(tag, todayStart),
        SessionRepository.instance.tagFocusSecondsSince(tag, weekStart),
      ]),
      builder: (BuildContext context, AsyncSnapshot<List<int>> snapshot) {
        final int todayCompletedSec = snapshot.data?[0] ?? 0;
        final int weekCompletedSec = snapshot.data?[1] ?? 0;
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: v.paper,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: v.rule),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                t('목표 · $tag', 'Goal · $tag'),
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: v.ink,
                  fontSize: 13,
                ),
              ),
              if (goal.hasDailyTarget) ...<Widget>[
                const SizedBox(height: 10),
                _goalRow(
                  context,
                  v,
                  t('오늘', 'Today'),
                  todayCompletedSec + liveSec,
                  goal.targetMin * 60,
                ),
              ],
              if (goal.hasWeeklyTarget) ...<Widget>[
                const SizedBox(height: 10),
                _goalRow(
                  context,
                  v,
                  t('이번 주', 'This week'),
                  weekCompletedSec + liveSec,
                  goal.weeklyTargetMin * 60,
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _goalRow(
    BuildContext context,
    VintageColors v,
    String label,
    int doneSec,
    int targetSec,
  ) {
    final int remainingSec = (targetSec - doneSec).clamp(0, targetSec);
    final double frac = targetSec == 0
        ? 0
        : (doneSec / targetSec).clamp(0.0, 1.0);
    final bool achieved = doneSec >= targetSec;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                label,
                style: TextStyle(color: v.inkSoft, fontSize: 12),
              ),
            ),
            Text(
              '${formatHm(doneSec)} / ${formatHm(targetSec)}',
              style: TextStyle(
                fontFamily: context.vintageMonoFont,
                color: v.inkSoft,
                fontSize: 12,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: frac.clamp(0.02, 1.0),
            minHeight: 8,
            backgroundColor: v.rule,
            valueColor: AlwaysStoppedAnimation<Color>(
              achieved ? v.focusGreen : v.brass,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          achieved
              ? t('$label 목표 달성! 🎉', '$label goal achieved! 🎉')
              : t(
                  '더 필요한 시간 · ${formatHm(remainingSec)}',
                  'Time still needed · ${formatHm(remainingSec)}',
                ),
          style: TextStyle(
            fontSize: 11,
            color: achieved ? v.focusGreen : v.inkSoft,
          ),
        ),
      ],
    );
  }

  Future<void> _startFocus(WidgetRef ref) async {
    await ref.read(timerEngineProvider.notifier).startFocus();
  }

  Widget _presetChip(
    BuildContext context,
    WidgetRef ref,
    VintageColors v,
    String label,
    int focusMin,
    int breakMin,
    SessionDurations current,
  ) {
    final bool selected =
        current.focusMin == focusMin && current.breakMin == breakMin;
    // @design 2026-08-04: selectedColor used to be brass at 35% alpha over
    // the cream background — barely different from the unselected chip, so
    // "which preset is active" wasn't readable at a glance (found during a
    // UI review pass). Full-opacity brass fill + white label text on
    // selected gives the state real contrast; unselected keeps the quiet
    // outlined look.
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          color: selected ? v.paper : v.ink,
          fontWeight: selected ? FontWeight.w700 : FontWeight.normal,
        ),
      ),
      selected: selected,
      selectedColor: v.brass,
      backgroundColor: v.bg2,
      side: BorderSide(color: selected ? v.brass : v.rule),
      showCheckmark: false,
      onSelected: (_) {
        ref
            .read(sessionDurationsProvider.notifier)
            .setBoth(focusMinutes: focusMin, breakMinutes: breakMin);
      },
    );
  }

  Widget _stepper(
    BuildContext context,
    VintageColors v,
    String label,
    int value,
    int min,
    int max,
    ValueChanged<int> onChanged,
  ) {
    return Column(
      children: <Widget>[
        Text(label, style: TextStyle(fontSize: 12, color: v.inkSoft)),
        const SizedBox(height: 4),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.remove_circle_outline, size: 20),
              onPressed: value > min ? () => onChanged(value - 1) : null,
            ),
            SizedBox(
              width: 32,
              child: Text(
                '$value',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: context.vintageMonoFont,
                  color: v.ink,
                  fontSize: 15,
                ),
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add_circle_outline, size: 20),
              onPressed: value < max ? () => onChanged(value + 1) : null,
            ),
          ],
        ),
      ],
    );
  }
}

/// [SettingsService.kFreezeLastTwoMinutesEnabled]를 한 번 로드해 [builder]에
/// 넘겨주는 얇은 래퍼 — 다이얼 색 고정과 "+25분" 버튼 두 곳에서 각각 독립적으로
/// 쓴다(설정 변경은 드물고, 이 탭의 다른 토글들도 각자 자기 자리에서 로드하는
/// 관례를 그대로 따름 — 예: [_StopControlsState]의 strict lock 로드).
class _FreezeGate extends StatefulWidget {
  const _FreezeGate({required this.builder});

  final Widget Function(BuildContext context, bool freezeEnabled) builder;

  @override
  State<_FreezeGate> createState() => _FreezeGateState();
}

class _FreezeGateState extends State<_FreezeGate> {
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    SettingsService.instance
        .getBool(SettingsService.kFreezeLastTwoMinutesEnabled, false)
        .then((bool v) {
          if (mounted) setState(() => _enabled = v);
        });
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _enabled);
}

/// 중지/건너뛰기 버튼 행 — 강제 잠금(kBreakStrictLockEnabled)이 켜져 있고 남은
/// 시간이 2분 이하일 때는 [ConfirmGuardButton]으로 감싸 한 번 더 눌러야 실제로
/// 멈추게 한다 (2026-08-19 user request: "1-2분 남았을 경우에는 취소 및 정지가
/// 어렵게, 우발적 정지가 lock 강제휴식모드 활성화 되었을때 되지 않게"). 이
/// 시점에 중지하면 다음 휴식(강제 잠금)을 통째로 회피하게 되는 게 핵심 위험이라,
/// focusRunning의 중지와 breakRunning의 건너뛰기 둘 다 같은 조건으로 감쌌다.
class _StopControls extends ConsumerStatefulWidget {
  const _StopControls({
    required this.timer,
    required this.forcedLockEndProtected,
    required this.extraChildren,
  });

  final TimerState timer;
  final bool forcedLockEndProtected;
  final List<Widget> extraChildren;

  @override
  ConsumerState<_StopControls> createState() => _StopControlsState();
}

class _StopControlsState extends ConsumerState<_StopControls> {
  bool? _strictLockEnabled;

  @override
  void initState() {
    super.initState();
    SettingsService.instance
        .getBool(SettingsService.kBreakStrictLockEnabled, false)
        .then((bool v) {
          if (mounted) setState(() => _strictLockEnabled = v);
        });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final TimerState timer = widget.timer;
    final bool endProtected = widget.forcedLockEndProtected;
    final bool guarded =
        (_strictLockEnabled ?? false) &&
        timer.remainingSec > 0 &&
        timer.remainingSec <= 120;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ConfirmGuardButton(
          guarded: guarded,
          actionName: 'timer-stop',
          diagnosticContext: TimerStopDiagnosticContext(
            phase: timer.phase.name,
            remainingSec: timer.remainingSec,
            sessionId: timer.currentSessionId,
            endProtected: endProtected,
          ),
          armedLabel: t('다시 눌러 중지', 'Tap again to stop'),
          onConfirmed: () {},
          onConfirmedWithDiagnosticId: (String id) => ref
              .read(timerEngineProvider.notifier)
              .stopToIdle(suppressAutoStart: true, diagnosticId: id),
          builder: (BuildContext context, bool armed, VoidCallback onPressed) =>
              Tooltip(
                message: endProtected
                    ? t(
                        '마지막 1/7 구간에는 강제 잠금 타이머를 중단할 수 없습니다.',
                        'You cannot stop a forced lock during its final one-seventh.',
                      )
                    : '',
                child: OutlinedButton(
                  onPressed: endProtected ? null : onPressed,
                  style: armed
                      ? OutlinedButton.styleFrom(foregroundColor: Colors.red)
                      : null,
                  child: Text(
                    endProtected
                        ? t('잠금 종료까지 중단 불가', 'Locked until timer ends')
                        : armed
                        ? t('다시 누르면 중지', 'Tap again to stop')
                        : t('중지', 'Stop'),
                  ),
                ),
              ),
        ),
        if (timer.phase == TimerPhase.breakRunning) ...<Widget>[
          const SizedBox(width: 12),
          ConfirmGuardButton(
            guarded: guarded,
            actionName: 'break-skip',
            diagnosticContext: TimerStopDiagnosticContext(
              phase: timer.phase.name,
              remainingSec: timer.remainingSec,
              sessionId: timer.currentSessionId,
              endProtected: endProtected,
            ),
            armedLabel: t('다시 눌러 휴식 건너뛰기', 'Tap again to skip the break'),
            onConfirmed: () =>
                ref.read(timerEngineProvider.notifier).skipBreak(),
            builder:
                (
                  BuildContext context,
                  bool armed,
                  VoidCallback onPressed,
                ) => Tooltip(
                  message: endProtected
                      ? t(
                          '마지막 1/7 구간에는 강제 잠금 휴식을 취소할 수 없습니다.',
                          'You cannot cancel a forced lock during its final one-seventh.',
                        )
                      : '',
                  child: OutlinedButton(
                    onPressed: endProtected ? null : onPressed,
                    style: armed
                        ? OutlinedButton.styleFrom(foregroundColor: Colors.red)
                        : null,
                    child: Text(
                      endProtected
                          ? t('잠금 종료까지 취소 불가', 'Locked until timer ends')
                          : armed
                          ? t('다시 누르면 건너뛰기', 'Tap again to skip')
                          : t('건너뛰고 집중 시작', 'Skip & start focus'),
                    ),
                  ),
                ),
          ),
        ],
        ...widget.extraChildren,
      ],
    );
  }
}

/// "집중 중"/"휴식 중" 라벨 옆의 잠금-설명 팝오버 (2026-07-31 user request: "타이머
/// 옆에 강제 모드인지, 강제 lock인지에 대한 description을... 마우스를 올리면
/// 그라데이션과 함께 샤르륵... 그거를 누르면 설정에 그 섹션이 열리기를 원해"). Hover
/// reveals what will actually happen (locked or not) and why, based on the
/// same settings [TimerEngine] itself reads to decide — see
/// SettingsService.kLockFeatureDisabled/kBreakStrictLockEnabled and
/// TimerEngine._shouldStrictLockNow(). Tapping it fires
/// [settingsSectionRequestProvider] to jump straight to 설정 > 휴식 & 잠금.
class _PhaseLockInfo extends ConsumerStatefulWidget {
  const _PhaseLockInfo({required this.phaseLabel, required this.timer});

  final String phaseLabel;
  final TimerState timer;

  @override
  ConsumerState<_PhaseLockInfo> createState() => _PhaseLockInfoState();
}

class _PhaseLockInfoState extends ConsumerState<_PhaseLockInfo> {
  bool _hovering = false;
  bool? _lockFeatureDisabled;
  bool? _strictLockEnabled;

  void _loadLockInfoOnce() {
    if (_lockFeatureDisabled != null) {
      return; // already loaded, settings rarely change mid-hover
    }
    final SettingsService s = SettingsService.instance;
    Future.wait(<Future<bool>>[
      s.getBool(SettingsService.kLockFeatureDisabled, false),
      s.getBool(SettingsService.kBreakStrictLockEnabled, false),
    ]).then((List<bool> results) {
      if (!mounted) return;
      setState(() {
        _lockFeatureDisabled = results[0];
        _strictLockEnabled = results[1];
      });
    });
  }

  /// What will actually happen — mirrors the exact precedence TimerEngine
  /// itself uses (kLockFeatureDisabled beats everything, then a scheduled/
  /// labeled break always locks regardless of the strict-lock toggle, then
  /// the toggle itself) so this popover can never claim something the timer
  /// won't actually do.
  (String emoji, String headline, String detail) _description() {
    final bool disabled = _lockFeatureDisabled ?? false;
    final String? label = widget.timer.blockReasonLabel;
    if (disabled) {
      return (
        '🔓',
        t('지금은 잠금 기능이 꺼져 있어요', 'Locking is turned off right now'),
        t(
          '설정에서 "잠금 기능 전체 일시 중지"가 켜져 있어, 휴식 시간이 와도 화면과 키보드는 잠기지 않아요.',
          'Because "Pause all locking" is on in Settings, the screen and keyboard won\'t lock even when a break starts.',
        ),
      );
    }
    if (label != null) {
      return (
        '🔒',
        t(
          '"$label" 규칙의 강제 잠금이에요',
          'This is a forced lock from the "$label" rule',
        ),
        t(
          '이 휴식은 일정 잠금 규칙으로 지정되어, 강제 잠금 설정과 무관하게 키보드 입력이 차단되고 화면이 잠깁니다.',
          'This break is set by a scheduled lock rule, so keyboard input is blocked and the screen locks regardless of the strict-lock setting.',
        ),
      );
    }
    if (widget.timer.phase == TimerPhase.breakRunning) {
      final bool strict = _strictLockEnabled ?? false;
      return strict
          ? (
              '🔒',
              t('지금 강제 잠금이 걸린 휴식이에요', 'This break has a strict lock right now'),
              t(
                '휴식이 끝날 때까지 키보드 입력이 차단되고 화면이 잠깁니다.',
                'Keyboard input is blocked and the screen locks until the break ends.',
              ),
            )
          : (
              '☕',
              t('잠금 없는 휴식이에요', 'This is an unlocked break'),
              t(
                '그냥 알림으로만 쉬는 시간을 알려드려요 — 컴퓨터는 자유롭게 쓸 수 있어요.',
                "You'll just get a notification for break time — the computer stays free to use.",
              ),
            );
    }
    // focusRunning: describe what the NEXT break will do.
    final bool strict = _strictLockEnabled ?? false;
    return strict
        ? (
            '🔒',
            t('다음 휴식엔 강제 잠금이 걸려요', 'The next break will have a strict lock'),
            t(
              '집중이 끝나고 휴식이 시작되면 키보드 입력이 차단되고 화면이 잠깁니다.',
              'When focus ends and the break starts, keyboard input is blocked and the screen locks.',
            ),
          )
        : (
            '☕',
            t('다음 휴식엔 잠금이 없어요', 'The next break has no lock'),
            t(
              '집중이 끝나면 알림만 오고, 컴퓨터는 계속 자유롭게 쓸 수 있어요.',
              'When focus ends you just get a notification — the computer stays free to use.',
            ),
          );
  }

  @override
  Widget build(BuildContext context) {
    final v = context.vintage;
    final (String emoji, String headline, String detail) = _description();

    return MouseRegion(
      onEnter: (_) {
        setState(() => _hovering = true);
        _loadLockInfoOnce();
      },
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        onTap: () =>
            ref.read(settingsSectionRequestProvider.notifier).state = '휴식 & 잠금',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              widget.phaseLabel,
              style: TextStyle(
                fontFamily: context.vintageSerifFont,
                fontFamilyFallback: kSerifFallback,
                fontWeight: FontWeight.bold,
                fontSize: 16,
                color: v.brass2,
              ),
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut,
              alignment: Alignment.topCenter,
              child: !_hovering
                  ? const SizedBox(width: double.infinity, height: 0)
                  : Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: AnimatedOpacity(
                        opacity: _hovering ? 1 : 0,
                        duration: const Duration(milliseconds: 220),
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 340),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: <Color>[v.paper, v.bg2],
                            ),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: v.rule),
                            boxShadow: <BoxShadow>[
                              BoxShadow(
                                color: v.ink.withValues(alpha: 0.08),
                                blurRadius: 10,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Text(
                                    emoji,
                                    style: const TextStyle(fontSize: 14),
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      headline,
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                        color: v.ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                detail,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: v.inkSoft,
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '눌러서 설정 > 휴식 & 잠금 열기 →',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: v.brass2,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
