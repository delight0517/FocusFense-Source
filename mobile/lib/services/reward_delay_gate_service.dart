import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'game_daily_budget_service.dart';
import '../pomodoro_app/services/cloud_account_service.dart';
import 'local_database.dart';

typedef RewardUsageReader = Future<int> Function(String subject, DateTime day);

class RewardDelayCondition {
  const RewardDelayCondition({
    required this.id,
    required this.label,
    required this.requiredMinutes,
    required this.targets,
    this.enabled = true,
  });

  final String id;
  final String label;
  final int requiredMinutes;
  final List<String> targets;
  final bool enabled;

  RewardDelayCondition copyWith({
    String? id,
    String? label,
    int? requiredMinutes,
    List<String>? targets,
    bool? enabled,
  }) {
    return RewardDelayCondition(
      id: id ?? this.id,
      label: label ?? this.label,
      requiredMinutes: requiredMinutes ?? this.requiredMinutes,
      targets: targets ?? this.targets,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    'requiredMinutes': requiredMinutes,
    'targets': targets,
    'enabled': enabled,
  };

  static RewardDelayCondition? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String id = '${raw['id'] ?? ''}'.trim();
    final String label = '${raw['label'] ?? ''}'.trim();
    final int mins = (raw['requiredMinutes'] as num?)?.toInt() ?? 15;
    final List<String> targets =
        ((raw['targets'] as List?) ?? const <Object?>[])
            .map((e) => e.toString().trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList();
    if (id.isEmpty || label.isEmpty || targets.isEmpty) return null;
    return RewardDelayCondition(
      id: id,
      label: label,
      requiredMinutes: mins.clamp(1, 720),
      targets: targets,
      enabled: raw['enabled'] != false,
    );
  }
}

class RewardDelayConditionProgress {
  const RewardDelayConditionProgress({
    required this.condition,
    required this.usedSeconds,
    required this.requiredSeconds,
    required this.remainingSeconds,
    required this.progress,
    required this.met,
  });

  final RewardDelayCondition condition;
  final int usedSeconds;
  final int requiredSeconds;
  final int remainingSeconds;
  final double progress;
  final bool met;

  int get remainingMinutes => (remainingSeconds / 60).ceil();

  Map<String, Object?> toJson() => <String, Object?>{
    'id': condition.id,
    'label': condition.label,
    'requiredMinutes': condition.requiredMinutes,
    'targets': condition.targets,
    'enabled': condition.enabled,
    'usedSeconds': usedSeconds,
    'requiredSeconds': requiredSeconds,
    'remainingSeconds': remainingSeconds,
    'remainingMinutes': remainingMinutes,
    'progress': progress,
    'met': met,
  };
}

class RewardDelayGateStatus {
  const RewardDelayGateStatus({
    required this.enabled,
    required this.blockGames,
    required this.blockGeneralYoutube,
    required this.blockWebtoons,
    required this.metCount,
    required this.totalEnabledCount,
    required this.overallProgress,
    required this.conditions,
    required this.unlockedToday,
    required this.gateActive,
  });

  final bool enabled;
  final bool blockGames;
  final bool blockGeneralYoutube;
  final bool blockWebtoons;
  final int metCount;
  final int totalEnabledCount;
  final double overallProgress;
  final List<RewardDelayConditionProgress> conditions;
  final bool unlockedToday;
  final bool gateActive;

  Map<String, Object?> toJson() => <String, Object?>{
    'enabled': enabled,
    'blockGames': blockGames,
    'blockGeneralYoutube': blockGeneralYoutube,
    'blockWebtoons': blockWebtoons,
    'metCount': metCount,
    'totalEnabledCount': totalEnabledCount,
    'overallProgress': overallProgress,
    'unlockedToday': unlockedToday,
    'gateActive': gateActive,
    'conditions': conditions.map((c) => c.toJson()).toList(),
  };
}

/// Daily Reward Delay Gate:
/// Blocks Games, General YouTube, and Webtoons until all enabled daily
/// prerequisite conditions (e.g. Millie Reading 20m, AIEB Writing 15m,
/// Study/Work Apps 120m) are fulfilled today.
final class RewardDelayGateService {
  RewardDelayGateService._()
    : _clock = null,
      _loadOverride = null,
      _saveOverride = null,
      _readUsageOverride = null;

  RewardDelayGateService.forTesting({
    required DateTime Function() clock,
    required Future<Map<String, Object?>?> Function() load,
    required Future<void> Function(Map<String, Object?>) save,
    required RewardUsageReader readUsage,
  }) : _clock = clock,
       _loadOverride = load,
       _saveOverride = save,
       _readUsageOverride = readUsage;

  static final RewardDelayGateService instance = RewardDelayGateService._();

  static const String _prefsKey = 'reward_delay_gate_v1';

  static const List<RewardDelayCondition> defaultConditions =
      <RewardDelayCondition>[
        RewardDelayCondition(
          id: 'millie_reading',
          label: '밀리의 서재 독서',
          requiredMinutes: 20,
          targets: <String>[
            'millie.exe',
            'millie_viewer.exe',
            'millie-desktop.exe',
            'millie.co.kr',
            'www.millie.co.kr',
          ],
          enabled: true,
        ),
        RewardDelayCondition(
          id: 'aieb_writing',
          label: 'AIEB 글쓰기',
          requiredMinutes: 15,
          targets: <String>[
            'aieducationalbook.exe',
            'aieb.exe',
            'ai-educational-book.exe',
            'aieducationalbook',
          ],
          enabled: true,
        ),
        RewardDelayCondition(
          id: 'study_work',
          label: '작업 (공부 앱)',
          requiredMinutes: 120,
          targets: <String>[
            'photoshop.exe',
            'blender.exe',
            'unrealeditor.exe',
            'ue5editor.exe',
            'ue4editor.exe',
            'code.exe',
            'devenv.exe',
            'rider64.exe',
          ],
          enabled: true,
        ),
      ];

  final DateTime Function()? _clock;
  final Future<Map<String, Object?>?> Function()? _loadOverride;
  final Future<void> Function(Map<String, Object?>)? _saveOverride;
  final RewardUsageReader? _readUsageOverride;

  bool _cachedGateActive = true;
  bool _cachedBlockGames = true;
  bool _cachedBlockGeneralYoutube = true;
  bool _cachedBlockWebtoons = true;
  DateTime? _lastCacheRefreshAt;
  final Set<String> _configuredWindowsStudyAppExes = <String>{};
  final StreamController<RewardDelayGateStatus> _changes =
      StreamController<RewardDelayGateStatus>.broadcast();

  Stream<RewardDelayGateStatus> get changes => _changes.stream;

  bool get isGateActiveSync => _cachedGateActive;
  bool get isGameGateLockedSync => _cachedGateActive && _cachedBlockGames;
  bool get isGeneralYoutubeGateLockedSync =>
      _cachedGateActive && _cachedBlockGeneralYoutube;
  bool get isWebtoonGateLockedSync => _cachedGateActive && _cachedBlockWebtoons;

  /// True only for explicitly configured Windows app targets in enabled gate conditions.
  /// Matching is exact after the same executable normalization used by quota tracking.
  bool isTrackedWindowsApp(String executable) {
    final String normalized = GameDailyBudgetService.canonicalExe(executable);
    return normalized.isNotEmpty &&
        _configuredWindowsStudyAppExes.contains(normalized);
  }

  DateTime get _now => (_clock ?? DateTime.now)();

  Map<String, Object?> _defaultConfigMap() => <String, Object?>{
    'enabled': true,
    'blockGames': true,
    'blockGeneralYoutube': true,
    'blockWebtoons': true,
    'conditions': defaultConditions.map((c) => c.toJson()).toList(),
  };

  Future<Map<String, Object?>> loadConfig() async {
    if (_loadOverride != null) {
      final Map<String, Object?>? ext = await _loadOverride();
      if (ext != null) return _normalizeConfig(ext);
      return _defaultConfigMap();
    }
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_prefsKey);
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          final Map<String, Object?> normalized =
              _normalizeConfig(Map<String, Object?>.from(decoded));
          if (jsonEncode(normalized) != jsonEncode(decoded)) {
            await prefs.setString(_prefsKey, jsonEncode(normalized));
            unawaited(_writePolicyMirror(normalized));
          }
          return normalized;
        }
      } catch (_) {}
    }
    // Auto-seed user's default 3-condition setup on first run
    final Map<String, Object?> seeded = _defaultConfigMap();
    await prefs.setString(_prefsKey, jsonEncode(seeded));
    unawaited(_writePolicyMirror(seeded));
    return seeded;
  }

  Map<String, Object?> _normalizeConfig(Map<String, Object?> raw) {
    // The daily eligibility rule is fixed: users cannot delete, disable, or
    // lower a prerequisite to unlock games early. Keep the three canonical
    // criteria mandatory, regardless of legacy or edited local config.
    return <String, Object?>{
      'enabled': true,
      'blockGames': true,
      'blockGeneralYoutube': raw['blockGeneralYoutube'] != false,
      'blockWebtoons': raw['blockWebtoons'] != false,
      'conditions': defaultConditions.map((c) => c.toJson()).toList(),
    };
  }

  Future<RewardDelayGateStatus> saveConfig({
    required bool enabled,
    required bool blockGames,
    required bool blockGeneralYoutube,
    required bool blockWebtoons,
    required List<RewardDelayCondition> conditions,
  }) async {
    final Map<String, Object?> payload = <String, Object?>{
      'enabled': true,
      'blockGames': true,
      'blockGeneralYoutube': blockGeneralYoutube,
      'blockWebtoons': blockWebtoons,
      'conditions': (conditions.isEmpty ? defaultConditions : conditions)
          .map((c) => c.toJson())
          .toList(),
      'updatedAtIso': _now.toIso8601String(),
    };
    if (_saveOverride != null) {
      await _saveOverride(payload);
    } else {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode(payload));
      await _writePolicyMirror(payload);
    }
    final RewardDelayGateStatus st = await status();
    if (!_changes.isClosed) _changes.add(st);
    return st;
  }

  Future<RewardDelayGateStatus> resetToDefaultPreset() => saveConfig(
    enabled: true,
    blockGames: true,
    blockGeneralYoutube: true,
    blockWebtoons: true,
    conditions: defaultConditions,
  );

  Future<void> _writePolicyMirror(Map<String, Object?> payload) async {
    try {
      if (!Platform.isWindows && !Platform.isMacOS) return;
      final String base = Platform.isWindows
          ? (Platform.environment['LOCALAPPDATA'] ?? '')
          : '${Platform.environment['HOME'] ?? ''}/Library/Application Support';
      if (base.isEmpty) return;
      final Directory dir = Directory(
        '$base${Platform.pathSeparator}FocusFense',
      );
      if (!await dir.exists()) await dir.create(recursive: true);
      final File f = File(
        '${dir.path}${Platform.pathSeparator}reward_delay_gate_policy.json',
      );
      await f.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
      );
    } catch (_) {}
  }

  Future<int> _readSubjectSeconds(String subject, DateTime day) {
    if (_readUsageOverride != null) {
      return _readUsageOverride(subject, day);
    }
    return LocalDatabase.instance.usageDailyFgTotal(subject, day);
  }

  Future<int> _computeConditionSeconds(
    RewardDelayCondition cond,
    DateTime today,
  ) async {
    int total = 0;
    final Set<String> seenSubjects = <String>{};
    for (final String rawTarget in cond.targets) {
      final String t = rawTarget.trim().toLowerCase();
      if (t.isEmpty) continue;
      final bool looksLikeWebDomain =
          t.contains('.') && !t.endsWith('.exe') && !t.endsWith('.app');
      if (looksLikeWebDomain) {
        final String webSubj = LocalDatabase.usageSubjectForWebHost(t);
        if (seenSubjects.add(webSubj)) {
          total += await _readSubjectSeconds(webSubj, today);
        }
      } else {
        final String exe = GameDailyBudgetService.canonicalExe(t);
        final List<String> candidateSubjects = <String>[
          'app|win|$exe',
          // Older Windows rows stored an empty display-name delimiter.
          'app|win|$exe|',
          'win|$exe',
          'app|$exe',
          exe,
        ];
        int sec = 0;
        for (final String subject in candidateSubjects) {
          if (!seenSubjects.add(subject)) continue;
          sec = await _readSubjectSeconds(subject, today);
          if (sec > 0) break;
        }
        total += sec;
      }
    }
    if (cond.id == 'study_work') {
      total += await _readSubjectSeconds(
        'study|youtube|verified_playback',
        today,
      );
    }
    return total;
  }

  Future<RewardDelayGateStatus> status() async {
    final Map<String, Object?> cfg = await loadConfig();
    final bool enabled = cfg['enabled'] == true;
    final bool blockGames = cfg['blockGames'] == true;
    final bool blockGeneralYoutube = cfg['blockGeneralYoutube'] == true;
    final bool blockWebtoons = cfg['blockWebtoons'] == true;
    final List<RewardDelayCondition> conds =
        ((cfg['conditions'] as List?) ?? const <Object?>[])
            .map(RewardDelayCondition.fromJson)
            .whereType<RewardDelayCondition>()
            .toList();

    final Set<String> windowsStudyApps = <String>{};
    for (final RewardDelayCondition condition in conds) {
      if (!condition.enabled) continue;
      for (final String rawTarget in condition.targets) {
        final String target = rawTarget.trim().toLowerCase();
        final bool isWebDomain =
            target.contains('.') && !target.endsWith('.exe');
        if (target.isEmpty || isWebDomain) continue;
        final String exe = GameDailyBudgetService.canonicalExe(target);
        if (exe.isNotEmpty) windowsStudyApps.add(exe);
      }
    }
    _configuredWindowsStudyAppExes
      ..clear()
      ..addAll(windowsStudyApps);

    final DateTime now = _now;
    final DateTime today = DateTime(now.year, now.month, now.day);
    final List<RewardDelayConditionProgress> progressList =
        <RewardDelayConditionProgress>[];

    bool allMet = true;
    int metCount = 0;
    int totalEnabledCount = 0;
    double progressSum = 0.0;
    for (final RewardDelayCondition c in conds) {
      final int usedSec = await _computeConditionSeconds(c, today);
      final int reqSec = c.requiredMinutes * 60;
      final int remSec = (reqSec - usedSec).clamp(0, reqSec);
      final double prog = (usedSec / reqSec).clamp(0.0, 1.0);
      final bool met = usedSec >= reqSec;
      if (c.enabled) {
        totalEnabledCount++;
        progressSum += prog;
        if (met) {
          metCount++;
        } else {
          allMet = false;
        }
      }
      progressList.add(
        RewardDelayConditionProgress(
          condition: c,
          usedSeconds: usedSec,
          requiredSeconds: reqSec,
          remainingSeconds: remSec,
          progress: prog,
          met: met,
        ),
      );
    }

    final bool unlockedToday = !enabled || allMet;
    final bool gateActive = enabled && !unlockedToday;
    final double overallProgress = totalEnabledCount > 0
        ? (progressSum / totalEnabledCount).clamp(0.0, 1.0)
        : 1.0;
    final bool changed =
        _cachedGateActive != gateActive ||
        _cachedBlockGeneralYoutube != blockGeneralYoutube ||
        _cachedBlockWebtoons != blockWebtoons;

    _cachedGateActive = gateActive;
    _cachedBlockGames = blockGames;
    _cachedBlockGeneralYoutube = blockGeneralYoutube;
    _cachedBlockWebtoons = blockWebtoons;
    _lastCacheRefreshAt = now;

    final RewardDelayGateStatus st = RewardDelayGateStatus(
      enabled: enabled,
      blockGames: blockGames,
      blockGeneralYoutube: blockGeneralYoutube,
      blockWebtoons: blockWebtoons,
      metCount: metCount,
      totalEnabledCount: totalEnabledCount,
      overallProgress: overallProgress,
      conditions: progressList,
      unlockedToday: unlockedToday,
      gateActive: gateActive,
    );
    if (changed && !_changes.isClosed) {
      _changes.add(st);
    }
    if (_loadOverride == null) {
      unawaited(_syncCloudGameRewardGate(st));
    }
    return st;
  }

  DateTime? _lastCloudGatePushAt;
  bool? _lastCloudGateAllowed;
  bool? _lastCloudGateEnforced;

  Future<void> _syncCloudGameRewardGate(RewardDelayGateStatus st) async {
    try {
      final String? blueCloudToken =
          CloudAccountService.instance.expeditionLinkAccessToken;
      if (blueCloudToken == null) return;
      final bool enforced = st.enabled && st.blockGames;
      final bool allowed = st.unlockedToday;
      final DateTime now = DateTime.now();
      final bool changed =
          _lastCloudGateAllowed != allowed ||
          _lastCloudGateEnforced != enforced;
      if (!changed &&
          _lastCloudGatePushAt != null &&
          now.difference(_lastCloudGatePushAt!) < const Duration(seconds: 25)) {
        return;
      }

      String? robloxUserId;
      if (Platform.isWindows) {
        final String localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
        if (localAppData.isNotEmpty) {
          final File f = File(
            '$localAppData\\Roblox\\LocalStorage\\appStorage.json',
          );
          if (await f.exists()) {
            final Object? dec = jsonDecode(await f.readAsString());
            if (dec is Map && dec['UserId'] != null) {
              robloxUserId = dec['UserId'].toString().trim();
            }
          }
        }
      }
      if (robloxUserId == null || !RegExp(r'^\d+$').hasMatch(robloxUserId)) {
        return;
      }

      _lastCloudGatePushAt = now;
      _lastCloudGateAllowed = allowed;
      _lastCloudGateEnforced = enforced;

      final HttpClient client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 3);
      try {
        final HttpClientRequest req = await client.postUrl(
          Uri.parse(
            'https://desktop-expedition-sync.rogan2534.workers.dev/api/roblox/game-gate',
          ),
        );
        req.headers.contentType = ContentType.json;
        req.headers.set('X-BlueCloud-Token', blueCloudToken);
        req.write(
          jsonEncode(<String, Object?>{
            'roblox_user_id': robloxUserId,
            'enforced': enforced,
            'allowed': allowed,
            'reason': st.gateActive ? 'reward_delay_gate' : 'ok',
          }),
        );
        await req.close().timeout(const Duration(seconds: 4));
      } finally {
        client.close(force: true);
      }
    } catch (_) {}
  }

  Future<void> refreshGateCacheIfStale({
    Duration maxAge = const Duration(seconds: 10),
  }) async {
    final DateTime now = _now;
    if (_lastCacheRefreshAt != null &&
        now.difference(_lastCacheRefreshAt!) < maxAge) {
      return;
    }
    await status();
  }
}


