import 'package:flutter/material.dart';

import '../services/i18n_service.dart';
import '../theme/vintage_theme.dart';

/// One-tap routes from the timer home to the two groups that define when a
/// session starts and when scheduled/sleep locks apply.
class TimerScheduleQuickAccess extends StatelessWidget {
  const TimerScheduleQuickAccess({
    super.key,
    required this.onOpenDurations,
    required this.onOpenLocks,
  });

  final VoidCallback onOpenDurations;
  final VoidCallback onOpenLocks;

  @override
  Widget build(BuildContext context) {
    final VintageColors colors = context.vintage;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.paper,
        border: Border.all(color: colors.rule),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            t('일정과 잠금 빠른 설정', 'Schedule and lock quick access'),
            style: TextStyle(
              color: colors.ink,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            t(
              '기본 시간 변경은 다음 세션부터 적용되고, 진행 중인 세션 길이는 유지됩니다. 시간대 일정은 새 세션 시작 때 기본값보다 우선합니다.',
              'Duration changes apply to the next session; a running session keeps its length. A matching time-slot rule takes priority at the next start.',
            ),
            style: TextStyle(color: colors.inkSoft, fontSize: 11),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: onOpenDurations,
                icon: const Icon(Icons.schedule, size: 16),
                label: Text(t('기본 시간·시간대 일정', 'Defaults and time slots')),
              ),
              OutlinedButton.icon(
                onPressed: onOpenLocks,
                icon: const Icon(Icons.bedtime_outlined, size: 16),
                label: Text(t('야간·기상 잠금 일정', 'Night and wake schedules')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
