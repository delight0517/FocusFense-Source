import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'daily_goal_controller.dart';
import 'session_repository.dart';
import 'settings_service.dart';

/// "게임 보상 모드" 지갑 상태 — 오늘/이번 주 목표를 달성하면 [DailyGoalController]의
/// 태그를 기준으로 게임 이용권(초)을 적립해준다. 실제 앱 차단/해제는
/// GameSessionWatcher가 6VPN에 요청하고, 여기서는 "지금 몇 초 남았는지 / 오늘 더
/// 쓸 수 있는지"만 계산한다. 설정 UI는 분 단위로 보여주지만 내부 저장/소모는
/// 초 단위로 해서 짧은 폴링 tick마다 반올림 오차가 쌓이지 않게 한다.
class GameRewardConfig {
  const GameRewardConfig({
    this.enabled = false,
    this.dailyRewardMin = 60,
    this.weeklyBonusMin = 0,
    this.maxBankMin = 300,
    this.dailyCapMin = 180,
    this.exeNames = const <String>[],
  });
  final bool enabled;
  final int dailyRewardMin;
  final int weeklyBonusMin;
  final int maxBankMin;
  final int dailyCapMin;
  final List<String> exeNames;

  int get maxBankSec => maxBankMin * 60;
  int get dailyCapSec => dailyCapMin * 60;
}

class GameRewardWallet {
  const GameRewardWallet({
    required this.bankSec,
    required this.usedTodaySec,
    required this.todayGoalMet,
    required this.weeklyGoalMet,
  });
  final int bankSec;
  final int usedTodaySec;
  final bool todayGoalMet;
  final bool weeklyGoalMet;

  /// 지금 실제로 쓸 수 있는 초 — 보유량과 하루 사용 한도 중 작은 쪽, 오늘 목표
  /// 미달성이면 보유량과 무관하게 0 (하드 게이트).
  int availableSec(int dailyCapSec) {
    if (!todayGoalMet) return 0;
    final int leftToday = (dailyCapSec - usedTodaySec).clamp(0, dailyCapSec);
    return bankSec < leftToday ? bankSec : leftToday;
  }
}

class GameRewardController extends StateNotifier<GameRewardConfig> {
  GameRewardController(this._ref) : super(const GameRewardConfig()) {
    _load();
  }

  final Ref _ref;
  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    final bool enabled = await _settings.getBool(SettingsService.kGameRewardEnabled, false);
    final int dailyRewardMin = await _settings.getInt(SettingsService.kGameRewardDailyMin, 60);
    final int weeklyBonusMin = await _settings.getInt(SettingsService.kGameRewardWeeklyBonusMin, 0);
    final int maxBankMin = await _settings.getInt(SettingsService.kGameRewardMaxBankMin, 300);
    final int dailyCapMin = await _settings.getInt(SettingsService.kGameRewardDailyCapMin, 180);
    final String exeCsv = await _settings.getString(SettingsService.kGameRewardExeList, '') ?? '';
    state = GameRewardConfig(
      enabled: enabled,
      dailyRewardMin: dailyRewardMin,
      weeklyBonusMin: weeklyBonusMin,
      maxBankMin: maxBankMin,
      dailyCapMin: dailyCapMin,
      exeNames: exeCsv
          .split(',')
          .map((String s) => s.trim().toLowerCase())
          .where((String s) => s.isNotEmpty)
          .toList(),
    );
  }

  Future<void> setEnabled(bool v) async {
    state = GameRewardConfig(
      enabled: v,
      dailyRewardMin: state.dailyRewardMin,
      weeklyBonusMin: state.weeklyBonusMin,
      maxBankMin: state.maxBankMin,
      dailyCapMin: state.dailyCapMin,
      exeNames: state.exeNames,
    );
    await _settings.setBool(SettingsService.kGameRewardEnabled, v);
  }

  Future<void> setRules({
    required int dailyRewardMin,
    required int weeklyBonusMin,
    required int maxBankMin,
    required int dailyCapMin,
  }) async {
    state = GameRewardConfig(
      enabled: state.enabled,
      dailyRewardMin: dailyRewardMin.clamp(0, 24 * 60),
      weeklyBonusMin: weeklyBonusMin.clamp(0, 24 * 60),
      maxBankMin: maxBankMin.clamp(0, 7 * 24 * 60),
      dailyCapMin: dailyCapMin.clamp(0, 24 * 60),
      exeNames: state.exeNames,
    );
    await _settings.setInt(SettingsService.kGameRewardDailyMin, state.dailyRewardMin);
    await _settings.setInt(SettingsService.kGameRewardWeeklyBonusMin, state.weeklyBonusMin);
    await _settings.setInt(SettingsService.kGameRewardMaxBankMin, state.maxBankMin);
    await _settings.setInt(SettingsService.kGameRewardDailyCapMin, state.dailyCapMin);
  }

  Future<void> setExeList(String csv) async {
    final List<String> names = csv
        .split(',')
        .map((String s) => s.trim().toLowerCase())
        .where((String s) => s.isNotEmpty)
        .toList();
    state = GameRewardConfig(
      enabled: state.enabled,
      dailyRewardMin: state.dailyRewardMin,
      weeklyBonusMin: state.weeklyBonusMin,
      maxBankMin: state.maxBankMin,
      dailyCapMin: state.dailyCapMin,
      exeNames: names,
    );
    await _settings.setString(SettingsService.kGameRewardExeList, names.join(','));
  }

  static String _dateKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static String _weekKey(DateTime d) {
    final DateTime weekStart = DateTime(d.year, d.month, d.day).subtract(Duration(days: d.weekday - 1));
    return '${weekStart.year.toString().padLeft(4, '0')}-${weekStart.month.toString().padLeft(2, '0')}-${weekStart.day.toString().padLeft(2, '0')}';
  }

  /// 오늘/이번 주 목표 달성 여부를 확인해 아직 적립하지 않았다면 적립하고, 날짜가
  /// 바뀌었으면 "오늘 사용량"을 리셋한 뒤, 현재 지갑 상태를 돌려준다. 새 게임을
  /// 켜기 전이나 오버레이를 갱신하기 전마다 불러도 안전(멱등)하다 — 하루/주 1회
  /// 적립 여부는 저장된 날짜 키로만 판단하기 때문.
  Future<GameRewardWallet> refresh() async {
    final DailyGoal goal = _ref.read(dailyGoalProvider);
    final DateTime now = DateTime.now();
    final String today = _dateKey(now);
    final String thisWeek = _weekKey(now);

    // 날짜가 바뀌었으면 오늘 사용량 리셋 (보유량은 이월).
    final String? usedDate = await _settings.getString(SettingsService.kGameRewardUsedTodayDate);
    int usedTodaySec = await _settings.getInt(SettingsService.kGameRewardUsedTodayMin, 0);
    if (usedDate != today) {
      usedTodaySec = 0;
      await _settings.setString(SettingsService.kGameRewardUsedTodayDate, today);
      await _settings.setInt(SettingsService.kGameRewardUsedTodayMin, 0);
    }

    int bankSec = await _settings.getInt(SettingsService.kGameRewardBankMin, 0);
    bool todayGoalMet = false;
    bool weeklyGoalMet = false;

    if (goal.isSet && goal.tag != null) {
      final DateTime dayStart = DateTime(now.year, now.month, now.day);
      final DateTime weekStart = dayStart.subtract(Duration(days: now.weekday - 1));
      final int todaySec = await SessionRepository.instance.tagFocusSecondsSince(goal.tag!, dayStart);
      final int weekSec = await SessionRepository.instance.tagFocusSecondsSince(goal.tag!, weekStart);

      todayGoalMet = goal.hasDailyTarget && todaySec >= goal.targetMin * 60;
      weeklyGoalMet = goal.hasWeeklyTarget && weekSec >= goal.weeklyTargetMin * 60;

      if (todayGoalMet && state.dailyRewardMin > 0) {
        final String? earnedDate = await _settings.getString(SettingsService.kGameRewardEarnedDailyDate);
        if (earnedDate != today) {
          bankSec = (bankSec + state.dailyRewardMin * 60).clamp(0, state.maxBankSec);
          await _settings.setString(SettingsService.kGameRewardEarnedDailyDate, today);
        }
      }
      if (weeklyGoalMet && state.weeklyBonusMin > 0) {
        final String? earnedWeek = await _settings.getString(SettingsService.kGameRewardEarnedWeekKey);
        if (earnedWeek != thisWeek) {
          bankSec = (bankSec + state.weeklyBonusMin * 60).clamp(0, state.maxBankSec);
          await _settings.setString(SettingsService.kGameRewardEarnedWeekKey, thisWeek);
        }
      }
    }

    bankSec = bankSec.clamp(0, state.maxBankSec);
    await _settings.setInt(SettingsService.kGameRewardBankMin, bankSec);

    return GameRewardWallet(
      bankSec: bankSec,
      usedTodaySec: usedTodaySec,
      todayGoalMet: todayGoalMet,
      weeklyGoalMet: weeklyGoalMet,
    );
  }

  /// 실제로 게임을 플레이한 [seconds]초만큼 보유량/오늘 사용량에서 차감 —
  /// GameSessionWatcher가 포그라운드에서 게임이 확인될 때마다 짧은 주기로 호출.
  Future<void> consumeSeconds(int seconds) async {
    if (seconds <= 0) return;
    int bankSec = await _settings.getInt(SettingsService.kGameRewardBankMin, 0);
    int usedTodaySec = await _settings.getInt(SettingsService.kGameRewardUsedTodayMin, 0);
    bankSec = (bankSec - seconds).clamp(0, state.maxBankSec);
    usedTodaySec = (usedTodaySec + seconds).clamp(0, 24 * 3600);
    await _settings.setInt(SettingsService.kGameRewardBankMin, bankSec);
    await _settings.setInt(SettingsService.kGameRewardUsedTodayMin, usedTodaySec);
  }
}

final StateNotifierProvider<GameRewardController, GameRewardConfig> gameRewardConfigProvider =
    StateNotifierProvider<GameRewardController, GameRewardConfig>(
        (Ref ref) => GameRewardController(ref));
