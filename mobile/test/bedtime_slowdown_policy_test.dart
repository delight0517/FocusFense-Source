import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:six_clean_room/pomodoro_app/models/scheduled_break_rule.dart';
import 'package:six_clean_room/pomodoro_app/services/scheduled_lock_controller.dart';
import 'package:six_clean_room/services/bedtime_slowdown_policy.dart';
import 'package:six_clean_room/services/detox_slowdown_sync_service.dart';
import 'package:six_clean_room/services/youtube_budget_exemption_store.dart';

void main() {
  final ScheduledBreakRule nightlyRule = ScheduledBreakRule(
    id: ScheduledBreakRule.kNightlySafeModeRuleId,
    days: const <int>{0, 1, 2, 3, 4, 5, 6},
    startMinute: 0,
    durationMin: 420, // 00:00~07:00
    repeatEveryMin: 0,
    enabled: true,
    label: '야간 안전모드 · 컴퓨터 사용 금지 시간 (00:00~07:00)',
    strictLock: true,
    syncToSixVpn: true,
  );

  group('BedtimeSlowdownPolicy 1.5h pre-sleep + 00:00-07:00 sleep lock', () {
    test('22:29 is inactive before 90-minute slowdown window', () {
      final status = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[nightlyRule],
        now: DateTime(2026, 11, 27, 22, 29),
      );
      expect(status.bedtimeSlowdownActive, isFalse);
      expect(status.preSleepSlowdownActive, isFalse);
      expect(status.sleepLockActive, isFalse);
      expect(status.phase, 'inactive');
    });

    test('22:30 activates pre-sleep slowdown (1.5h before midnight sleep)', () {
      final status = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[nightlyRule],
        now: DateTime(2026, 11, 27, 22, 30),
      );
      expect(status.bedtimeSlowdownActive, isTrue);
      expect(status.preSleepSlowdownActive, isTrue);
      expect(status.sleepLockActive, isFalse);
      expect(status.phase, 'pre_sleep_slowdown');
      expect(status.ruleId, ScheduledBreakRule.kNightlySafeModeRuleId);
    });

    test('00:00-06:59 activates both sleepLockActive and bedtimeSlowdownActive', () {
      final status = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[nightlyRule],
        now: DateTime(2026, 11, 28, 2, 15),
      );
      expect(status.bedtimeSlowdownActive, isTrue);
      expect(status.preSleepSlowdownActive, isFalse);
      expect(status.sleepLockActive, isTrue);
      expect(status.phase, 'sleep_lock');
    });

    test('07:00 unlocks and turns off bedtime slowdown', () {
      final status = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[nightlyRule],
        now: DateTime(2026, 11, 28, 7, 0),
      );
      expect(status.bedtimeSlowdownActive, isFalse);
      expect(status.sleepLockActive, isFalse);
      expect(status.phase, 'inactive');
    });

    test('skipDates on tomorrow cancels both tonight 22:30 slowdown and 00:00 sleep', () {
      final skippedRule = nightlyRule.copyWith(
        skipDates: const <String>{'2026-11-28'},
      );
      final preSleep = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[skippedRule],
        now: DateTime(2026, 11, 27, 23, 0),
      );
      expect(preSleep.bedtimeSlowdownActive, isFalse);

      final sleep = BedtimeSlowdownPolicy.evaluate(
        rules: <ScheduledBreakRule>[skippedRule],
        now: DateTime(2026, 11, 28, 2, 0),
      );
      expect(sleep.sleepLockActive, isFalse);
    });

    test('live enforced ScheduledLockState preserves active lock projection', () {
      final status = BedtimeSlowdownPolicy.evaluate(
        rules: const <ScheduledBreakRule>[],
        now: DateTime(2026, 11, 28, 1, 0),
        liveScheduledLock: ScheduledLockState(
          ruleId: ScheduledBreakRule.kNightlySafeModeRuleId,
          label: '야간 안전모드',
          startedAt: DateTime(2026, 11, 28, 0, 0),
          endsAt: DateTime(2026, 11, 28, 7, 0),
          remainingSec: 21600,
        ),
      );
      expect(status.sleepLockActive, isTrue);
      expect(status.bedtimeSlowdownActive, isTrue);
    });
  });

  group('YoutubeBudgetExemptionStore titleKeyword compatibility', () {
    test('loads titleKeyword and channelHandle entries without throwing', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        YoutubeBudgetExemptionStore.preferenceKey: jsonEncode(<Object>[
          <String, Object?>{
            'kind': 'channelHandle',
            'value': 'onlylord',
            'label': '명성교회',
          },
          <String, Object?>{
            'kind': 'titleKeyword',
            'value': 'Blender',
            'label': 'blender',
          },
        ]),
      });
      final entries = await YoutubeBudgetExemptionStore.instance.listEntries();
      expect(entries.length, 2);
      expect(entries[1]['kind'], 'titleKeyword');
      expect(entries[1]['value'], 'blender');

      final bool matched =
          await YoutubeBudgetExemptionStore.instance.isYoutubeMetadataExempt(
        <String, Object?>{
          'verified': true,
          'ownerVerified': true,
          'videoId': 'dQw4w9WgXcQ',
          'title': 'Blender 4.2 3D Modeling Tutorial',
        },
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      );
      expect(matched, isTrue);
    });
  });

  group('DetoxSlowdownSyncService Brainwire push', () {
    test('pushes 22:30 slowdown + webtoon + exempt keywords into detoxLocalBlockingPolicyV1', () async {
      Map<String, dynamic>? pushedBody;
      final client = MockClient((http.Request req) async {
        if (req.method == 'GET' && req.url.path == '/api/cloud-state/focus-fense') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'state': <String, Object?>{
                '_rev': 7,
                'detoxLocalBlockingPolicyV1': <String, Object?>{
                  'schemaVersion': 1,
                  'sources': <String, Object?>{
                    'ios-123': <String, Object?>{'blockSchedulesEnabled': false},
                  },
                },
                'focusFenseYoutubeBudgetPolicyV1': <String, Object?>{
                  'schemaVersion': 1,
                  'titleKeywords': <String>['3d'],
                },
              },
            }),
            200,
          );
        }
        if (req.method == 'PUT' && req.url.path == '/api/cloud-state/focus-fense') {
          pushedBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(jsonEncode(<String, Object?>{'ok': true}), 200);
        }
        return http.Response('not found', 404);
      });

      final sync = DetoxSlowdownSyncService.forTesting(
        client: client,
        readToken: () async => 'test-jwt',
        clock: () => DateTime(2026, 11, 27, 22, 45),
        readRules: () async => <ScheduledBreakRule>[nightlyRule],
        readExemptions: () async => <Map<String, Object?>>[
          <String, Object?>{'kind': 'channelHandle', 'value': 'onlylord'},
          <String, Object?>{'kind': 'titleKeyword', 'value': 'blender'},
        ],
      );

      final bool ok = await sync.syncNow(force: true);
      expect(ok, isTrue);
      expect(pushedBody, isNotNull);
      final detox = pushedBody!['detoxLocalBlockingPolicyV1'] as Map<String, dynamic>;
      final sources = detox['sources'] as Map<String, dynamic>;
      expect(sources['ios-123'], isNotNull);
      final win = sources['win-focusfense'] as Map<String, dynamic>;
      expect(win['bedtimeSlowdownActive'], isTrue);
      expect(win['preSleepSlowdownActive'], isTrue);
      expect(win['sleepLockActive'], isFalse);
      expect(win['webtoonBlocked'], isTrue);
      expect(win['youtubeHideNonExempt'], isTrue);
      expect((win['exemptTitleKeywords'] as List), containsAll(<String>['blender', '3d', '모델링']));
    });
  });
}
