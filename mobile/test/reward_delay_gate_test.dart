import 'package:flutter_test/flutter_test.dart';
import 'package:six_clean_room/services/local_database.dart';
import 'package:six_clean_room/services/reward_delay_gate_service.dart';

void main() {
  test('default preset locks until Millie 20m, AIEB 15m, and Study 120m are met', () async {
    Map<String, Object?>? savedConfig;
    final Map<String, int> usage = <String, int>{
      LocalDatabase.usageSubjectForWebHost('millie.co.kr'): 20 * 60,
      'win|aieducationalbook.exe': 15 * 60,
      'win|blender.exe': 119 * 60, // 1 minute short
    };

    final RewardDelayGateService svc = RewardDelayGateService.forTesting(
      clock: () => DateTime(2026, 11, 29, 17, 0),
      load: () async => savedConfig,
      save: (Map<String, Object?> data) async {
        savedConfig = data;
      },
      readUsage: (String subject, DateTime day) async => usage[subject] ?? 0,
    );

    final RewardDelayGateStatus lockedStatus = await svc.status();
    expect(lockedStatus.enabled, isTrue);
    expect(lockedStatus.gateActive, isTrue);
    expect(lockedStatus.unlockedToday, isFalse);
    expect(lockedStatus.metCount, 2);
    expect(lockedStatus.totalEnabledCount, 3);
    expect(lockedStatus.bonusGameMinutes, 30);
    expect(lockedStatus.earnedBonusGameMinutes, 0);
    expect(lockedStatus.conditions.length, 3);
    expect(lockedStatus.conditions[0].met, isTrue); // Millie
    expect(lockedStatus.conditions[1].met, isTrue); // AIEB
    expect(lockedStatus.conditions[2].met, isFalse); // Study 119/120
    expect(lockedStatus.conditions[2].remainingMinutes, 1);

    // Complete remaining 1 minute of study work
    usage['win|photoshop.exe'] = 60;
    final RewardDelayGateStatus unlockedStatus = await svc.status();
    expect(unlockedStatus.gateActive, isFalse);
    expect(unlockedStatus.unlockedToday, isTrue);
    expect(unlockedStatus.metCount, 3);
    expect(unlockedStatus.earnedBonusGameMinutes, 30);
    expect(unlockedStatus.overallProgress, 1.0);
    expect(unlockedStatus.conditions[2].met, isTrue);

    // Custom user configuration (add/edit condition)
    final RewardDelayGateStatus customStatus = await svc.saveConfig(
      enabled: true,
      blockGames: true,
      blockGeneralYoutube: false,
      blockWebtoons: true,
      conditions: const <RewardDelayCondition>[
        RewardDelayCondition(
          id: 'custom_1',
          label: 'Custom Reading',
          requiredMinutes: 10,
          targets: <String>['millie.co.kr'],
        ),
      ],
    );
    expect(savedConfig, isNotNull);
    expect(customStatus.blockGeneralYoutube, isFalse);
    expect(customStatus.unlockedToday, isTrue);
  });
}
