import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:six_clean_room/services/extension_rules_builder.dart';
import 'package:six_clean_room/services/usage_ingest_server.dart';
import 'package:six_clean_room/services/youtube_account_budget_service.dart';

void main() {
  test(
    'combines Mac 20m + Windows 20m into 40m total and denies new lease over 20m daily cap',
    () async {
      final Directory tmpDir = await Directory.systemTemp.createTemp(
        'ff_yt_budget_test_',
      );
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final DateTime now = DateTime(2026, 11, 27, 19, 0, 0);
      final DateTime dayStart = DateTime(2026, 11, 27, 0, 0, 0);
      final int macStart =
          dayStart.add(const Duration(hours: 10)).millisecondsSinceEpoch;
      final int macEnd = macStart + const Duration(minutes: 20).inMilliseconds;
      final int winStart =
          dayStart.add(const Duration(hours: 18)).millisecondsSinceEpoch;
      final int winEnd = winStart + const Duration(minutes: 20).inMilliseconds;

      Map<String, dynamic> ytCloud = <String, dynamic>{
        '_rev': 10,
        'schemaVersion': 1,
        'playbackIntervals': <List<int>>[
          <int>[macStart, macEnd],
        ],
        'days': <String, dynamic>{
          '2026-11-27': <String, dynamic>{
            'writers': <String, dynamic>{'mac-test-1': 1200},
          },
        },
      };
      Map<String, dynamic> ffCloud = <String, dynamic>{
        '_rev': 20,
        'focusFenseYoutubeBudgetV1': <String, dynamic>{
          'schemaVersion': 1,
          'intervals': <List<int>>[
            <int>[macStart, macEnd],
          ],
        },
        'focusFenseYoutubeBudgetPolicyV1': <String, dynamic>{
          'schemaVersion': 1,
          'resetMode': 'calendar_day',
          'timezoneOffsetMinutes': now.timeZoneOffset.inMinutes,
          'dailyConfig': <String, dynamic>{
            'enabled': true,
            'period': 'daily',
            'minutes': 20,
          },
          'hourlyConfig': <String, dynamic>{
            'enabled': true,
            'period': 'hourly',
            'minutes': 10,
          },
          'titleKeywords': <String>['3d max', 'blender'],
        },
      };

      final MockClient client = MockClient((http.Request req) async {
        if (req.url.path == '/api/auth/me') {
          return http.Response(
            jsonEncode(<String, Object?>{'cloudUserId': 'cu_test_user'}),
            200,
          );
        }
        if (req.url.path == '/api/cloud-state/youtubeUsage') {
          if (req.method == 'GET') {
            return http.Response(jsonEncode(<String, Object?>{'state': ytCloud}), 200);
          }
          if (req.method == 'PUT') {
            final Map<String, dynamic> body =
                (jsonDecode(req.body) as Map).cast<String, dynamic>();
            ytCloud = <String, dynamic>{...body, '_rev': (ytCloud['_rev'] as int) + 1};
            return http.Response(jsonEncode(<String, Object?>{'rev': ytCloud['_rev']}), 200);
          }
        }
        if (req.url.path == '/api/cloud-state/focus-fense') {
          if (req.method == 'GET') {
            return http.Response(jsonEncode(<String, Object?>{'state': ffCloud}), 200);
          }
          if (req.method == 'PUT') {
            final Map<String, dynamic> body =
                (jsonDecode(req.body) as Map).cast<String, dynamic>();
            ffCloud = <String, dynamic>{...body, '_rev': (ffCloud['_rev'] as int) + 1};
            return http.Response(jsonEncode(<String, Object?>{'rev': ffCloud['_rev']}), 200);
          }
        }
        return http.Response('not found', 404);
      });

      int? syncedDaily;
      final YoutubeAccountBudgetService service =
          YoutubeAccountBudgetService.forTesting(
            client: client,
            readToken: () async => 'test-jwt',
            clock: () => now,
            stateFile: File('${tmpDir.path}/state.json'),
            ledgerFile: File('${tmpDir.path}/ledger.json'),
            dbSyncCallback: (int d, int h, DateTime _) async {
              syncedDaily = d;
            },
          );

      final UsageIngestServer server = UsageIngestServer.forTesting(
        rulesProvider: (_) async => const ExtensionRulesPayload(
          blockedDomains: <String>[],
          keywords: <String>[],
          searchQueries: <ExtensionSearchQueryRule>[],
          precisionContentFilter: false,
          updatedAtMs: 0,
        ),
        runtimeEnabled: (_) => true,
        youtubeBudgetService: service,
      );
      await server.start();
      addTearDown(() async => server.stop());

      // 1. 3F posts Windows 20m intervals to `/youtube/budget/sync?browser=3f`.
      final HttpClient httpRaw = HttpClient();
      addTearDown(httpRaw.close);
      final HttpClientRequest syncReq = await httpRaw.postUrl(
        Uri.parse('http://127.0.0.1:${server.boundPort}/youtube/budget/sync?browser=3f'),
      );
      syncReq.headers.contentType = ContentType.json;
      syncReq.write(
        jsonEncode(<String, Object?>{
          'intervals': <List<int>>[
            <int>[winStart, winEnd],
          ],
        }),
      );
      final HttpClientResponse syncResp = await syncReq.close();
      expect(syncResp.statusCode, 200);
      final Map<String, dynamic> syncJson =
          (jsonDecode(await utf8.decoder.bind(syncResp).join()) as Map)
              .cast<String, dynamic>();

      expect(syncJson['ok'], true);
      expect(syncJson['shared'], true);
      expect(syncJson['accountProofRecorded'], true);
      // 20m Mac + 20m Windows = 40m (2400s = 2,400,000 ms)
      expect(syncJson['actualDailyMs'], 2400000);
      expect(syncedDaily, 2400);
      expect((syncJson['intervals'] as List).length, 2);

      // Verify Brainwire cloud documents received BOTH intervals (Mac + Windows).
      expect((ytCloud['playbackIntervals'] as List).length, 2);
      expect(
        ((ffCloud['focusFenseYoutubeBudgetV1'] as Map)['intervals'] as List).length,
        2,
      );
      final Map<String, dynamic> writers =
          (((ytCloud['days'] as Map)['2026-11-27'] as Map)['writers'] as Map)
              .cast<String, dynamic>();
      expect(writers.values.whereType<int>().where((int v) => v == 1200).length, 2);

      // 2. Next 3F lease request must be denied (`allowed: false`) because combined
      // Mac + Windows (40m) exceeds 20m daily quota.
      final HttpClientRequest leaseReq = await httpRaw.postUrl(
        Uri.parse('http://127.0.0.1:${server.boundPort}/youtube/budget/lease?browser=3f'),
      );
      leaseReq.headers.contentType = ContentType.json;
      leaseReq.write(
        jsonEncode(<String, Object?>{
          'deviceId': '3f_dev_1',
          'requestId': 'req_1',
          'qualificationMs': 5000,
        }),
      );
      final HttpClientResponse leaseResp = await leaseReq.close();
      expect(leaseResp.statusCode, 200);
      final Map<String, dynamic> leaseJson =
          (jsonDecode(await utf8.decoder.bind(leaseResp).join()) as Map)
              .cast<String, dynamic>();
      expect(leaseJson['ok'], true);
      expect(leaseJson['schemaVersion'], 3);
      expect(
        leaseJson['billingMode'],
        'minimum_5s_qualified_30s_account_lease_v1',
      );
      expect(leaseJson['allowed'], false);
      expect(leaseJson['actualDailyMs'], 2400000);
    },
  );

  test('deduplicates overlapping Mac + Windows intervals cleanly', () {
    final int t0 = DateTime(2026, 11, 27, 10, 0).millisecondsSinceEpoch;
    final List<List<int>> merged = YoutubeAccountBudgetService.normalizeIntervals(
      <List<int>>[
        <int>[t0, t0 + 20 * 60000],
        <int>[t0 + 10 * 60000, t0 + 30 * 60000],
      ],
      nowMs: t0 + 40 * 60000,
    );
    expect(merged.length, 1);
    expect(
      YoutubeAccountBudgetService.sumOverlapMs(
        merged,
        t0,
        t0 + 40 * 60000,
      ),
      30 * 60000,
    );
  });
}
