import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../pomodoro_app/models/scheduled_break_rule.dart';
import 'app_logger.dart';
import 'bedtime_slowdown_policy.dart';
import 'reward_delay_gate_service.dart';
import 'youtube_account_budget_service.dart';
import 'youtube_budget_exemption_store.dart';

/// Pushes FocusFence's bedtime Slow Down state & 1.5h pre-sleep schedule rules
/// into Brainwire `/api/cloud-state/focus-fense` (`detoxLocalBlockingPolicyV1`
/// and `focusFenseBedtimeSlowdownV1`) so iOS/Mac Detox enforces the exact same
/// slowdown window, webtoon blocks, and YouTube non-exempt hiding.
final class DetoxSlowdownSyncService {
  DetoxSlowdownSyncService._();

  DetoxSlowdownSyncService.forTesting({
    required http.Client client,
    required Future<String?> Function() readToken,
    required DateTime Function() clock,
    required Future<List<ScheduledBreakRule>> Function() readRules,
    required Future<List<Map<String, Object?>>> Function() readExemptions,
  }) : _clientOverride = client,
       _readTokenOverride = readToken,
       _clockOverride = clock,
       _readRulesOverride = readRules,
       _readExemptionsOverride = readExemptions;

  static final DetoxSlowdownSyncService instance = DetoxSlowdownSyncService._();

  static const String _brainwireBase = 'https://brainwire-f2gf.onrender.com';
  static const String _cloudAppHeader = 'focus-fense';
  static const String _tokenKey = 'focus_fense_brainwire_jwt_v1';
  static const String _winSourceKey = 'win-focusfense';
  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  http.Client? _clientOverride;
  Future<String?> Function()? _readTokenOverride;
  DateTime Function()? _clockOverride;
  Future<List<ScheduledBreakRule>> Function()? _readRulesOverride;
  Future<List<Map<String, Object?>>> Function()? _readExemptionsOverride;

  Timer? _timer;
  Timer? _debounce;
  bool _busy = false;
  String? _lastPublishedSignature;

  DateTime _now() => _clockOverride?.call() ?? DateTime.now();

  void startAutoSync() {
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) return;
    if (_timer != null) return;
    _timer = Timer.periodic(const Duration(minutes: 2), (_) {
      unawaited(syncNow());
    });
    unawaited(syncNow(force: true));
  }

  void stopAutoSync() {
    _timer?.cancel();
    _timer = null;
    _debounce?.cancel();
    _debounce = null;
  }

  void scheduleSync() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), () {
      unawaited(syncNow(force: true));
    });
  }

  Future<String?> _readToken() async {
    if (_readTokenOverride != null) return _readTokenOverride!();
    try {
      final String? sec = await _secure.read(key: _tokenKey);
      if (sec != null && sec.trim().isNotEmpty) return sec.trim();
    } catch (_) {}
    return null;
  }

  Future<bool> syncNow({bool force = false}) async {
    if (_busy) return false;
    _busy = true;
    try {
      final DateTime now = _now();
      final List<ScheduledBreakRule> rules =
          await (_readRulesOverride?.call() ??
              BedtimeSlowdownService.instance.readSleepRules());
      final BedtimeSlowdownStatus status = BedtimeSlowdownPolicy.evaluate(
        rules: rules,
        now: now,
      );
      final Map<String, Object?> scheduleSummary =
          BedtimeSlowdownPolicy.summarizeSleepSchedule(rules);

      final List<Map<String, Object?>> exemptions =
          await (_readExemptionsOverride?.call() ??
              YoutubeBudgetExemptionStore.instance.listEntries());
      final Set<String> titleKeywords = <String>{
        ...YoutubeAccountBudgetService.instance.cachedTitleKeywords,
      };
      final Set<String> channelHandles = <String>{};
      final Set<String> channelIds = <String>{};
      for (final Map<String, Object?> e in exemptions) {
        final String kind = '${e['kind'] ?? ''}';
        final String val = '${e['value'] ?? ''}'.trim();
        if (val.isEmpty) continue;
        if (kind == 'titleKeyword') {
          titleKeywords.add(val);
        } else if (kind == 'channelHandle') {
          channelHandles.add(val);
        } else if (kind == 'channelId') {
          channelIds.add(val);
        }
      }

      final RewardDelayGateStatus? rewardGate = _clientOverride == null
          ? await RewardDelayGateService.instance.status()
          : null;
      final bool rewardWebtoon =
          rewardGate != null && rewardGate.gateActive && rewardGate.blockWebtoons;
      final bool rewardYoutube =
          rewardGate != null &&
          rewardGate.gateActive &&
          rewardGate.blockGeneralYoutube;
      final bool effectiveWebtoonBlocked =
          status.bedtimeSlowdownActive || rewardWebtoon;
      final bool effectiveYoutubeHide =
          status.bedtimeSlowdownActive || rewardYoutube;

      final String sig = jsonEncode(<String, Object?>{
        'active': status.bedtimeSlowdownActive,
        'pre': status.preSleepSlowdownActive,
        'sleep': status.sleepLockActive,
        'phase': status.phase,
        'ruleId': status.ruleId,
        'scheduleSummary': scheduleSummary,
        'titles': titleKeywords.toList()..sort(),
        'handles': channelHandles.toList()..sort(),
        'channelIds': channelIds.toList()..sort(),
        if (rewardGate != null) 'rewardDelayGate': rewardGate.toJson(),
      });

      if (_clientOverride == null && Platform.isWindows) {
        unawaited(_writeLocalMirror(status, scheduleSummary, now));
      }
      if (!force && _lastPublishedSignature == sig) {
        return true;
      }

      final String? token = await _readToken();
      if (token == null || token.isEmpty) return false;

      final String nowIso = now.toUtc().toIso8601String();
      final List<String> sortedTitles = titleKeywords.toList()..sort();
      final List<String> sortedHandles = channelHandles.toList()..sort();
      final List<String> sortedChannelIds = channelIds.toList()..sort();

      for (int attempt = 0; attempt < 3; attempt++) {
        final Map<String, dynamic> got = await _request(
          'GET',
          '/api/cloud-state/focus-fense',
          token: token,
        );
        final Map<String, dynamic> doc = got['state'] is Map
            ? (got['state'] as Map).cast<String, dynamic>()
            : <String, dynamic>{'_rev': 0};
        final Map<String, dynamic> detox =
            doc['detoxLocalBlockingPolicyV1'] is Map
            ? Map<String, dynamic>.from(
                doc['detoxLocalBlockingPolicyV1'] as Map,
              )
            : <String, dynamic>{'schemaVersion': 1};
        final Map<String, dynamic> sources = detox['sources'] is Map
            ? Map<String, dynamic>.from(detox['sources'] as Map)
            : <String, dynamic>{};

        final Map<String, Object?> scheduleBlockingPayload = <String, Object?>{
          'enabled': status.bedtimeSlowdownActive,
          'preSleepSlowdownActive': status.preSleepSlowdownActive,
          'sleepLockActive': status.sleepLockActive,
          'phase': status.phase,
          'leadMinutes': BedtimeSlowdownPolicy.kLeadMinutes,
          'ruleId': status.ruleId,
          'slowdownStartIso': status.slowdownStart?.toUtc().toIso8601String(),
          'sleepStartIso': status.sleepStart?.toUtc().toIso8601String(),
          'sleepEndIso': status.sleepEnd?.toUtc().toIso8601String(),
          'rules': scheduleSummary['rules'],
          'webtoonBlocked': effectiveWebtoonBlocked,
          'webtoonDomains': BedtimeSlowdownPolicy.webtoonDomains,
          'youtubeHideNonExempt': effectiveYoutubeHide,
          if (rewardGate != null) 'rewardDelayGate': rewardGate.toJson(),
          'exemptTitleKeywords': sortedTitles,
          'exemptChannelHandles': sortedHandles,
          'exemptChannelIds': sortedChannelIds,
          'updatedAt': nowIso,
        };

        sources[_winSourceKey] = <String, Object?>{
          'platform': 'windows',
          'blockedChannelIds': const <String>[],
          'blockedChannelNames': const <String>[],
          'blockedTitleKeywords': const <String>[],
          'blockedVideoIds': const <String>[],
          'blockSchedulesEnabled': status.bedtimeSlowdownActive,
          'bedtimeSlowdownActive': status.bedtimeSlowdownActive,
          'preSleepSlowdownActive': status.preSleepSlowdownActive,
          'sleepLockActive': status.sleepLockActive,
          'webtoonBlocked': effectiveWebtoonBlocked,
          'youtubeHideNonExempt': effectiveYoutubeHide,
          if (rewardGate != null) 'rewardDelayGate': rewardGate.toJson(),
          'exemptTitleKeywords': sortedTitles,
          'exemptChannelHandles': sortedHandles,
          'scheduleBlocking': scheduleBlockingPayload,
          'updatedAt': nowIso,
        };

        detox['schemaVersion'] = (detox['schemaVersion'] as num?)?.toInt() ?? 1;
        detox['sources'] = sources;
        detox['bedtimeSlowdown'] = scheduleBlockingPayload;
        detox['scheduleBlocking'] = scheduleBlockingPayload;
        detox['updatedAt'] = nowIso;

        final Map<String, dynamic> ytPolicy =
            doc['focusFenseYoutubeBudgetPolicyV1'] is Map
            ? Map<String, dynamic>.from(
                doc['focusFenseYoutubeBudgetPolicyV1'] as Map,
              )
            : <String, dynamic>{};
        if (ytPolicy.isNotEmpty) {
          final Set<String> mergedPolicyTitles = <String>{
            ...((ytPolicy['titleKeywords'] as List?) ?? const <Object?>[])
                .whereType<String>(),
            ...sortedTitles,
          };
          ytPolicy['titleKeywords'] = mergedPolicyTitles.take(100).toList();
          ytPolicy['bedtimeSlowdown'] = scheduleBlockingPayload;
          ytPolicy['updatedAt'] = nowIso;
        }

        final Map<String, Object?> nextDoc = <String, Object?>{
          ...doc,
          '_rev': (doc['_rev'] as num?)?.toInt() ?? 0,
          'detoxLocalBlockingPolicyV1': detox,
          if (rewardGate != null) 'rewardDelayGateV1': rewardGate.toJson(),
          'focusFenseBedtimeSlowdownV1': <String, Object?>{
            'schemaVersion': 1,
            'source': 'focus-fense-windows',
            ...status.toJson(),
            'schedule': scheduleSummary,
            'webtoonDomains': BedtimeSlowdownPolicy.webtoonDomains,
            'exemptTitleKeywords': sortedTitles,
            'exemptChannelHandles': sortedHandles,
            'updatedAt': nowIso,
          },
          if (ytPolicy.isNotEmpty)
            'focusFenseYoutubeBudgetPolicyV1': ytPolicy,
        };

        try {
          await _request(
            'PUT',
            '/api/cloud-state/focus-fense',
            token: token,
            body: nextDoc,
          );
          _lastPublishedSignature = sig;
          return true;
        } on _DetoxSyncConflict {
          if (attempt == 2) rethrow;
        }
      }
      return false;
    } catch (e) {
      AppLogger.instance.warn('detox_slowdown_sync failed: $e');
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<void> _writeLocalMirror(
    BedtimeSlowdownStatus status,
    Map<String, Object?> scheduleSummary,
    DateTime now,
  ) async {
    try {
      final String? localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.isEmpty) return;
      final File target = File(
        p.join(localAppData, 'FocusFense', 'detox_slowdown_policy_v1.json'),
      );
      await target.parent.create(recursive: true);
      await target.writeAsString(
        const JsonEncoder.withIndent('  ').convert(<String, Object?>{
          'schemaVersion': 1,
          'source': 'focus-fense-windows',
          'updatedAtMs': now.toUtc().millisecondsSinceEpoch,
          ...status.toJson(),
          'schedule': scheduleSummary,
        }),
        flush: true,
      );
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    required String token,
    Map<String, Object?>? body,
  }) async {
    final http.Client client = _clientOverride ?? http.Client();
    try {
      final http.Request req = http.Request(
        method,
        Uri.parse('$_brainwireBase$path'),
      );
      req.headers['content-type'] = 'application/json';
      req.headers['x-cloud-app'] = _cloudAppHeader;
      req.headers['authorization'] = 'Bearer $token';
      if (body != null) req.body = jsonEncode(body);
      final http.StreamedResponse streamed = await client
          .send(req)
          .timeout(const Duration(seconds: 20));
      final String raw = await streamed.stream.bytesToString().timeout(
        const Duration(seconds: 20),
      );
      final Object? decoded = raw.trim().isEmpty
          ? <String, dynamic>{}
          : jsonDecode(raw);
      if (streamed.statusCode == 409) {
        throw const _DetoxSyncConflict();
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        throw HttpException('Brainwire HTTP ${streamed.statusCode}: $raw');
      }
      return decoded is Map
          ? decoded.cast<String, dynamic>()
          : <String, dynamic>{};
    } finally {
      if (_clientOverride == null) {
        client.close();
      }
    }
  }
}

final class _DetoxSyncConflict implements Exception {
  const _DetoxSyncConflict();
}
