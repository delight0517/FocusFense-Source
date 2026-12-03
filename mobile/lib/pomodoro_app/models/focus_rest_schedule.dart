bool hasConfiguredRestLimit(Map data, String executable) {
  final limit = data['usageLimit'];
  return limit is Map &&
      limit['configured'] == true &&
      limit['kind'] == 'pooled-daily-game' &&
      limit['target'] == executable.toLowerCase() &&
      limit['maxSeconds'] is int &&
      (limit['maxSeconds'] as int) > 0;
}

/// A game may count as Pomodoro rest only after both explicit app-level
/// choices are present: FocusFense enabled game rest and the user enabled the
/// Pomodoro-specific preference for it, with this executable selected.
bool isExplicitPomodoroGameRestTarget(Map data, String executable) {
  final targets = data['targets'];
  final normalized = executable.trim().toLowerCase();
  return data['enabled'] == true &&
      data['manualPreferenceEnabled'] == true &&
      normalized.isNotEmpty &&
      targets is List &&
      targets.any(
        (value) => value is String && value.toLowerCase() == normalized,
      );
}

class FocusRestSite {
  const FocusRestSite(this.host, this.includeSubdomains);
  final String host;
  final bool includeSubdomains;
  bool matches(String value) =>
      value == host || (includeSubdomains && value.endsWith('.$host'));
  Map<String, Object?> toJson() => {
    'host': host,
    'includeSubdomains': includeSubdomains,
  };
}

class FocusRestSchedule {
  const FocusRestSchedule({
    required this.id,
    required this.name,
    required this.apps,
    required this.sites,
    this.unsupported = 0,
  });
  final String id, name;
  final List<String> apps;
  final List<FocusRestSite> sites;
  final int unsupported;
  bool get supported => apps.isNotEmpty || sites.isNotEmpty;
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'apps': apps,
    'sites': sites.map((s) => s.toJson()).toList(),
    'unsupported': unsupported,
  };
  static FocusRestSchedule fromJson(Map raw) => FocusRestSchedule(
    id: raw['id'] as String,
    name: raw['name'] as String,
    apps: List<String>.from(raw['apps'] as List),
    sites: (raw['sites'] as List)
        .map(
          (v) => FocusRestSite(
            v['host'] as String,
            v['includeSubdomains'] == true,
          ),
        )
        .toList(),
    unsupported: (raw['unsupported'] as num?)?.toInt() ?? 0,
  );

  static List<FocusRestSchedule> fromCloud(Map doc) {
    final collection = doc['focusFenseSyncV1'];
    if (collection == null) return [];
    if (collection is! Map ||
        collection['schemaVersion'] != 1 ||
        collection['tables'] is! Map)
      throw const FormatException('지원하지 않는 FocusFense 스케줄 형식입니다.');
    final tables = collection['tables'] as Map;
    List<Map> rows(String name) {
      final table = tables[name];
      if (table == null) return [];
      if (table is! Map) throw const FormatException('스케줄 표 형식이 올바르지 않습니다.');
      if (table.length > 20000) throw const FormatException('스케줄이 너무 많습니다.');
      return table.values
          .whereType<Map>()
          .where((v) => v['deleted'] != true && v['row'] is Map)
          .map((v) => v['row'] as Map)
          .where((v) => v['deleted_at'] == null || v['deleted_at'] == 0)
          .toList();
    }

    final apps = rows('blocked_apps'), sites = rows('domains');
    final result = <FocusRestSchedule>[];
    for (final row in rows('schedules')) {
      final id = row['id'], name = row['name'];
      if (id is! String || id.isEmpty || name is! String) continue;
      final exes = <String>{};
      final hosts = <FocusRestSite>[];
      var unsupported = 0;
      for (final app in apps.where((a) => a['schedule_id'] == id)) {
        final parts = '${app['bundle_id'] ?? ''}'.split('|');
        if (parts.length == 3 &&
            parts[0] == 'win' &&
            parts[2].isEmpty &&
            RegExp(
              r'^[a-z0-9][a-z0-9 _().-]{0,119}\.exe$',
              caseSensitive: false,
            ).hasMatch(parts[1])) {
          exes.add(parts[1].toLowerCase());
        } else {
          unsupported++;
        }
      }
      for (final site in sites.where(
        (a) =>
            a['schedule_id'] == id &&
            (a['enabled'] == 1 || a['enabled'] == true),
      )) {
        final host = '${site['host'] ?? ''}'.trim().toLowerCase().replaceFirst(
          RegExp(r'\.$'),
          '',
        );
        if (site['is_stem'] == 1 ||
            site['is_stem'] == true ||
            !RegExp(
              r'^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$',
              caseSensitive: false,
            ).hasMatch(host) ||
            !host.contains('.')) {
          unsupported++;
          continue;
        }
        hosts.add(
          FocusRestSite(
            host,
            site['include_subdomains'] == 1 ||
                site['include_subdomains'] == true,
          ),
        );
      }
      result.add(
        FocusRestSchedule(
          id: id,
          name: name,
          apps: exes.toList()..sort(),
          sites: hosts,
          unsupported: unsupported,
        ),
      );
    }
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }
}

class FocusRestConfig {
  const FocusRestConfig({
    required this.ownerId,
    this.enabled = false,
    this.configured = false,
    this.schedules = const [],
    this.selectedIds = const {},
    this.refreshedAt,
  });
  final String? ownerId;
  final bool enabled, configured;
  final List<FocusRestSchedule> schedules;
  final Set<String> selectedIds;
  final DateTime? refreshedAt;
  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'ownerId': ownerId,
    'enabled': enabled,
    'configured': configured,
    'refreshedAt': refreshedAt?.toUtc().toIso8601String(),
    'selectedIds': selectedIds.toList(),
    'schedules': schedules.map((s) => s.toJson()).toList(),
  };
  static FocusRestConfig fromJson(Map raw) {
    if (raw['schemaVersion'] != 1)
      throw const FormatException('Unsupported rest configuration');
    return FocusRestConfig(
      ownerId: raw['ownerId'] as String?,
      enabled: raw['enabled'] == true,
      configured: raw['configured'] == true,
      schedules: (raw['schedules'] as List)
          .map((v) => FocusRestSchedule.fromJson(v as Map))
          .toList(),
      selectedIds: Set<String>.from(raw['selectedIds'] as List),
      refreshedAt: DateTime.tryParse('${raw['refreshedAt']}'),
    );
  }

  FocusRestMatch? match(Object? response, DateTime now) {
    if (!enabled ||
        ownerId == null ||
        response is! Map ||
        response['ok'] != true ||
        response['resource'] != 'game-rest')
      return null;
    final data = response['data'];
    if (data is! Map ||
        data['schemaVersion'] != 1 ||
        data['source'] != 'FocusFense' ||
        data['active'] is! bool ||
        data['enabled'] is! bool ||
        !_fresh(data['observedAt'], now, 15000) ||
        data['accountUserId'] != ownerId)
      return null;
    final activity = data['activity'];
    if (activity is! Map ||
        activity['schemaVersion'] != 1 ||
        !_fresh(activity['observedAt'], now, 15000))
      return null;
    final exe = activity['foregroundExecutable'];
    final pid = activity['processId'];
    if (exe is! String || pid is! int || pid <= 0 || exe.trim().isEmpty) {
      return null;
    }
    for (final schedule in schedules.where((s) => selectedIds.contains(s.id))) {
      if (schedule.apps.contains(exe.toLowerCase())) {
        return FocusRestMatch(schedule.name, exe, 'app');
      }
      final web = activity['web'];
      if (web is! Map ||
          web['foreground'] != true ||
          !_fresh(web['observedAt'], now, 15000) ||
          !_browserIdentityMatches(exe, web)) {
        continue;
      }
      final host = web['host'];
      if (host is String) {
        final normalizedHost = host.trim().toLowerCase().replaceFirst(
          RegExp(r'\.$'),
          '',
        );
        if (schedule.sites.any((site) => site.matches(normalizedHost))) {
          return FocusRestMatch(schedule.name, normalizedHost, 'site');
        }
      }
    }
    return null;
  }

  static bool _browserIdentityMatches(String executable, Map web) {
    final normalizedExecutable = executable.trim().toLowerCase();
    final expectedBrowserId = switch (normalizedExecutable) {
      'chrome.exe' => 'chrome',
      'msedge.exe' => 'edge',
      'firefox.exe' => 'firefox',
      _ => null,
    };
    final browserFamily = web['browserFamily'];
    final browserId = web['browserId'];
    return expectedBrowserId != null &&
        browserFamily == expectedBrowserId &&
        browserId == expectedBrowserId;
  }

  static bool _fresh(Object? stamp, DateTime now, int maxMs) {
    final at = DateTime.tryParse('$stamp');
    if (at == null) return false;
    final age = now.toUtc().difference(at.toUtc()).inMilliseconds;
    return age >= -2000 && age <= maxMs;
  }
}

class FocusRestMatch {
  const FocusRestMatch(this.scheduleName, this.target, this.kind);
  final String scheduleName, target, kind;
}
