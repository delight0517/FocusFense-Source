import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'app_logger.dart';
import 'bedtime_slowdown_policy.dart';
import 'local_database.dart';
import 'reward_delay_gate_service.dart';
import 'usage_bucket_config_service.dart';
import 'usage_quota_enforcer_service.dart';

/// Account-wide cross-device YouTube quota coordinator (Windows <-> Mac <-> iOS).
///
/// Reconciles playback intervals across:
/// - Windows 3F Browser (`/youtube/budget/sync`, `/youtube/budget/lease*`)
/// - Chrome / Edge / Firefox extensions (`/youtube/budget/*`, `/ingest`)
/// - Brainwire `/api/cloud-state/youtubeUsage` (`playbackIntervals`, `days.*.writers`)
/// - Brainwire `/api/cloud-state/focus-fense` (`focusFenseYoutubeBudgetV1`, `focusFenseYoutubeBudgetPolicyV1`)
///
/// Keeping Windows-local intervals separate from merged cloud intervals avoids
/// the `max(mac, windows)` bug where both devices watch 20m separately instead
/// of summing/unioning to one shared 40m account total.
final class YoutubeAccountBudgetService {
  YoutubeAccountBudgetService._();

  YoutubeAccountBudgetService.forTesting({
    required http.Client client,
    required Future<String?> Function() readToken,
    required DateTime Function() clock,
    required File stateFile,
    File? ledgerFile,
    Future<void> Function(int dailySeconds, int hourlySeconds, DateTime now)?
    dbSyncCallback,
    void Function()? onQuotaUpdated,
  }) : _clientOverride = client,
       _readTokenOverride = readToken,
       _clockOverride = clock,
       _stateFileOverride = stateFile,
       _ledgerFileOverride = ledgerFile,
       _dbSyncOverride = dbSyncCallback,
       _onQuotaUpdatedOverride = onQuotaUpdated;

  static final YoutubeAccountBudgetService instance =
      YoutubeAccountBudgetService._();

  static const String _brainwireBase = 'https://brainwire-f2gf.onrender.com';
  static const String _tokenKey = 'focus_fense_brainwire_jwt_v1';
  static const String _cloudAppHeader = 'focus-fense';
  static const String _leaseBillingMode =
      'minimum_5s_qualified_30s_account_lease_v1';
  static const int _leaseSchemaVersion = 3;
  static const int _leaseQualificationMs = 5000;
  static const int _leaseQuantumMs = 30000;
  static const int _maxStoredIntervals = 600;
  static const Duration _retention = Duration(hours: 26);

  static const FlutterSecureStorage _secure = FlutterSecureStorage();
  static const Uuid _uuid = Uuid();

  http.Client? _clientOverride;
  Future<String?> Function()? _readTokenOverride;
  DateTime Function()? _clockOverride;
  File? _stateFileOverride;
  File? _ledgerFileOverride;
  Future<void> Function(int dailySeconds, int hourlySeconds, DateTime now)?
  _dbSyncOverride;
  void Function()? _onQuotaUpdatedOverride;

  DateTime _now() => _clockOverride?.call() ?? DateTime.now();

  Timer? _autoSyncTimer;
  Timer? _debounceSyncTimer;
  Future<void> _serial = Future<void>.value();
  bool _loaded = false;
  DateTime? _lastCloudPullAt;

  String _deviceId = '';
  List<List<int>> _allIntervals = <List<int>>[];
  List<List<int>> _winIntervals = <List<int>>[];
  Map<String, Object?>? _cachedPolicy;
  int? _cachedPolicyRevision;
  List<String> _cachedTitleKeywords = <String>[
    '모델링',
    '3d',
    '3d max',
    '3d 맥스',
    '3ds max',
    '3d맥스',
    'blender',
    '블랜더',
    '블렌더',
  ];
  Map<String, Object?>? _cachedDailyFloor;
  String? _cachedTokenForId;
  String? _cachedAccountIdHash;

  List<String> get cachedTitleKeywords =>
      List<String>.unmodifiable(_cachedTitleKeywords);

  Future<T> _serialized<T>(Future<T> Function() action) {
    final Completer<T> completer = Completer<T>();
    _serial = _serial.then((_) async {
      try {
        final T value = await action();
        if (!completer.isCompleted) completer.complete(value);
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  void startAutoSync() {
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) return;
    if (_autoSyncTimer != null) return;
    _autoSyncTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      unawaited(syncWithCloud());
    });
    unawaited(syncWithCloud());
  }

  void stopAutoSync() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _debounceSyncTimer?.cancel();
    _debounceSyncTimer = null;
  }

  static bool isCountableYoutubeHost(String host) {
    final String h = host.trim().toLowerCase();
    return h == 'youtube.com' ||
        h == 'www.youtube.com' ||
        h == 'm.youtube.com' ||
        h == 'youtu.be' ||
        h == 'www.youtu.be';
  }

  File _resolveStateFile() {
    if (_stateFileOverride != null) return _stateFileOverride!;
    final String localAppData =
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    return File(p.join(localAppData, 'FocusFense', 'youtube_account_budget_v1.json'));
  }

  File _resolveLedgerFile() {
    if (_ledgerFileOverride != null) return _ledgerFileOverride!;
    final String localAppData =
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    return File(p.join(localAppData, 'FocusFense', 'youtube_sync_ledger_v1.json'));
  }

  Future<void> _ensureLoadedLocked() async {
    if (_loaded) return;
    _loaded = true;
    final File f = _resolveStateFile();
    if (!await f.exists()) {
      _deviceId = 'win-${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
      return;
    }
    try {
      final Object? raw = jsonDecode(await f.readAsString());
      if (raw is! Map) {
        _deviceId = 'win-${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
        return;
      }
      final int nowMs = _now().millisecondsSinceEpoch;
      final String? dev = raw['deviceId'] as String?;
      _deviceId = (dev != null && dev.trim().isNotEmpty)
          ? dev.trim()
          : 'win-${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
      _allIntervals = normalizeIntervals(
        raw['intervals'],
        nowMs: nowMs,
        retention: _retention,
        maximumCount: _maxStoredIntervals,
      );
      _winIntervals = normalizeIntervals(
        raw['winIntervals'],
        nowMs: nowMs,
        retention: _retention,
        maximumCount: _maxStoredIntervals,
      );
      if (raw['budgetPolicy'] is Map) {
        _cachedPolicy = Map<String, Object?>.from(raw['budgetPolicy'] as Map);
      }
      if (raw['policyRevision'] is num) {
        _cachedPolicyRevision = (raw['policyRevision'] as num).toInt();
      }
      if (raw['titleKeywords'] is List) {
        _cachedTitleKeywords = _mergeTitleKeywords(raw['titleKeywords']);
      }
      if (raw['dailyUsageFloor'] is Map) {
        _cachedDailyFloor =
            Map<String, Object?>.from(raw['dailyUsageFloor'] as Map);
      }
    } catch (e) {
      AppLogger.instance.warn('youtube_account_budget: load failed $e');
      if (_deviceId.isEmpty) {
        _deviceId = 'win-${_uuid.v4().replaceAll('-', '').substring(0, 16)}';
      }
    }
  }

  Future<void> _persistStateLocked() async {
    final File f = _resolveStateFile();
    try {
      await f.parent.create(recursive: true);
      final File tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'deviceId': _deviceId,
          'updatedAtMs': _now().millisecondsSinceEpoch,
          'intervals': _allIntervals,
          'winIntervals': _winIntervals,
          if (_cachedPolicy != null) 'budgetPolicy': _cachedPolicy,
          if (_cachedPolicyRevision != null)
            'policyRevision': _cachedPolicyRevision,
          'titleKeywords': _cachedTitleKeywords,
          if (_cachedDailyFloor != null) 'dailyUsageFloor': _cachedDailyFloor,
        }),
      );
      await tmp.rename(f.path);
    } catch (e) {
      AppLogger.instance.warn('youtube_account_budget: persist failed $e');
    }
  }

  Future<void> _updateSharedPythonLedgerLocked({
    required String dayKey,
    required int dbDailySeconds,
    required int cloudUnionSeconds,
  }) async {
    final File f = _resolveLedgerFile();
    try {
      await f.parent.create(recursive: true);
      final File tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'dayKey': dayKey,
          'lastWrittenDbDailySeconds': dbDailySeconds,
          'cloudUnionSeconds': cloudUnionSeconds,
          'updatedAtMs': _now().millisecondsSinceEpoch,
          'writer': 'dart-youtube-account-budget',
        }),
      );
      await tmp.rename(f.path);
    } catch (_) {}
  }

  Future<String?> _readToken() async {
    if (_readTokenOverride != null) return _readTokenOverride!();
    try {
      final String? sec = await _secure.read(key: _tokenKey);
      if (sec != null && sec.trim().isNotEmpty) return sec.trim();
    } catch (_) {}
    return null;
  }

  static List<List<int>> normalizeIntervals(
    Object? raw, {
    required int nowMs,
    Duration retention = _retention,
    int? maximumCount = _maxStoredIntervals,
  }) {
    if (raw is! List) return <List<int>>[];
    final int retentionMs = retention.inMilliseconds;
    final int cutoff = nowMs - retentionMs;
    final int maxFuture = nowMs + 120000;
    final List<List<int>> cleaned = <List<int>>[];
    for (final Object? item in raw) {
      if (item is! List || item.length < 2) continue;
      final Object? a = item[0];
      final Object? b = item[1];
      if (a is! num || b is! num) continue;
      int s = a.toInt();
      int e = b.toInt();
      if (s <= 0 || e <= s) continue;
      if (e - s > retentionMs) s = e - retentionMs;
      if (e < cutoff || s > maxFuture) continue;
      if (s < cutoff) s = cutoff;
      if (e > nowMs) e = nowMs;
      if (e > s) cleaned.add(<int>[s, e]);
    }
    if (cleaned.isEmpty) return <List<int>>[];
    cleaned.sort((List<int> x, List<int> y) {
      final int c = x[0].compareTo(y[0]);
      return c != 0 ? c : x[1].compareTo(y[1]);
    });
    final List<List<int>> merged = <List<int>>[
      <int>[cleaned[0][0], cleaned[0][1]],
    ];
    for (int i = 1; i < cleaned.length; i++) {
      final List<int> iv = cleaned[i];
      if (iv[0] <= merged.last[1]) {
        if (iv[1] > merged.last[1]) merged.last[1] = iv[1];
      } else {
        merged.add(<int>[iv[0], iv[1]]);
      }
    }
    if (maximumCount != null && merged.length > maximumCount) {
      // Compact smallest adjacent gaps progressively up to 60s so no watched time is discarded.
      for (final int tolMs in const <int>[1000, 5000, 15000, 60000]) {
        while (merged.length > maximumCount) {
          int bestIdx = -1;
          int bestGap = tolMs + 1;
          for (int i = 1; i < merged.length; i++) {
            final int gap = merged[i][0] - merged[i - 1][1];
            if (gap >= 0 && gap < bestGap) {
              bestGap = gap;
              bestIdx = i;
            }
          }
          if (bestIdx < 0) break;
          if (merged[bestIdx][1] > merged[bestIdx - 1][1]) {
            merged[bestIdx - 1][1] = merged[bestIdx][1];
          }
          merged.removeAt(bestIdx);
        }
        if (merged.length <= maximumCount) break;
      }
      if (merged.length > maximumCount) {
        return merged.sublist(merged.length - maximumCount);
      }
    }
    return merged;
  }

  static int sumOverlapMs(
    List<List<int>> intervals,
    int windowStartMs,
    int windowEndMs,
  ) {
    if (windowEndMs <= windowStartMs) return 0;
    int total = 0;
    for (final List<int> iv in intervals) {
      final int lo = iv[0] > windowStartMs ? iv[0] : windowStartMs;
      final int hi = iv[1] < windowEndMs ? iv[1] : windowEndMs;
      if (hi > lo) total += (hi - lo);
    }
    return total;
  }

  static bool intervalsCover(
    List<List<int>> container,
    List<List<int>> subset,
  ) {
    for (final List<int> iv in subset) {
      bool covered = false;
      for (final List<int> c in container) {
        if (c[0] <= iv[0] && c[1] >= iv[1]) {
          covered = true;
          break;
        }
      }
      if (!covered) return false;
    }
    return true;
  }

  static List<String> _mergeTitleKeywords(Object? raw) {
    final Set<String> out = <String>{
      '모델링',
      '3d',
      '3d max',
      '3d 맥스',
      '3ds max',
      '3d맥스',
      'blender',
      '블랜더',
      '블렌더',
    };
    if (raw is List) {
      for (final Object? item in raw) {
        if (item is String && item.trim().length >= 2) {
          out.add(item.trim());
        }
      }
    }
    return out.take(100).toList();
  }

  static String _dayKeyFor(DateTime nowLocal, int offsetMinutes) {
    final DateTime shifted =
        nowLocal.toUtc().add(Duration(minutes: offsetMinutes));
    return '${shifted.year.toString().padLeft(4, '0')}-'
        '${shifted.month.toString().padLeft(2, '0')}-'
        '${shifted.day.toString().padLeft(2, '0')}';
  }

  static int _dayStartMsFor(DateTime nowLocal, int offsetMinutes) {
    final Duration offset = Duration(minutes: offsetMinutes);
    final DateTime shifted = nowLocal.toUtc().add(offset);
    final DateTime midnight = DateTime.utc(
      shifted.year,
      shifted.month,
      shifted.day,
    );
    return midnight.subtract(offset).millisecondsSinceEpoch;
  }

  Map<String, Object?>? _parsePolicy(
    Object? rawPolicy, {
    required int? revision,
    required List<String> titleKeywords,
  }) {
    if (rawPolicy is! Map) return null;
    if (rawPolicy['schemaVersion'] != 1 ||
        rawPolicy['resetMode'] != 'calendar_day') {
      return null;
    }
    final Object? daily = rawPolicy['dailyConfig'];
    final Object? hourly = rawPolicy['hourlyConfig'];
    if (daily is! Map || hourly is! Map) return null;
    if (daily['enabled'] is! bool ||
        daily['period'] != 'daily' ||
        daily['minutes'] is! num ||
        hourly['enabled'] is! bool ||
        hourly['period'] != 'hourly' ||
        hourly['minutes'] is! num) {
      return null;
    }
    final int rev = (revision != null && revision >= 0) ? revision : 0;
    final int offsetMinutes = rawPolicy['timezoneOffsetMinutes'] is int
        ? rawPolicy['timezoneOffsetMinutes'] as int
        : _now().timeZoneOffset.inMinutes;
    return <String, Object?>{
      'schemaVersion': 1,
      'revision': rev,
      'resetMode': 'calendar_day',
      'timezoneOffsetMinutes': offsetMinutes,
      'dailyConfig': <String, Object?>{
        'enabled': daily['enabled'],
        'period': 'daily',
        'minutes': daily['minutes'],
      },
      'hourlyConfig': <String, Object?>{
        'enabled': hourly['enabled'],
        'period': 'hourly',
        'minutes': hourly['minutes'],
      },
      'titleKeywords': titleKeywords,
      if (rawPolicy['provenance'] is String)
        'provenance': rawPolicy['provenance'],
    };
  }

  Map<String, Object?>? _extractIosDailyFloor(
    Map<String, dynamic> ytState, {
    required DateTime now,
    required int offsetMinutes,
    required String? accountIdHash,
  }) {
    if (accountIdHash == null || accountIdHash.length != 64) return null;
    final int? rev = (ytState['_rev'] as num?)?.toInt();
    if (rev == null || rev < 0) return null;
    final String dayKey = _dayKeyFor(now, offsetMinutes);
    final Object? days = ytState['days'];
    if (days is! Map) return null;
    final Object? day = days[dayKey];
    if (day is! Map) return null;
    final Object? writers = day['writers'];
    if (writers is! Map) return null;
    int iosUsedSeconds = 0;
    for (final MapEntry<dynamic, dynamic> e in writers.entries) {
      if (e.key is String && (e.key as String).startsWith('ios-')) {
        final int v = (e.value as num?)?.toInt() ?? 0;
        if (v > iosUsedSeconds && v <= 86400) iosUsedSeconds = v;
      }
    }
    if (iosUsedSeconds <= 0) return null;
    final int dayStartMs = _dayStartMsFor(now, offsetMinutes);
    return <String, Object?>{
      'schemaVersion': 1,
      'source': 'youtubeUsage.daily_writers',
      'aggregation': 'largest_writer_lower_bound',
      'accountId': accountIdHash,
      'dayStartMs': dayStartMs,
      'dayEndMs': dayStartMs + const Duration(days: 1).inMilliseconds,
      'asOfMs': now.millisecondsSinceEpoch,
      'usedSeconds': iosUsedSeconds,
      'revision': rev,
    };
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
      final http.StreamedResponse streamed =
          await client.send(req).timeout(const Duration(seconds: 20));
      final String raw =
          await streamed.stream.bytesToString().timeout(const Duration(seconds: 20));
      final Object? decoded = raw.trim().isEmpty ? <String, dynamic>{} : jsonDecode(raw);
      if (streamed.statusCode == 409) {
        throw const _YoutubeSyncConflict();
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

  Future<String?> _resolveAccountIdHash(String token) async {
    if (_cachedTokenForId == token && _cachedAccountIdHash != null) {
      return _cachedAccountIdHash;
    }
    try {
      final Map<String, dynamic> me =
          await _request('GET', '/api/auth/me', token: token);
      final Object? id = me['cloudUserId'];
      if (id is String && id.trim().isNotEmpty) {
        _cachedTokenForId = token;
        _cachedAccountIdHash =
            sha256.convert(utf8.encode(id.trim())).toString();
        return _cachedAccountIdHash;
      }
    } catch (_) {}
    return null;
  }

  /// Record playback seconds sent from `/ingest` (Chrome/Edge/Firefox `content.js`)
  /// into Windows interval telemetry so non-interval extensions also combine with Mac.
  Future<void> recordIngestSeconds({
    required int seconds,
    DateTime? now,
  }) async {
    if (seconds < 1 || seconds > 120) return;
    final DateTime at = now ?? _now();
    await _serialized(() async {
      await _ensureLoadedLocked();
      final int nowMs = at.millisecondsSinceEpoch;
      final int startMs = nowMs - seconds * 1000;
      _winIntervals = normalizeIntervals(
        <List<int>>[
          ..._winIntervals,
          <int>[startMs, nowMs],
        ],
        nowMs: nowMs,
      );
      _allIntervals = normalizeIntervals(
        <List<int>>[
          ..._allIntervals,
          <int>[startMs, nowMs],
        ],
        nowMs: nowMs,
      );
      await _persistStateLocked();
    });
    _scheduleDebouncedPush();
  }

  void _scheduleDebouncedPush() {
    _debounceSyncTimer?.cancel();
    _debounceSyncTimer = Timer(const Duration(seconds: 4), () {
      unawaited(syncWithCloud());
    });
  }

  /// Bidirectional interval-union sync across Windows local telemetry,
  /// `/api/cloud-state/youtubeUsage`, and `/api/cloud-state/focus-fense`.
  Future<Map<String, Object?>> syncWithCloud({
    List<List<int>> incomingWinIntervals = const <List<int>>[],
    bool forcePull = true,
  }) {
    return _serialized(() async {
      await _ensureLoadedLocked();
      final DateTime now = _now();
      final int nowMs = now.millisecondsSinceEpoch;
      final List<List<int>> normalizedIncoming = normalizeIntervals(
        incomingWinIntervals,
        nowMs: nowMs,
      );
      if (normalizedIncoming.isNotEmpty) {
        _winIntervals = normalizeIntervals(
          <List<int>>[..._winIntervals, ...normalizedIncoming],
          nowMs: nowMs,
        );
        _allIntervals = normalizeIntervals(
          <List<int>>[..._allIntervals, ...normalizedIncoming],
          nowMs: nowMs,
        );
        await _persistStateLocked();
      }

      final String? token = await _readToken();
      bool cloudConfirmed = false;
      final bool shouldHitCloud =
          forcePull ||
          normalizedIncoming.isNotEmpty ||
          _lastCloudPullAt == null ||
          now.difference(_lastCloudPullAt!) >= const Duration(seconds: 15);

      if (token != null && token.isNotEmpty && shouldHitCloud) {
        try {
          cloudConfirmed = await _syncCloudRoundTripLocked(
            token: token,
            now: now,
          );
          _lastCloudPullAt = now;
        } catch (e) {
          AppLogger.instance.warn('youtube_account_budget: cloud sync err $e');
        }
      }

      final int offsetMinutes =
          (_cachedPolicy?['timezoneOffsetMinutes'] as int?) ??
          now.timeZoneOffset.inMinutes;
      final int dayStartMs = _dayStartMsFor(now, offsetMinutes);
      final int dayEndMs = dayStartMs + const Duration(days: 1).inMilliseconds;
      final int rollingStartMs = nowMs - const Duration(hours: 1).inMilliseconds;

      final int intervalDailyMs = sumOverlapMs(_allIntervals, dayStartMs, dayEndMs);
      final int iosFloorSec =
          (_cachedDailyFloor?['usedSeconds'] as int?) ?? 0;
      final int combinedDailyMs = intervalDailyMs > iosFloorSec * 1000
          ? intervalDailyMs
          : iosFloorSec * 1000;
      final int combinedRollingMs =
          sumOverlapMs(_allIntervals, rollingStartMs, nowMs);

      final int combinedDailySec = combinedDailyMs ~/ 1000;
      final int combinedHourlySec = combinedRollingMs ~/ 1000;

      await _reflectTotalsIntoDbLocked(
        now: now,
        dayKey: _dayKeyFor(now, offsetMinutes),
        combinedDailySec: combinedDailySec,
        combinedHourlySec: combinedHourlySec,
      );
      await _persistStateLocked();

      if (_clientOverride == null) {
        await RewardDelayGateService.instance.refreshGateCacheIfStale();
      }
      final bool rewardGateLocked =
          _clientOverride == null &&
          RewardDelayGateService.instance.isGeneralYoutubeGateLockedSync;
      final BedtimeSlowdownStatus slowdown = BedtimeSlowdownPolicy.evaluate(
        rules: BedtimeSlowdownService.instance.currentRules,
        now: now,
      );
      final Map<String, Object?>? effectivePolicy = _policyForResponse(
        _cachedPolicy,
        slowdown: slowdown,
        rewardGateLocked: rewardGateLocked,
      );
      return <String, Object?>{
        'ok': true,
        'shared': true,
        'accountProofRecorded':
            normalizedIncoming.isEmpty ? true : cloudConfirmed,
        'intervals': _allIntervals,
        if (effectivePolicy != null) 'budgetPolicy': effectivePolicy,
        'titleKeywords': _cachedTitleKeywords,
        'policyShared': effectivePolicy != null,
        if (_cachedPolicyRevision != null)
          'policyRevision': _cachedPolicyRevision,
        if (_cachedDailyFloor != null) 'dailyUsageFloor': _cachedDailyFloor,
        'actualDailyMs': combinedDailyMs,
        'actualRollingMs': combinedRollingMs,
        'bedtimeSlowdownActive':
            slowdown.bedtimeSlowdownActive || rewardGateLocked,
        'rewardDelayGateActive': rewardGateLocked,
        'bedtimeSlowdownPhase': slowdown.phase,
      };
    });
  }

  Future<bool> _syncCloudRoundTripLocked({
    required String token,
    required DateTime now,
  }) async {
    final int nowMs = now.millisecondsSinceEpoch;
    final String? accountHash = await _resolveAccountIdHash(token);

    bool ytOk = false;
    bool ffOk = false;

    // 1. Sync `/api/cloud-state/youtubeUsage` (`playbackIntervals` + `days[dayKey].writers`)
    for (int attempt = 0; attempt < 3; attempt++) {
      final Map<String, dynamic> resp =
          await _request('GET', '/api/cloud-state/youtubeUsage', token: token);
      final Map<String, dynamic> ytDoc = resp['state'] is Map
          ? (resp['state'] as Map).cast<String, dynamic>()
          : <String, dynamic>{'_rev': 0, 'schemaVersion': 1};
      final List<List<int>> remoteYtIvs = normalizeIntervals(
        ytDoc['playbackIntervals'],
        nowMs: nowMs,
      );

      // Also fetch focus-fense doc before writing so we push unified intervals to both.
      final Map<String, dynamic> ffResp =
          await _request('GET', '/api/cloud-state/focus-fense', token: token);
      final Map<String, dynamic> ffDoc = ffResp['state'] is Map
          ? (ffResp['state'] as Map).cast<String, dynamic>()
          : <String, dynamic>{'_rev': 0};
      final Map<String, dynamic> ffYt =
          ffDoc['focusFenseYoutubeBudgetV1'] is Map
          ? (ffDoc['focusFenseYoutubeBudgetV1'] as Map).cast<String, dynamic>()
          : <String, dynamic>{};
      final List<List<int>> remoteFfIvs = normalizeIntervals(
        ffYt['intervals'],
        nowMs: nowMs,
      );

      final Object? rawPolicy = ffDoc['focusFenseYoutubeBudgetPolicyV1'];
      final int? ffRev = (ffDoc['_rev'] as num?)?.toInt();
      if (rawPolicy is Map) {
        _cachedTitleKeywords = _mergeTitleKeywords(rawPolicy['titleKeywords']);
        final Map<String, Object?>? parsedPolicy = _parsePolicy(
          rawPolicy,
          revision: ffRev,
          titleKeywords: _cachedTitleKeywords,
        );
        if (parsedPolicy != null) {
          _cachedPolicy = parsedPolicy;
          _cachedPolicyRevision = ffRev;
        }
      }

      final int offsetMinutes =
          (_cachedPolicy?['timezoneOffsetMinutes'] as int?) ??
          now.timeZoneOffset.inMinutes;
      _cachedDailyFloor = _extractIosDailyFloor(
        ytDoc,
        now: now,
        offsetMinutes: offsetMinutes,
        accountIdHash: accountHash,
      );

      final List<List<int>> union = normalizeIntervals(
        <List<int>>[
          ..._allIntervals,
          ..._winIntervals,
          ...remoteYtIvs,
          ...remoteFfIvs,
        ],
        nowMs: nowMs,
      );
      _allIntervals = union;

      final String dayKey = _dayKeyFor(now, offsetMinutes);
      final int dayStartMs = _dayStartMsFor(now, offsetMinutes);
      final int dayEndMs = dayStartMs + const Duration(days: 1).inMilliseconds;
      final int winTodaySec =
          sumOverlapMs(_winIntervals, dayStartMs, dayEndMs) ~/ 1000;

      final Map<String, dynamic> nextDays =
          ytDoc['days'] is Map
          ? Map<String, dynamic>.from(ytDoc['days'] as Map)
          : <String, dynamic>{};
      final Map<String, dynamic> todayEntry = nextDays[dayKey] is Map
          ? Map<String, dynamic>.from(nextDays[dayKey] as Map)
          : <String, dynamic>{};
      final Map<String, dynamic> writers = todayEntry['writers'] is Map
          ? Map<String, dynamic>.from(todayEntry['writers'] as Map)
          : <String, dynamic>{};
      final int prevWinWriter = (writers[_deviceId] as num?)?.toInt() ?? 0;
      final int targetWinWriter =
          winTodaySec > prevWinWriter ? winTodaySec : prevWinWriter;

      final bool needYtPut =
          !intervalsCover(remoteYtIvs, union) ||
          (targetWinWriter > 0 && targetWinWriter > prevWinWriter);
      if (!needYtPut) {
        ytOk = true;
      } else {
        if (targetWinWriter > 0) {
          writers[_deviceId] = targetWinWriter;
          todayEntry['writers'] = writers;
          nextDays[dayKey] = todayEntry;
        }
        final Map<String, Object?> nextYt = <String, Object?>{
          ...ytDoc,
          '_rev': (ytDoc['_rev'] as num?)?.toInt() ?? 0,
          'schemaVersion': (ytDoc['schemaVersion'] as num?)?.toInt() ?? 1,
          'playbackIntervals': union,
          'days': nextDays,
        };
        try {
          await _request(
            'PUT',
            '/api/cloud-state/youtubeUsage',
            token: token,
            body: nextYt,
          );
          ytOk = true;
        } on _YoutubeSyncConflict {
          if (attempt == 2) rethrow;
          continue;
        }
      }

      final bool needFfPut = !intervalsCover(remoteFfIvs, union);
      if (!needFfPut) {
        ffOk = true;
      } else {
        final Map<String, Object?> nextFf = <String, Object?>{
          ...ffDoc,
          '_rev': (ffDoc['_rev'] as num?)?.toInt() ?? 0,
          'focusFenseYoutubeBudgetV1': <String, Object?>{
            ...ffYt,
            'schemaVersion': 1,
            'updatedAt': now.toUtc().toIso8601String(),
            'intervals': union,
          },
        };
        try {
          await _request(
            'PUT',
            '/api/cloud-state/focus-fense',
            token: token,
            body: nextFf,
          );
          ffOk = true;
        } on _YoutubeSyncConflict {
          if (attempt == 2) rethrow;
          continue;
        }
      }

      if (ytOk && ffOk) break;
    }
    return ytOk && ffOk;
  }

  Future<void> _reflectTotalsIntoDbLocked({
    required DateTime now,
    required String dayKey,
    required int combinedDailySec,
    required int combinedHourlySec,
  }) async {
    if (_dbSyncOverride != null) {
      await _dbSyncOverride!(combinedDailySec, combinedHourlySec, now);
      await _updateSharedPythonLedgerLocked(
        dayKey: dayKey,
        dbDailySeconds: combinedDailySec,
        cloudUnionSeconds: combinedDailySec,
      );
      _onQuotaUpdatedOverride?.call();
      return;
    }
    try {
      final int periodHours = await UsageBucketConfigService.instance
          .getPeriodHours();
      final int writtenMaxDaily = await LocalDatabase.instance
          .applyYoutubeCombinedFloor(
            dailySeconds: combinedDailySec,
            hourlySeconds: combinedHourlySec,
            nowLocal: now,
            periodHours: periodHours,
          );
      await _updateSharedPythonLedgerLocked(
        dayKey: dayKey,
        dbDailySeconds: writtenMaxDaily,
        cloudUnionSeconds: combinedDailySec,
      );
      unawaited(UsageQuotaEnforcerService.instance.evaluateAndApply());
    } catch (e) {
      AppLogger.instance.warn('youtube_account_budget: DB reflect err $e');
    }
  }

  static Map<String, Object?>? _policyForResponse(
    Map<String, Object?>? base, {
    required BedtimeSlowdownStatus slowdown,
    bool rewardGateLocked = false,
  }) {
    if (base == null) return null;
    if (!slowdown.bedtimeSlowdownActive && !rewardGateLocked) return base;
    return <String, Object?>{
      ...base,
      'bedtimeSlowdownActive': true,
      'rewardDelayGateActive': rewardGateLocked,
      'bedtimeSlowdownPhase': slowdown.phase,
      'dailyConfig': <String, Object?>{
        ...?(base['dailyConfig'] as Map?)?.cast<String, Object?>(),
        'enabled': true,
        'period': 'daily',
        'minutes': 0.001,
      },
      'hourlyConfig': <String, Object?>{
        ...?(base['hourlyConfig'] as Map?)?.cast<String, Object?>(),
        'enabled': true,
        'period': 'hourly',
        'minutes': 0.001,
      },
    };
  }

  Future<Map<String, Object?>> getPolicyResponse(int boundPort) async {
    final Map<String, Object?> syncSnap = await syncWithCloud(forcePull: false);
    final BedtimeSlowdownStatus slowdown = BedtimeSlowdownPolicy.evaluate(
      rules: BedtimeSlowdownService.instance.currentRules,
      now: _now(),
    );
    final bool rewardGateLocked =
        _clientOverride == null &&
        RewardDelayGateService.instance.isGeneralYoutubeGateLockedSync;
    return <String, Object?>{
      'ok': true,
      'policyEndpointVersion': 1,
      'port': boundPort,
      if (syncSnap['budgetPolicy'] != null)
        'budgetPolicy': syncSnap['budgetPolicy'],
      'titleKeywords': syncSnap['titleKeywords'] ?? _cachedTitleKeywords,
      'bedtimeSlowdownActive':
          slowdown.bedtimeSlowdownActive || rewardGateLocked,
      'rewardDelayGateActive': rewardGateLocked,
      'bedtimeSlowdownPhase': slowdown.phase,
    };
  }

  Future<Map<String, Object?>> requestPlaybackLease({
    required String deviceId,
    required String requestId,
  }) {
    return _serialized(() async {
      await _ensureLoadedLocked();
      final DateTime now = _now();
      final String? token = await _readToken();
      if (token != null &&
          token.isNotEmpty &&
          (_lastCloudPullAt == null ||
              now.difference(_lastCloudPullAt!) >=
                  const Duration(seconds: 10))) {
        try {
          await _syncCloudRoundTripLocked(token: token, now: now);
          _lastCloudPullAt = now;
        } catch (_) {}
      }

      final int nowMs = now.millisecondsSinceEpoch;
      final int offsetMinutes =
          (_cachedPolicy?['timezoneOffsetMinutes'] as int?) ??
          now.timeZoneOffset.inMinutes;
      final int dayStartMs = _dayStartMsFor(now, offsetMinutes);
      final int dayEndMs = dayStartMs + const Duration(days: 1).inMilliseconds;
      final int rollingStartMs = nowMs - const Duration(hours: 1).inMilliseconds;

      final int intervalDailyMs = sumOverlapMs(_allIntervals, dayStartMs, dayEndMs);
      final int iosFloorSec =
          (_cachedDailyFloor?['usedSeconds'] as int?) ?? 0;
      final int actualDailyMs = intervalDailyMs > iosFloorSec * 1000
          ? intervalDailyMs
          : iosFloorSec * 1000;
      final int actualRollingMs =
          sumOverlapMs(_allIntervals, rollingStartMs, nowMs);

      final Map<String, Object?>? policy = _cachedPolicy;
      final bool dailyEnabled =
          (policy?['dailyConfig'] as Map?)?['enabled'] == true;
      final double dailyMin =
          ((policy?['dailyConfig'] as Map?)?['minutes'] as num?)?.toDouble() ??
          20.0;
      final bool hourlyEnabled =
          (policy?['hourlyConfig'] as Map?)?['enabled'] == true;
      final double hourlyMin =
          ((policy?['hourlyConfig'] as Map?)?['minutes'] as num?)?.toDouble() ??
          10.0;

      if (_clientOverride == null) {
        await RewardDelayGateService.instance.refreshGateCacheIfStale();
      }
      final bool rewardGateLocked =
          _clientOverride == null &&
          RewardDelayGateService.instance.isGeneralYoutubeGateLockedSync;
      final BedtimeSlowdownStatus slowdown = BedtimeSlowdownPolicy.evaluate(
        rules: BedtimeSlowdownService.instance.currentRules,
        now: now,
      );
      final bool dailyExceeded =
          dailyEnabled && actualDailyMs >= (dailyMin * 60000).round();
      final bool hourlyExceeded =
          hourlyEnabled && actualRollingMs >= (hourlyMin * 60000).round();
      final bool allowed =
          !dailyExceeded &&
          !hourlyExceeded &&
          !slowdown.bedtimeSlowdownActive &&
          !rewardGateLocked;
      final String grantId =
          'ff_${_uuid.v4().replaceAll('-', '').substring(0, 20)}';

      return <String, Object?>{
        'ok': true,
        'schemaVersion': _leaseSchemaVersion,
        'billingMode': _leaseBillingMode,
        'qualificationMs': _leaseQualificationMs,
        'quantumMs': _leaseQuantumMs,
        'allowed': allowed,
        if (rewardGateLocked)
          'reason': 'reward_delay_gate'
        else if (slowdown.bedtimeSlowdownActive)
          'reason': 'bedtime_slowdown',
        'bedtimeSlowdownActive':
            slowdown.bedtimeSlowdownActive || rewardGateLocked,
        'rewardDelayGateActive': rewardGateLocked,
        'bedtimeSlowdownPhase': slowdown.phase,
        'deviceId': deviceId,
        'requestId': requestId,
        if (allowed) 'grantId': grantId,
        if (allowed) 'startMs': nowMs,
        if (allowed) 'endMs': nowMs + _leaseQuantumMs,
        'serverNowMs': nowMs,
        'actualDailyMs': actualDailyMs,
        'actualRollingMs': actualRollingMs,
        'protectedDailyMs': actualDailyMs + (allowed ? _leaseQuantumMs : 0),
        'protectedRollingMs':
            actualRollingMs + (allowed ? _leaseQuantumMs : 0),
        'reservedUnconfirmedRollingMs': 0,
        'reservedUpcomingMs': 0,
        'policy': <String, Object?>{
          'timeZone': offsetMinutes == 0 ? 'UTC' : 'Asia/Seoul',
        },
      };
    });
  }

  Future<Map<String, Object?>> reportPlaybackLease({
    required String deviceId,
    required String grantId,
    required String reportId,
    required List<List<int>> intervals,
  }) async {
    final Map<String, Object?> syncRes = await syncWithCloud(
      incomingWinIntervals: intervals,
      forcePull: true,
    );
    final DateTime now = _now();
    final int nowMs = now.millisecondsSinceEpoch;
    final int actualDailyMs = (syncRes['actualDailyMs'] as int?) ?? 0;
    final int actualRollingMs = (syncRes['actualRollingMs'] as int?) ?? 0;
    final int offsetMinutes =
        ((syncRes['budgetPolicy'] as Map?)?['timezoneOffsetMinutes'] as int?) ??
        now.timeZoneOffset.inMinutes;

    return <String, Object?>{
      'ok': true,
      'accepted': true,
      'schemaVersion': _leaseSchemaVersion,
      'billingMode': _leaseBillingMode,
      'qualificationMs': _leaseQualificationMs,
      'quantumMs': _leaseQuantumMs,
      'deviceId': deviceId,
      'grantId': grantId,
      'reportId': reportId,
      'serverNowMs': nowMs,
      'actualDailyMs': actualDailyMs,
      'actualRollingMs': actualRollingMs,
      'protectedDailyMs': actualDailyMs,
      'protectedRollingMs': actualRollingMs,
      'reservedUnconfirmedRollingMs': 0,
      'reservedUpcomingMs': 0,
      'policy': <String, Object?>{
        'timeZone': offsetMinutes == 0 ? 'UTC' : 'Asia/Seoul',
      },
    };
  }
}

final class _YoutubeSyncConflict implements Exception {
  const _YoutubeSyncConflict();
}
