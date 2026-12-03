// Visual mapping for Adaptive Usage-Based UI emphasis steps (0..3). Pure
// size/weight deltas on top of the existing vintage tokens — never new
// colors, so a "growing" item reads as the same paper card getting more
// attention, not a different UI paradigm. See usage_tracker_engine.dart for
// where the step number comes from.

import 'package:flutter/material.dart';

import 'vintage_theme.dart';

class VintageEmphasis {
  const VintageEmphasis._();

  static const List<double> _fontDelta = <double>[0.0, 1.0, 2.0, 3.0];
  static const List<double> _iconDelta = <double>[0.0, 2.0, 4.0, 6.0];
  static const List<double> _paddingDelta = <double>[0.0, 2.0, 4.0, 6.0];

  static double fontSize(double base, int step) => base + _fontDelta[step.clamp(0, 3)];
  static double iconSize(double base, int step) => base + _iconDelta[step.clamp(0, 3)];
  static double paddingDelta(int step) => _paddingDelta[step.clamp(0, 3)];

  static FontWeight weightFor(int step) => step >= 3 ? FontWeight.w900 : FontWeight.bold;

  /// Generic whole-subtree shrink/grow for composed widgets we can't reach
  /// inside of (a Switch, a Slider, a whole editor widget) — used by
  /// AdaptiveInlinePanel items instead of the font/icon-specific deltas
  /// above, which only apply where we control the Text/Icon directly.
  static const List<double> _scale = <double>[0.85, 0.92, 1.0, 1.06];
  static double scale(int step) => _scale[step.clamp(0, 3)];

  /// Untouched (step 0) inline controls fade slightly in addition to
  /// shrinking, so "minimized" reads as visually de-emphasized, not just
  /// smaller — still fully visible/tappable, never fully hidden.
  static double fadedOpacity(int step) => step == 0 ? 0.55 : 1.0;

  static BoxShadow? cardShadow(VintageColors v, int step) {
    if (step < 2) return null;
    return BoxShadow(color: v.brass.withValues(alpha: 0.15), blurRadius: 6, offset: const Offset(0, 2));
  }
}
