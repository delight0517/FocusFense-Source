import 'dart:math' as math;
import 'package:flutter/material.dart';

/// A dependency-free circular progress ring drawn with [CustomPainter].
/// Sweeps clockwise starting at 12 o'clock. Used by both widget-mode
/// (small, compact) and break-mode (large, thick) to visualize
/// elapsed/remaining time alongside the mm:ss digits.
class ProgressRing extends StatelessWidget {
  const ProgressRing({
    super.key,
    required this.progress,
    required this.trackColor,
    required this.progressColor,
    this.progressColorEnd,
    this.strokeWidth = 8,
    this.child,
  });

  /// 0.0 (just started) .. 1.0 (complete).
  final double progress;
  final Color trackColor;
  final Color progressColor;
  final Color? progressColorEnd;
  final double strokeWidth;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _ProgressRingPainter(
        progress: progress.clamp(0.0, 1.0),
        trackColor: trackColor,
        progressColor: progressColor,
        progressColorEnd: progressColorEnd,
        strokeWidth: strokeWidth,
      ),
      child: child == null
          ? null
          : Center(child: child),
    );
  }
}

class _ProgressRingPainter extends CustomPainter {
  _ProgressRingPainter({
    required this.progress,
    required this.trackColor,
    required this.progressColor,
    required this.progressColorEnd,
    required this.strokeWidth,
  });

  final double progress;
  final Color trackColor;
  final Color progressColor;
  final Color? progressColorEnd;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = Offset(size.width / 2, size.height / 2);
    final double radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final Rect rect = Rect.fromCircle(center: center, radius: radius);

    final Paint trackPaint = Paint()
      ..isAntiAlias = true
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, 0, 2 * math.pi, false, trackPaint);

    if (progress <= 0) return;

    final Paint progressPaint = Paint()
      ..isAntiAlias = true
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    if (progressColorEnd != null) {
      progressPaint.shader = SweepGradient(
        startAngle: -math.pi / 2,
        endAngle: -math.pi / 2 + 2 * math.pi,
        colors: <Color>[progressColor, progressColorEnd!],
        transform: const GradientRotation(-math.pi / 2),
      ).createShader(rect);
    } else {
      progressPaint.color = progressColor;
    }

    const double startAngle = -math.pi / 2; // 12 o'clock
    final double sweepAngle = 2 * math.pi * progress;
    canvas.drawArc(rect, startAngle, sweepAngle, false, progressPaint);
  }

  @override
  bool shouldRepaint(covariant _ProgressRingPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.trackColor != trackColor ||
        oldDelegate.progressColor != progressColor ||
        oldDelegate.progressColorEnd != progressColorEnd ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}
