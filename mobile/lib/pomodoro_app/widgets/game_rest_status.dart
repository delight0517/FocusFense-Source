import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';

import '../models/game_rest_forecast.dart';
import '../utils/time_format.dart';

/// Game allowance presentation only. It never starts/stops the timer engine.
class GameRestStatus extends StatefulWidget {
  const GameRestStatus({
    super.key,
    required this.elapsedSeconds,
    this.activityActive = true,
    this.remainingSeconds = 0,
    this.forecast,
    this.activityTitle,
    this.compact = true,
    this.clock,
  });

  final int elapsedSeconds;
  final bool activityActive;
  final int remainingSeconds;
  final GameRestForecast? forecast;
  final String? activityTitle;
  final bool compact;
  final DateTime Function()? clock;

  @override
  State<GameRestStatus> createState() => _GameRestStatusState();
}

class _GameRestStatusState extends State<GameRestStatus> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _syncTick();
  }

  @override
  void didUpdateWidget(covariant GameRestStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTick();
  }

  void _syncTick() {
    if (widget.activityActive && widget.forecast != null) {
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.activityActive;
    final forecast = widget.forecast;
    final now = (widget.clock ?? DateTime.now)();
    final gameRemaining = forecast?.remainingAt(now);
    final end = forecast?.endsAt.toLocal();
    final endLabel = end == null
        ? null
        : '${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}';

    final String top;
    final String middle;
    final String sub;
    final String bottom;

    if (active && forecast != null) {
      top = '${forecast.title} · 휴식';
      middle = formatMmSs(gameRemaining ?? 0);
      sub = '$endLabel 종료 예정';
      bottom = 'FocusFense 기준 · 계속 이용할 경우';
    } else if (active) {
      top = '${widget.activityTitle ?? '게임'} · 휴식';
      middle = '종료 정보 확인 중';
      sub = '${formatMmSs(widget.elapsedSeconds)} 이용 중';
      bottom = 'FocusFense 정책을 확인하고 있습니다';
    } else {
      top = '휴식 중 · 작업 시작 대기';
      middle = formatMmSs(
        widget.remainingSeconds > 0
            ? widget.remainingSeconds
            : widget.elapsedSeconds,
      );
      sub = '설정된 휴식까지 남은 시간';
      bottom = widget.remainingSeconds > 0
          ? '휴식이 끝나면 다음 작업이 시작됩니다'
          : '최소 휴식 시간이 지났습니다';
    }

    return Material(
      color: const Color(0xFF145A55),
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        width: widget.compact ? 200 : 360,
        height: widget.compact ? 96 : 190,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              top,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.9),
                fontSize: widget.compact ? 11 : 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(
              middle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white,
                fontSize: widget.compact ? 24 : 40,
                fontWeight: FontWeight.bold,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Text(
              sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.85),
                fontSize: widget.compact ? 10.5 : 14,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (active && widget.remainingSeconds > 0 && !widget.compact)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '포모도로 휴식 남은 시간: ${formatMmSs(widget.remainingSeconds)}',
                  style: TextStyle(
                    color: const Color(0xFFFFD54F),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            Text(
              bottom,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.75),
                fontSize: widget.compact ? 9.5 : 12,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
