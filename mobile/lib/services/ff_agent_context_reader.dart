import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/block_app.dart';
import 'local_database.dart';
import 'windows_game_app_aliases.dart';
import 'windows_process_display.dart';
import 'windows_process_lister.dart';

/// One discovered application (running window, background process, or installed app).
final class FfAppEntry {
  const FfAppEntry({
    required this.displayName,
    required this.exeName,
    required this.source,
    this.windowTitle,
    this.executablePath,
    this.chromeAppId,
  });

  final String displayName;
  final String exeName;
  final String source; // 'running' | 'installed' | 'alias'
  final String? windowTitle;
  final String? executablePath;
  final String? chromeAppId;

  String get normalizedExe => BlockApp.normalizeExeName(exeName);

  Map<String, Object?> toJson() => <String, Object?>{
    'displayName': displayName,
    'exeName': normalizedExe,
    'source': source,
    if (windowTitle != null && windowTitle!.isNotEmpty)
      'windowTitle': windowTitle,
    if (executablePath != null && executablePath!.isNotEmpty)
      'executablePath': executablePath,
    if (chromeAppId != null && chromeAppId!.isNotEmpty)
      'chromeAppId': chromeAppId,
  };
}

/// Snapshot of a FocusFence schedule + its rule counts and samples.
final class FfScheduleSummary {
  const FfScheduleSummary({
    required this.id,
    required this.name,
    required this.enabled,
    required this.daysMask,
    required this.startMinute,
    required this.endMinute,
    required this.locked,
    required this.slots,
    required this.apps,
    required this.domains,
    required this.keywords,
  });

  final String id;
  final String name;
  final bool enabled;
  final int daysMask;
  final int startMinute;
  final int endMinute;
  final bool locked;
  final List<String> slots;
  final List<String> apps;
  final List<String> domains;
  final List<String> keywords;

  String toCompactLine() {
    final String status = enabled ? '활성' : '비활성';
    final String lockLabel = locked ? ' · 잠금' : '';
    final String windowSummary = slots.isNotEmpty
        ? slots.take(4).join(', ')
        : _formatWindow(daysMask, startMinute, endMinute);
    final List<String> appPreview = apps.take(5).toList();
    final List<String> domPreview = domains.take(5).toList();
    return '- "$name" ($status$lockLabel | 시간: $windowSummary | '
        '앱 ${apps.length}개${appPreview.isEmpty ? '' : ' [${appPreview.join(', ')}]'}, '
        '도메인 ${domains.length}개${domPreview.isEmpty ? '' : ' [${domPreview.join(', ')}]'}, '
        '키워드 ${keywords.length}개)';
  }

  String toDetailedReport() {
    final StringBuffer b = StringBuffer()
      ..writeln('스케줄: "$name" (${enabled ? '활성' : '비활성'}${locked ? ', 잠금됨' : ''})')
      ..writeln('시간대: ${slots.isEmpty ? _formatWindow(daysMask, startMinute, endMinute) : slots.join(' / ')}')
      ..writeln('차단 앱(${apps.length}): ${apps.isEmpty ? '없음' : apps.take(25).join(', ')}')
      ..writeln('차단 도메인(${domains.length}): ${domains.isEmpty ? '없음' : domains.take(25).join(', ')}')
      ..writeln('차단 키워드(${keywords.length}): ${keywords.isEmpty ? '없음' : keywords.take(20).join(', ')}');
    return b.toString().trim();
  }

  static String _formatWindow(int daysMask, int startMin, int endMin) {
    if (startMin == 0 && endMin >= 1440 && (daysMask & 0x7F) == 0x7F) {
      return '매일 하루 종일';
    }
    const List<String> dayNames = <String>['월', '화', '수', '목', '금', '토', '일'];
    final List<String> active = <String>[];
    for (int d = 0; d < 7; d++) {
      if ((daysMask & (1 << d)) != 0) active.add(dayNames[d]);
    }
    final String dayStr = active.length == 7
        ? '매일'
        : active.isEmpty
            ? '요일미정'
            : active.join('');
    return '$dayStr ${_hhmm(startMin)}-${_hhmm(endMin)}';
  }

  static String _hhmm(int m) {
    final int clamped = m.clamp(0, 1440);
    final int h = clamped ~/ 60;
    final int mm = clamped % 60;
    return '${h.toString().padLeft(2, '0')}:${mm.toString().padLeft(2, '0')}';
  }
}

/// Complete read-only snapshot used by Mini OnlyChat inside FocusFence.
final class FfAgentContextSnapshot {
  const FfAgentContextSnapshot({
    required this.schedules,
    required this.runningApps,
    required this.installedApps,
  });

  final List<FfScheduleSummary> schedules;
  final List<FfAppEntry> runningApps;
  final List<FfAppEntry> installedApps;
}

/// Read-only inspector exposing local FocusFence schedules, running windows,
/// and installed Windows apps to the chat agent. Never writes state.
final class FfAgentContextReader {
  FfAgentContextReader({
    Future<List<FfScheduleSummary>> Function()? schedulesLoader,
    Future<List<FfAppEntry>> Function({bool onlyWithWindow})? runningLoader,
    Future<List<FfAppEntry>> Function()? installedLoader,
  }) : _schedulesLoader = schedulesLoader,
       _runningLoader = runningLoader,
       _installedLoader = installedLoader;

  static final FfAgentContextReader instance = FfAgentContextReader();

  final Future<List<FfScheduleSummary>> Function()? _schedulesLoader;
  final Future<List<FfAppEntry>> Function({bool onlyWithWindow})? _runningLoader;
  final Future<List<FfAppEntry>> Function()? _installedLoader;

  List<FfAppEntry>? _installedCache;
  DateTime? _installedCachedAt;
  static const Duration _installedTtl = Duration(minutes: 2);

  static const Map<String, List<String>> _koreanAliasExes =
      <String, List<String>>{
        '카카오톡': <String>['kakaotalk.exe'],
        '카톡': <String>['kakaotalk.exe'],
        '디스코드': <String>['discord.exe'],
        'discord': <String>['discord.exe'],
        '스팀': <String>['steam.exe', 'steamwebhelper.exe'],
        'steam': <String>['steam.exe', 'steamwebhelper.exe'],
        '배틀넷': <String>['battle.net.exe', 'agent.exe', 'sc2_x64.exe'],
        'battle.net': <String>['battle.net.exe', 'agent.exe', 'sc2_x64.exe'],
        '스타크래프트': <String>['sc2_x64.exe'],
        '스타': <String>['sc2_x64.exe'],
        '롤': <String>['leagueclient.exe', 'riotclientservices.exe'],
        '리그오브레전드': <String>['leagueclient.exe', 'riotclientservices.exe'],
        '라이엇': <String>['riotclientservices.exe'],
        '발로란트': <String>['valorant.exe', 'riotclientservices.exe'],
        '로블록스': <String>['robloxplayerbeta.exe'],
        '마인크래프트': <String>['minecraft.exe', 'javaw.exe'],
        '오버워치': <String>['overwatch.exe'],
        '크롬': <String>['chrome.exe'],
        '구글크롬': <String>['chrome.exe'],
        '엣지': <String>['msedge.exe'],
        '파이어폭스': <String>['firefox.exe'],
        '브레이브': <String>['brave.exe'],
        '웨일': <String>['whale.exe'],
        '텔레그램': <String>['telegram.exe'],
        '노션': <String>['notion.exe'],
        '슬랙': <String>['slack.exe'],
        '에픽': <String>['epicgameslauncher.exe'],
        '메모장': <String>['notepad.exe'],
        '3f': <String>['3f.browser.exe'],
        '3f브라우저': <String>['3f.browser.exe'],
      };

  Future<List<FfScheduleSummary>> readSchedules() async {
    if (_schedulesLoader != null) return _schedulesLoader();
    try {
      final LocalDatabase db = LocalDatabase.instance;
      final List<Map<String, Object?>> rows = await db.schedules();
      final List<FfScheduleSummary> out = <FfScheduleSummary>[];
      for (final Map<String, Object?> row in rows) {
        final String id = '${row['id'] ?? ''}';
        if (id.isEmpty) continue;
        final List<Map<String, Object?>> slotRows = await db.slotsForSchedule(id);
        final List<Map<String, Object?>> appRows = await db.appsForSchedule(id);
        final List<Map<String, Object?>> domRows = await db.domainsForSchedule(id);
        final List<Map<String, Object?>> kwRows = await db.keywordsForSchedule(id);

        final List<String> slots = slotRows.map((Map<String, Object?> s) {
          final int d = (s['day'] as int?) ?? 0;
          const List<String> names = <String>['월', '화', '수', '목', '금', '토', '일'];
          final String dayName = (d >= 0 && d < 7) ? names[d] : '$d';
          return '$dayName ${FfScheduleSummary._hhmm((s['start_minute'] as int?) ?? 0)}-${FfScheduleSummary._hhmm((s['end_minute'] as int?) ?? 1440)}';
        }).toList();

        final List<String> apps = appRows
            .map((Map<String, Object?> a) {
              final String name = '${a['name'] ?? ''}'.trim();
              final String bundle = '${a['bundle_id'] ?? ''}'.trim();
              if (bundle.startsWith('win|')) {
                final List<String> parts = bundle.split('|');
                final String exe = parts.length > 1 ? parts[1] : '';
                if (exe.isNotEmpty && !name.toLowerCase().contains(exe)) {
                  return '$name ($exe)';
                }
              }
              return name;
            })
            .where((String s) => s.isNotEmpty)
            .toList();

        out.add(
          FfScheduleSummary(
            id: id,
            name: '${row['name'] ?? '이름 없음'}',
            enabled: (row['enabled'] as int? ?? 1) == 1,
            daysMask: (row['days_mask'] as int?) ?? 0x7F,
            startMinute: (row['start_minute'] as int?) ?? 0,
            endMinute: (row['end_minute'] as int?) ?? 1440,
            locked: (row['locked'] as int? ?? 0) == 1,
            slots: slots,
            apps: apps,
            domains: domRows
                .map((Map<String, Object?> d) => '${d['host'] ?? ''}'.trim())
                .where((String s) => s.isNotEmpty)
                .toList(),
            keywords: kwRows
                .map((Map<String, Object?> k) => '${k['pattern'] ?? ''}'.trim())
                .where((String s) => s.isNotEmpty)
                .toList(),
          ),
        );
      }
      return out;
    } catch (_) {
      return const <FfScheduleSummary>[];
    }
  }

  Future<List<FfAppEntry>> readRunningApps({bool onlyWithWindow = true}) async {
    if (_runningLoader != null) {
      return _runningLoader(onlyWithWindow: onlyWithWindow);
    }
    try {
      List<RunningProcessInfo> raw = const <RunningProcessInfo>[];
      try {
        raw = await WindowsProcessLister.instance
            .refreshAsync(onlyWithWindow: onlyWithWindow)
            .timeout(const Duration(seconds: 6));
      } catch (_) {
        raw = WindowsProcessLister.instance.peekCached(
          onlyWithWindow: onlyWithWindow,
        );
      }
      final Map<String, FfAppEntry> dedup = <String, FfAppEntry>{};
      for (final RunningProcessInfo proc in raw) {
        final String exe = BlockApp.normalizeExeName(proc.exeName);
        if (exe.isEmpty) continue;
        final String key = proc.groupKey;
        dedup.putIfAbsent(
          key,
          () => FfAppEntry(
            displayName: WindowsProcessDisplay.friendlyName(proc),
            exeName: exe,
            source: 'running',
            windowTitle: proc.windowTitle,
            executablePath: proc.executablePath,
            chromeAppId: proc.chromeAppId,
          ),
        );
      }
      return dedup.values.toList();
    } catch (_) {
      return const <FfAppEntry>[];
    }
  }

  Future<List<FfAppEntry>> readInstalledApps({bool forceRefresh = false}) async {
    if (_installedLoader != null) return _installedLoader();
    if (!forceRefresh &&
        _installedCache != null &&
        _installedCachedAt != null &&
        DateTime.now().difference(_installedCachedAt!) < _installedTtl) {
      return _installedCache!;
    }
    if (!Platform.isWindows) return const <FfAppEntry>[];
    try {
      final String windir = Platform.environment['WINDIR'] ?? r'C:\Windows';
      final String psExe = p.join(
        windir,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );
      const String psScript = r'''
$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$items = New-Object System.Collections.Generic.List[object]
$seen = New-Object System.Collections.Generic.HashSet[string]
$sh = New-Object -ComObject WScript.Shell
$roots = @($env:APPDATA + '\Microsoft\Windows\Start Menu\Programs', $env:ProgramData + '\Microsoft\Windows\Start Menu\Programs')
foreach ($r in $roots) {
  if (-not (Test-Path -LiteralPath $r)) { continue }
  Get-ChildItem -LiteralPath $r -Filter '*.lnk' -Recurse | Select-Object -First 220 | ForEach-Object {
    try {
      $sc = $sh.CreateShortcut($_.FullName)
      $tp = [string]$sc.TargetPath
      if ($tp -and $tp.ToLowerInvariant().EndsWith('.exe')) {
        $exe = [System.IO.Path]::GetFileName($tp).ToLowerInvariant()
        if ($exe -and $exe -notmatch 'unins|setup|install|update|helper') {
          $dn = [System.IO.Path]::GetFileNameWithoutExtension($_.Name)
          $k = "$dn|$exe"
          if ($seen.Add($k)) {
            $items.Add([pscustomobject]@{ displayName = $dn; exeName = $exe; executablePath = $tp })
          }
        }
      }
    } catch {}
  }
}
$regPaths = @(
  'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
foreach ($rp in $regPaths) {
  Get-ItemProperty $rp | ForEach-Object {
    $dn = [string]$_.DisplayName
    if (-not $dn) { return }
    $icon = [string]$_.DisplayIcon
    $exePath = ''
    if ($icon) {
      $clean = ($icon -split ',')[0].Trim().Trim('"')
      if ($clean.ToLowerInvariant().EndsWith('.exe')) { $exePath = $clean }
    }
    $exe = if ($exePath) { [System.IO.Path]::GetFileName($exePath).ToLowerInvariant() } else { '' }
    if ($exe -and $exe -notmatch 'unins|msiexec') {
      $k = "$dn|$exe"
      if ($seen.Add($k)) {
        $items.Add([pscustomobject]@{ displayName = $dn.Trim(); exeName = $exe; executablePath = $exePath })
      }
    }
  }
}
$items | Select-Object -First 160 | ConvertTo-Json -Compress
''';
      final ProcessResult res = await Process.run(
        psExe,
        <String>[
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          psScript,
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 7));

      if (res.exitCode != 0) return _installedCache ?? const <FfAppEntry>[];
      final String raw = (res.stdout as String).trim();
      if (raw.isEmpty) return _installedCache ?? const <FfAppEntry>[];
      final dynamic decoded = jsonDecode(raw);
      final List<dynamic> list = decoded is List
          ? decoded
          : (decoded is Map ? <dynamic>[decoded] : const <dynamic>[]);
      final List<FfAppEntry> parsed = <FfAppEntry>[];
      final Set<String> seen = <String>{};
      for (final dynamic item in list) {
        if (item is! Map) continue;
        final String exe = BlockApp.normalizeExeName('${item['exeName'] ?? ''}');
        final String name = '${item['displayName'] ?? ''}'.trim();
        final String? path = (item['executablePath'] as String?)?.trim();
        if (exe.isEmpty || name.isEmpty) continue;
        final String key = '$exe|${name.toLowerCase()}';
        if (!seen.add(key)) continue;
        parsed.add(
          FfAppEntry(
            displayName: name,
            exeName: exe,
            source: 'installed',
            executablePath: path,
          ),
        );
      }
      _installedCache = parsed;
      _installedCachedAt = DateTime.now();
      return parsed;
    } catch (_) {
      return _installedCache ?? const <FfAppEntry>[];
    }
  }

  /// Searches running apps, installed apps, and friendly Korean/game aliases.
  List<FfAppEntry> searchApps({
    required String query,
    required List<FfAppEntry> runningApps,
    required List<FfAppEntry> installedApps,
  }) {
    final String q = query.trim().toLowerCase();
    if (q.isEmpty) return const <FfAppEntry>[];
    final String compactQ = q.replaceAll(RegExp(r'\s+'), '');
    final Map<String, FfAppEntry> hits = <String, FfAppEntry>{};

    bool matches(FfAppEntry e) {
      final String dn = e.displayName.toLowerCase();
      final String compactDn = dn.replaceAll(RegExp(r'\s+'), '');
      final String exe = e.normalizedExe;
      final String exeStem = exe.replaceAll('.exe', '');
      final String wt = (e.windowTitle ?? '').toLowerCase();
      return dn.contains(q) ||
          compactDn.contains(compactQ) ||
          exe.contains(compactQ) ||
          exeStem.contains(compactQ) ||
          wt.contains(q);
    }

    for (final FfAppEntry e in runningApps) {
      if (matches(e)) hits.putIfAbsent(e.normalizedExe, () => e);
    }
    for (final FfAppEntry e in installedApps) {
      if (matches(e)) hits.putIfAbsent(e.normalizedExe, () => e);
    }

    for (final MapEntry<String, List<String>> alias in _koreanAliasExes.entries) {
      final String ak = alias.key.toLowerCase();
      if (compactQ.contains(ak) || ak.contains(compactQ)) {
        for (final String exe in alias.value) {
          final String norm = BlockApp.normalizeExeName(exe);
          hits.putIfAbsent(
            norm,
            () => FfAppEntry(
              displayName: WindowsGameAppAliases.displayLabelForExe(
                norm,
                fallback: alias.key,
              ),
              exeName: norm,
              source: 'alias',
            ),
          );
        }
      }
    }
    return hits.values.toList();
  }

  String inspectScheduleText(
    String nameOrId,
    List<FfScheduleSummary> schedules,
  ) {
    final String q = nameOrId.trim().toLowerCase();
    final List<FfScheduleSummary> matched = schedules.where((FfScheduleSummary s) {
      if (q.isEmpty) return true;
      return s.id.toLowerCase() == q || s.name.toLowerCase().contains(q);
    }).toList();
    if (matched.isEmpty) {
      return '일치하는 스케줄("$nameOrId")을 찾지 못했습니다. '
          '현재 스케줄: ${schedules.map((s) => s.name).join(', ')}';
    }
    return matched.take(3).map((s) => s.toDetailedReport()).join('\n---\n');
  }

  String formatSnapshotForPrompt(
    FfAgentContextSnapshot snapshot, {
    String? userMessage,
  }) {
    final StringBuffer b = StringBuffer();
    b.writeln('=== [1] FocusFence 등록 스케줄 (${snapshot.schedules.length}개) ===');
    if (snapshot.schedules.isEmpty) {
      b.writeln('(아직 등록된 스케줄이 없음)');
    } else {
      for (final FfScheduleSummary s in snapshot.schedules.take(16)) {
        b.writeln(s.toCompactLine());
      }
    }

    b.writeln('\n=== [2] 현재 PC에서 열려 있는 창 / 실행 중인 앱 (${snapshot.runningApps.length}개) ===');
    if (snapshot.runningApps.isEmpty) {
      b.writeln('(감지된 창 없음)');
    } else {
      for (final FfAppEntry a in snapshot.runningApps.take(25)) {
        final String title = (a.windowTitle != null && a.windowTitle!.isNotEmpty)
            ? ' — "${_truncate(a.windowTitle!, 48)}"'
            : '';
        b.writeln('- ${a.displayName} (${a.normalizedExe})$title');
      }
    }

    final List<FfAppEntry> relevance = <FfAppEntry>[];
    if (userMessage != null && userMessage.trim().isNotEmpty) {
      final List<String> tokens = userMessage
          .split(RegExp(r'[\s,./!?\(\)"\x27]+'))
          .where((String t) => t.trim().length >= 2)
          .toList();
      final Set<String> seen = <String>{};
      for (final String t in tokens) {
        for (final FfAppEntry match in searchApps(
          query: t,
          runningApps: snapshot.runningApps,
          installedApps: snapshot.installedApps,
        )) {
          if (seen.add('${match.normalizedExe}|${match.displayName}')) {
            relevance.add(match);
          }
        }
      }
    }
    if (relevance.isNotEmpty) {
      b.writeln('\n=== [2.5] 요청 키워드와 매칭된 PC 앱 (${relevance.length}개) ===');
      for (final FfAppEntry a in relevance.take(15)) {
        b.writeln('- ${a.displayName} => ${a.normalizedExe} [${a.source}]');
      }
    }

    b.writeln('\n=== [3] PC에 설치된 주요 앱 샘플 (총 ${snapshot.installedApps.length}개 중 일부) ===');
    if (snapshot.installedApps.isEmpty) {
      b.writeln('(설치된 앱 목록 없음)');
    } else {
      for (final FfAppEntry a in snapshot.installedApps.take(35)) {
        b.writeln('- ${a.displayName} (${a.normalizedExe})');
      }
    }
    return b.toString().trim();
  }

  static String _truncate(String s, int maxLen) =>
      s.length <= maxLen ? s : '${s.substring(0, maxLen)}…';
}
