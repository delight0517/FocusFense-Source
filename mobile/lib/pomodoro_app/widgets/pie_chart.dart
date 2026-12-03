import 'dart:math' as math;
import 'package:flutter/material.dart';

/// A dependency-free pie chart drawn with [CustomPainter], matching the
/// hand-rolled [ProgressRing] used elsewhere in the app (no chart package).
class PieChart extends StatelessWidget {
  const PieChart({
    super.key,
    required this.values,
    required this.colors,
    this.size = 160,
    this.strokeGap = 1.5,
  });

  /// Slice values in the same order as [colors]. Zero-sum renders an empty
  /// ring in [trackColor].
  final List<double> values;
  final List<Color> colors;
  final double size;
  final double strokeGap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _PieChartPainter(values: values, colors: colors, strokeGap: strokeGap),
      ),
    );
  }
}

class _PieChartPainter extends CustomPainter {
  _PieChartPainter({required this.values, required this.colors, required this.strokeGap});

  final List<double> values;
  final List<Color> colors;
  final double strokeGap;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = Offset(size.width / 2, size.height / 2);
    final double radius = math.min(size.width, size.height) / 2;
    final Rect rect = Rect.fromCircle(center: center, radius: radius);
    final double total = values.fold(0.0, (double a, double b) => a + b);

    if (total <= 0) {
      final Paint empty = Paint()
        ..color = colors.isNotEmpty ? colors.first.withValues(alpha: 0.15) : Colors.grey.withValues(alpha: 0.15)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 18;
      canvas.drawArc(rect, 0, 2 * math.pi, false, empty);
      return;
    }

    double startAngle = -math.pi / 2;
    for (int i = 0; i < values.length; i++) {
      final double sweep = (values[i] / total) * 2 * math.pi;
      if (sweep <= 0) continue;
      final Paint paint = Paint()
        ..color = colors[i % colors.length]
        ..style = PaintingStyle.fill;
      final double gap = strokeGap / radius;
      canvas.drawArc(rect, startAngle + gap, math.max(sweep - gap * 2, 0), true, paint);
      startAngle += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter oldDelegate) {
    return oldDelegate.values != values || oldDelegate.colors != colors;
  }
}
