import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import 'game_daily_budget_service.dart';
import 'local_database.dart';

class RollingRewardStatus {
  const RollingRewardStatus({
    required this.enabled,
    required this.weeklyMaxGameMinutes,
    required this.weeklyTargetStudyHours,
    required this.studyApps,
    required this.weeklyStudySeconds,
    required this.weeklyGameUsedSeconds,
    required this.earnedWeeklyGameMinutes,
    required this.remainingWeeklyGameMinutes,
    required this.studyProgress,
  });

  final bool enabled;
  final int weeklyMaxGameMinutes;
  final double weeklyTargetStudyHours;
  final List<String> studyApps;
  final int weeklyStudySeconds;
  final int weeklyGameUsedSeconds;
  final int earnedWeeklyGameMinutes;
  final int remainingWeeklyGameMinutes;
  final double studyProgress;
}

/// Weekly Study-Linked Rolling Reward Mode:
/// Dynamically unlocks this week's total game budget in proportion to
/// cumulative weekly hours spent in user-designated study apps.
final class RollingRewardModeService {
  RollingRewardModeService._();
  static final RollingRewardModeService instance = RollingRewardModeService._();

  static const String _prefsKey = 'rolling_reward_mode_v1';
  static const List<String> defaultStudyApps = <String>[
    'photoshop.exe',
    'blender.exe',
    'unrealeditor.exe',
  ];

  Future<Map<String, Object?>> loadConfig() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_prefsKey);
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          return <String, Object?>{
            'enabled': decoded['enabled'] != false,
            'weeklyMaxGameMinutes':
                (decoded['weeklyMaxGameMinutes'] as num?)?.toInt() ?? 140,
            'weeklyTargetStudyHours':
                (decoded['weeklyTargetStudyHours'] as num?)?.toDouble() ?? 15.0,
            'studyApps': ((decoded['studyApps'] as List?) ?? defaultStudyApps)
                .map((e) => e.toString().trim().toLowerCase())
                .where((e) => e.isNotEmpty)
                .toList(),
          };
        }
      } catch (_) {}
    }
    return <String, Object?>{
      'enabled': true,
      'weeklyMaxGameMinutes': 140,
      'weeklyTargetStudyHours': 15.0,
      'studyApps': List<String>.from(defaultStudyApps),
    };
  }

  Future<RollingRewardStatus> saveConfig({
    required bool enabled,
    required int weeklyMaxGameMinutes,
    required double weeklyTargetStudyHours,
    required List<String> studyApps,
  }) async {
    final List<String> cleanedApps = studyApps
        .map((e) => GameDailyBudgetService.canonicalExe(e))
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final Map<String, Object?> payload = <String, Object?>{
      'enabled': enabled,
      'weeklyMaxGameMinutes': weeklyMaxGameMinutes.clamp(10, 2000),
      'weeklyTargetStudyHours': weeklyTargetStudyHours.clamp(1.0, 100.0),
      'studyApps': cleanedApps.isEmpty ? defaultStudyApps : cleanedApps,
      'updatedAtIso': DateTime.now().toIso8601String(),
    };
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(payload));
    await _writePolicyMirror(payload);
    return status();
  }

  Future<void> _writePolicyMirror(Map<String, Object?> payload) async {
    try {
      if (!Platform.isWindows && !Platform.isMacOS) return;
      final String base = Platform.isWindows
          ? (Platform.environment['LOCALAPPDATA'] ?? '')
          : '${Platform.environment['HOME'] ?? ''}/Library/Application Support';
      if (base.isEmpty) return;
      final Directory dir = Directory('$base${Platform.pathSeparator}FocusFense');
      if (!await dir.exists()) await dir.create(recursive: true);
      final File f =
          File('${dir.path}${Platform.pathSeparator}rolling_reward_policy.json');
      await f.writeAsString(const JsonEncoder.withIndent('  ').convert(payload));
    } catch (_) {}
  }

  Future<RollingRewardStatus> status() async {
    final Map<String, Object?> cfg = await loadConfig();
    final bool enabled = cfg['enabled'] == true;
    final int maxGameMin = (cfg['weeklyMaxGameMinutes'] as int?) ?? 140;
    final double targetHours =
        (cfg['weeklyTargetStudyHours'] as double?) ?? 15.0;
    final List<String> studyApps =
        List<String>.from((cfg['studyApps'] as List?) ?? defaultStudyApps);

    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final int daysSinceMonday = today.weekday - DateTime.monday;
    final DateTime monday = today.subtract(Duration(days: daysSinceMonday));

    int studySec = 0;
    for (int d = 0; d <= daysSinceMonday; d++) {
      final DateTime day = monday.add(Duration(days: d));
      for (final String app in studyApps) {
        final String exe = GameDailyBudgetService.canonicalExe(app);
        final int fgWin =
            await LocalDatabase.instance.usageDailyFgTotal('win|$exe', day);
        final int fgPlain =
            fgWin > 0 ? 0 : await LocalDatabase.instance.usageDailyFgTotal(exe, day);
        studySec += fgWin + fgPlain;
      }
    }

    int gameSec = 0;
    final List<String> gameTargets =
        await GameDailyBudgetService.instance.configuredTargets();
    for (int d = 0; d <= daysSinceMonday; d++) {
      final DateTime day = monday.add(Duration(days: d));
      for (final String exe in gameTargets) {
        final int fg = await LocalDatabase.instance.usageDailyFgTotal(
          'win|${GameDailyBudgetService.canonicalExe(exe)}',
          day,
        );
        gameSec += fg;
      }
    }

    final double targetSec = math.max(3600.0, targetHours * 3600.0);
    final double progress = (studySec / targetSec).clamp(0.0, 1.0);
    final int earnedMin = enabled ? (maxGameMin * progress).round() : maxGameMin;
    final int usedMin = gameSec ~/ 60;
    final int remainingMin = math.max(0, earnedMin - usedMin);

    return RollingRewardStatus(
      enabled: enabled,
      weeklyMaxGameMinutes: maxGameMin,
      weeklyTargetStudyHours: targetHours,
      studyApps: studyApps,
      weeklyStudySeconds: studySec,
      weeklyGameUsedSeconds: gameSec,
      earnedWeeklyGameMinutes: earnedMin,
      remainingWeeklyGameMinutes: remainingMin,
      studyProgress: progress,
    );
  }
}
