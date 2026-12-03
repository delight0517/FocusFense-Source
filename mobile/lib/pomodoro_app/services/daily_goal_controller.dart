import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'session_repository.dart';
import 'settings_service.dart';

/// "오늘/이번 주 목표": a tag-scoped daily AND weekly minute target (e.g. "3D
/// 작업" 하루 3시간 + 일주일 15시간) — set once in 설정 or via [setGoal], then read
/// by 타이머 tab to show progress toward both. Only sessions tagged with
/// [tag] count, by design: time spent under a different tag (or untagged)
/// is real focus time but deliberately doesn't pad this specific goal.
class DailyGoal {
  const DailyGoal({this.tag, this.targetMin = 0, this.weeklyTargetMin = 0});
  final String? tag;
  final int targetMin;
  final int weeklyTargetMin;

  bool get isSet => tag != null && tag!.isNotEmpty && (targetMin > 0 || weeklyTargetMin > 0);
  bool get hasDailyTarget => isSet && targetMin > 0;
  bool get hasWeeklyTarget => isSet && weeklyTargetMin > 0;
}

class DailyGoalController extends StateNotifier<DailyGoal> {
  DailyGoalController() : super(const DailyGoal()) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    final String? tag = await _settings.getString(SettingsService.kDailyGoalTag);
    final int targetMin = await _settings.getInt(SettingsService.kDailyGoalMin, 0);
    final int weeklyTargetMin = await _settings.getInt(SettingsService.kWeeklyGoalMin, 0);
    state = DailyGoal(
      tag: (tag == null || tag.isEmpty) ? null : tag,
      targetMin: targetMin,
      weeklyTargetMin: weeklyTargetMin,
    );
  }

  Future<void> setGoal({required String tag, required int targetMin, required int weeklyTargetMin}) async {
    final String trimmed = tag.trim();
    state = DailyGoal(
      tag: trimmed.isEmpty ? null : trimmed,
      targetMin: targetMin.clamp(0, 24 * 60),
      weeklyTargetMin: weeklyTargetMin.clamp(0, 7 * 24 * 60),
    );
    await _settings.setString(SettingsService.kDailyGoalTag, trimmed);
    await _settings.setInt(SettingsService.kDailyGoalMin, state.targetMin);
    await _settings.setInt(SettingsService.kWeeklyGoalMin, state.weeklyTargetMin);
  }

  Future<void> clearGoal() async {
    state = const DailyGoal();
    await _settings.setString(SettingsService.kDailyGoalTag, '');
    await _settings.setInt(SettingsService.kDailyGoalMin, 0);
    await _settings.setInt(SettingsService.kWeeklyGoalMin, 0);
  }
}

final StateNotifierProvider<DailyGoalController, DailyGoal> dailyGoalProvider =
    StateNotifierProvider<DailyGoalController, DailyGoal>((Ref ref) => DailyGoalController());

/// Today's accumulated seconds under the goal's tag (completed/interrupted
/// sessions only — the caller adds the currently-running session's live
/// elapsed time on top of this if it matches the goal tag).
final FutureProviderFamily<int, String> dailyGoalTagSecondsTodayProvider =
    FutureProvider.family<int, String>((Ref ref, String tag) async {
  final DateTime now = DateTime.now();
  final DateTime start = DateTime(now.year, now.month, now.day);
  return SessionRepository.instance.tagFocusSecondsSince(tag, start);
});

/// Same idea but since the start of this ISO week (Monday) — backs the
/// weekly half of the goal card.
final FutureProviderFamily<int, String> weeklyGoalTagSecondsProvider =
    FutureProvider.family<int, String>((Ref ref, String tag) async {
  final DateTime now = DateTime.now();
  final DateTime todayStart = DateTime(now.year, now.month, now.day);
  final DateTime weekStart = todayStart.subtract(Duration(days: now.weekday - 1));
  return SessionRepository.instance.tagFocusSecondsSince(tag, weekStart);
});
