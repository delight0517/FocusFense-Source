import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_settings_controller.dart';
import '../services/session_duration_controller.dart';
import '../theme/vintage_theme.dart';
import 'class_lock_preparation_editor.dart';
import 'duration_override_editor.dart';
import 'scheduled_break_editor.dart';
import 'wake_lock_editor.dart';

/// A single, plain-language entry point for the schedules that affect the
/// Pomodoro timer. Editors still write through their existing services.
class PomodoroScheduleOverview extends ConsumerWidget {
  const PomodoroScheduleOverview({super.key, required this.onShowAllSettings});

  final VoidCallback onShowAllSettings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final VintageColors colors = context.vintage;
    final durations = ref.watch(sessionDurationsProvider);

    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 12, 10),
          child: Row(
            children: <Widget>[
              Icon(Icons.calendar_month_outlined, color: colors.brass2),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  '타이머와 수업 일정',
                  style: TextStyle(
                    color: colors.ink,
                    fontWeight: FontWeight.w700,
                    fontSize: 17,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: onShowAllSettings,
                icon: const Icon(Icons.tune, size: 16),
                label: const Text('전체 설정'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 22),
            children: <Widget>[
              _ScheduleCard(
                icon: Icons.wb_twilight_outlined,
                title: '아침 기상 후 컴퓨터 차단',
                description:
                    '기상 신호가 확인되면 설정한 시간 동안 포모도로를 멈추고 컴퓨터 사용을 차단합니다. 설정한 하루 종료 시각이 더 빠르면 그때까지만 적용됩니다.',
                child: const WakeLockEditor(),
              ),
              _ScheduleCard(
                icon: Icons.timer_outlined,
                title: '평소 기본 포모도로',
                description:
                    '별도 시간대 일정이 없는 때 사용하는 한 번의 집중 시간과 그 뒤 휴식 시간입니다. 바꾸면 다음 세션부터 적용됩니다.',
                child: Column(
                  children: <Widget>[
                    _DurationSlider(
                      label: '한 번에 집중할 시간',
                      value: durations.focusMin,
                      min: 5,
                      max: 90,
                      divisions: 85,
                      onChanged: ref
                          .read(sessionDurationsProvider.notifier)
                          .setFocusMinutes,
                    ),
                    _DurationSlider(
                      label: '집중 뒤 쉴 시간',
                      value: durations.breakMin,
                      min: 1,
                      max: 30,
                      divisions: 29,
                      onChanged: ref
                          .read(sessionDurationsProvider.notifier)
                          .setBreakMinutes,
                    ),
                  ],
                ),
              ),
              _ScheduleCard(
                icon: Icons.access_time,
                title: '요일·시간대별 포모도로',
                description:
                    '정해 둔 요일과 시간에는 그 일정의 집중·휴식 길이를 사용합니다. 등록하지 않은 시간은 위 기본 포모도로를 따릅니다.',
                child: const DurationOverrideEditor(),
              ),
              _ScheduleCard(
                icon: Icons.school_outlined,
                title: '수업 알리미 일정',
                description:
                    '연결된 수업 시간에 맞춰 타이머 시작·잠금 예외가 적용됩니다. 수업 이름은 연결된 일정 데이터가 제공하지 않아 날짜와 시간으로 표시합니다.',
                child: const ClassLockPreparationEditor(),
              ),
              _ScheduleCard(
                icon: Icons.nightlight_outlined,
                title: '밤중·정기 잠금 시간표',
                description: '매일 또는 지정한 요일의 잠금 일정을 확인하고 수정합니다.',
                child: const ScheduledBreakEditor(),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ScheduleCard extends StatelessWidget {
  const _ScheduleCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String description;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final VintageColors colors = context.vintage;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: colors.paper,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.rule),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(icon, size: 19, color: colors.brass2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      color: colors.ink,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              description,
              style: TextStyle(color: colors.inkSoft, fontSize: 11),
            ),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}

class _DurationSlider extends StatelessWidget {
  const _DurationSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final String label;
  final int value;
  final int min;
  final int max;
  final int divisions;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final VintageColors colors = context.vintage;
    final int safeValue = value.clamp(min, max);
    return Column(
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(label, style: TextStyle(color: colors.ink)),
            ),
            Text(
              '$safeValue분',
              style: TextStyle(
                color: colors.brass2,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        Slider(
          value: safeValue.toDouble(),
          min: min.toDouble(),
          max: max.toDouble(),
          divisions: divisions,
          label: '$safeValue분',
          onChanged: (double next) => onChanged(next.round()),
        ),
      ],
    );
  }
}
