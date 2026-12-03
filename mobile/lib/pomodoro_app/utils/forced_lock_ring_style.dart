import 'package:flutter/material.dart';

import '../services/timer_engine.dart';
import '../services/forced_lock_end_policy.dart';
import '../theme/vintage_theme.dart';

/// One visual contract for the Pomodoro countdown rings in full, header,
/// and compact-widget layouts.
class ForcedLockRingStyle {
  const ForcedLockRingStyle({
    required this.color,
    required this.endColor,
    required this.protectedEnd,
    this.finalFocusWindow = false,
  });

  static const String contractId = 'focus-ring-final-seventh/v3';
  static const Color protectedEndColor = Color(0xFF242424);

  final Color color;
  final Color? endColor;
  final bool protectedEnd;
  // Contract focus-ring-final-seventh/v3: focus end also protects manual
  // actions, independently of the following break's OS lock policy.
  final bool finalFocusWindow;

  /// Resolves the exact paint color used by the main timer dial. Keeping the
  /// protected-end decision here prevents a screen from recomputing phase
  /// colors and bypassing the shared gray policy.
  Color dialColor({
    required bool idle,
    required bool frozen,
    required Color frozenColor,
    required Color idleColor,
  }) {
    if (protectedEnd || finalFocusWindow) return color;
    if (frozen) return frozenColor;
    return idle ? idleColor : color;
  }

  Color? dialEndColor({required bool idle, required bool frozen}) =>
      idle || frozen ? null : endColor;

  factory ForcedLockRingStyle.forTimer(TimerState timer, VintageColors colors) {
    final protectedEnd = timer.manualActionsProtected;
    final finalFocusWindow =
        timer.phase == TimerPhase.focusRunning &&
        isFinalOneSeventhWindow(
          totalSec: timer.totalSec,
          remainingSec: timer.remainingSec,
        );
    if (protectedEnd || finalFocusWindow) {
      return ForcedLockRingStyle(
        color: protectedEndColor,
        endColor: null,
        protectedEnd: protectedEnd,
        finalFocusWindow: finalFocusWindow,
      );
    }
    final isBreak = timer.phase == TimerPhase.breakRunning;
    return ForcedLockRingStyle(
      color: isBreak ? colors.breakRed : colors.focusGreen,
      endColor: isBreak ? colors.breakRed2 : null,
      protectedEnd: false,
    );
  }
}
