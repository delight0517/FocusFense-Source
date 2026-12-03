import 'package:flutter/material.dart';
import '../services/i18n_service.dart';

/// Visible at rest, so an idle mini timer explains why time is not counting.
class MiniTimerIdleStatus extends StatelessWidget {
  const MiniTimerIdleStatus({
    super.key,
    required this.gameRestActive,
    required this.manualStop,
    required this.onStart,
    this.color = Colors.white,
    this.restLabel,
    this.restElapsedSec = 0,
  });
  final bool gameRestActive;
  final bool manualStop;
  final VoidCallback onStart;
  final Color color;
  final String? restLabel;
  final int restElapsedSec;

  @override
  Widget build(BuildContext context) {
    final title = gameRestActive
        ? (restLabel ?? t('게임 중', 'Gaming'))
        : manualStop
        ? t('중지됨', 'Stopped')
        : t('작업 감지 대기', 'Waiting for work');
    final detail = gameRestActive
        ? '${t('쉬는 활동', 'Rest activity')} ${restElapsedSec ~/ 60}:${(restElapsedSec % 60).toString().padLeft(2, '0')}\n${t('작업으로 돌아오면 집중 재개', 'Focus resumes when work returns')}'
        : manualStop
        ? t('▶ 눌러 집중 시작', 'Press ▶ to start focus')
        : t('작업을 감지하면 시작', 'Starts when work is detected');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: color,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          detail,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: color.withValues(alpha: 0.85),
            fontSize: 9.5,
            height: 1.25,
          ),
        ),
        if (!gameRestActive)
          SizedBox(
            height: 28,
            child: IconButton(
              padding: EdgeInsets.zero,
              alignment: Alignment.centerLeft,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              tooltip: t('집중 시작', 'Start focus'),
              onPressed: onStart,
              icon: Icon(Icons.play_arrow, size: 22, color: color),
            ),
          ),
      ],
    );
  }
}
