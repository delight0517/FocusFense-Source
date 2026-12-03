import 'dart:convert';
import '../models/focus_rest_schedule.dart';
import 'cloud_account_service.dart';
import 'settings_service.dart';

/// Read-only account-scoped import. Classification is stored locally in Pomodoro.
class FocusRestScheduleService {
  FocusRestScheduleService({
    required String? Function() owner,
    required Future<Map<String, Object?>> Function() readCloud,
    required Future<String?> Function(String key) readSetting,
    required Future<void> Function(String value, String key) writeSetting,
  }) : _owner = owner,
       _readCloud = readCloud,
       _readSetting = readSetting,
       _writeSetting = writeSetting;

  static const key = 'focus_rest_schedule_selection_v1';
  static const pendingKey = 'focus_rest_schedule_prompt_v1';
  static const gamePromptKey = 'focus_rest_game_prompt_v1';

  static final instance = FocusRestScheduleService(
    owner: () => CloudAccountService.instance.isLoggedIn
        ? CloudAccountService.instance.cloudUserId
        : null,
    readCloud: () =>
        CloudAccountService.instance.readCloudAppState('focus-fense'),
    readSetting: (name) => SettingsService.instance.getString(name),
    writeSetting: (value, name) =>
        SettingsService.instance.setString(name, value),
  );

  final String? Function() _owner;
  final Future<Map<String, Object?>> Function() _readCloud;
  final Future<String?> Function(String key) _readSetting;
  final Future<void> Function(String value, String key) _writeSetting;
  Future<FocusRestConfig>? _refreshPending;

  Future<FocusRestConfig> load() async {
    final owner = _owner();
    final raw = await _readSetting(key);
    try {
      if (raw != null) {
        final config = FocusRestConfig.fromJson(jsonDecode(raw) as Map);
        if (owner != null && owner == _owner() && config.ownerId == owner) {
          return config;
        }
        return FocusRestConfig(ownerId: owner, configured: config.configured);
      }
    } catch (_) {}
    return FocusRestConfig(ownerId: owner);
  }

  Future<FocusRestConfig> refresh() =>
      _refreshPending ??= _refresh().whenComplete(() => _refreshPending = null);

  Future<FocusRestConfig> _refresh() async {
    final owner = _owner();
    if (owner == null) {
      throw StateError('포모도로의 BlueCloud 계정에 먼저 로그인해 주세요.');
    }
    final doc = await _readCloud();
    if (_owner() != owner) throw StateError('계정이 변경되어 가져오기를 취소했습니다.');
    final schedules = FocusRestSchedule.fromCloud(doc);
    final previous = await load();
    final previousById = {for (final item in previous.schedules) item.id: item};
    final addedOrChanged = schedules
        .where(
          (item) =>
              item.supported &&
              (previousById[item.id] == null ||
                  jsonEncode(item.toJson()) !=
                      jsonEncode(previousById[item.id]!.toJson())),
        )
        .map((item) => item.id)
        .toSet();
    final stillSelected = previous.selectedIds
        .where((id) => schedules.any((item) => item.id == id && item.supported))
        .toSet();
    final next = FocusRestConfig(
      ownerId: owner,
      enabled: previous.enabled && stillSelected.isNotEmpty,
      configured: previous.configured,
      schedules: schedules,
      selectedIds: stillSelected,
      refreshedAt: DateTime.now(),
    );
    if (_owner() != owner) throw StateError('계정이 변경되어 가져오기를 취소했습니다.');
    await _writeSetting(jsonEncode(next.toJson()), key);
    final pending = await loadPendingIds(owner);
    await savePendingIds(owner, {...pending, ...addedOrChanged});
    return next;
  }

  Future<FocusRestConfig> select({
    required Set<String> ids,
    required bool enabled,
  }) async {
    final config = await load();
    final owner = _owner();
    if (owner == null || owner != config.ownerId) {
      throw StateError('BlueCloud 계정을 확인해 주세요.');
    }
    final valid = ids
        .where((id) => config.schedules.any((s) => s.id == id && s.supported))
        .toSet();
    final next = FocusRestConfig(
      ownerId: owner,
      enabled: enabled && valid.isNotEmpty,
      configured: true,
      schedules: config.schedules,
      selectedIds: valid,
      refreshedAt: config.refreshedAt,
    );
    if (_owner() != owner) throw StateError('계정이 변경되었습니다.');
    await _writeSetting(jsonEncode(next.toJson()), key);
    return next;
  }

  Future<Set<String>> pendingScheduleIds() async {
    final owner = _owner();
    if (owner == null) return {};
    final pending = await loadPendingIds(owner);
    final config = await load();
    return pending
        .where((id) => config.schedules.any((s) => s.id == id && s.supported))
        .toSet();
  }

  Future<Set<String>> loadPendingIds(String owner) async {
    final raw = await _readSetting(pendingKey);
    try {
      final parsed = jsonDecode(raw!) as Map;
      if (parsed['schemaVersion'] != 1 || parsed['ownerId'] != owner) return {};
      return Set<String>.from(parsed['pendingIds'] as List);
    } catch (_) {
      return {};
    }
  }

  Future<void> savePendingIds(String owner, Set<String> ids) => _writeSetting(
    jsonEncode({
      'schemaVersion': 1,
      'ownerId': owner,
      'pendingIds': ids.toList()..sort(),
    }),
    pendingKey,
  );

  Future<Set<String>> pendingGameApps() async {
    final owner = _owner();
    if (owner == null) return {};
    final raw = await _readSetting(gamePromptKey);
    try {
      final parsed = jsonDecode(raw!) as Map;
      if (parsed['schemaVersion'] != 1 || parsed['ownerId'] != owner) return {};
      return Set<String>.from(parsed['pendingApps'] as List);
    } catch (_) {
      return {};
    }
  }

  Future<void> promptForLimitedGame({
    required String account,
    required String executable,
    required String title,
  }) async {
    final owner = _owner();
    if (owner == null || owner != account) return;
    final pending = await pendingGameApps();
    if (pending.contains(executable)) return;
    await _writeSetting(
      jsonEncode({
        'schemaVersion': 1,
        'ownerId': account,
        'pendingApps': {...pending, executable}.toList()..sort(),
      }),
      gamePromptKey,
    );
  }

  Future<void> resolveGameApp({
    required String executable,
    required bool leisure,
  }) async {
    final owner = _owner();
    if (owner == null) throw StateError('BlueCloud 계정을 확인해 주세요.');
    final pending = await pendingGameApps();
    final normalized = executable.trim().toLowerCase();
    if (!pending.contains(normalized)) return;
    final config = await load();
    final ids = {...config.selectedIds};
    for (final schedule in config.schedules.where(
      (s) => s.apps.contains(normalized),
    )) {
      if (leisure) {
        ids.add(schedule.id);
      } else {
        ids.remove(schedule.id);
      }
    }
    final next = FocusRestConfig(
      ownerId: owner,
      enabled: ids.isNotEmpty,
      configured: true,
      schedules: config.schedules,
      selectedIds: ids,
      refreshedAt: config.refreshedAt,
    );
    await _writeSetting(jsonEncode(next.toJson()), key);
    await _writeSetting(
      jsonEncode({
        'schemaVersion': 1,
        'ownerId': owner,
        'pendingApps': pending.difference({normalized}).toList()..sort(),
      }),
      gamePromptKey,
    );
  }

  Future<FocusRestConfig> resolvePending({
    required Set<String> leisureIds,
    required Set<String> workIds,
  }) async {
    final owner = _owner();
    final config = await load();
    if (owner == null || config.ownerId != owner) {
      throw StateError('BlueCloud 계정을 확인해 주세요.');
    }
    final pending = await loadPendingIds(owner);
    final choices = leisureIds.union(workIds);
    if (leisureIds.intersection(workIds).isNotEmpty ||
        !choices.containsAll(pending) ||
        !pending.containsAll(choices)) {
      throw StateError('새 스케줄을 각각 여가 또는 작업으로 분류해 주세요.');
    }
    final selected = config.selectedIds
        .difference(pending)
        .union(leisureIds.intersection(pending));
    final next = FocusRestConfig(
      ownerId: owner,
      enabled: selected.isNotEmpty,
      configured: true,
      schedules: config.schedules,
      selectedIds: selected,
      refreshedAt: config.refreshedAt,
    );
    if (_owner() != owner) throw StateError('계정이 변경되었습니다.');
    await _writeSetting(jsonEncode(next.toJson()), key);
    await savePendingIds(owner, pending.difference(choices));
    return next;
  }
}
