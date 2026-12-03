import 'dart:convert';
import 'dart:io';

class GithubReleaseInfo {
  const GithubReleaseInfo({
    required this.tagName,
    required this.name,
    required this.htmlUrl,
    required this.assetName,
    required this.downloadUrl,
  });

  final String tagName;
  final String name;
  final String htmlUrl;
  final String? assetName;
  final String? downloadUrl;
}

class FocusFenceSnapshot {
  const FocusFenceSnapshot({
    required this.focusfenseConnected,
    required this.appBuild,
    required this.protectionEnabled,
    required this.adultSitesBlocked,
    required this.browserSwitches,
    required this.aiDailyUsedSec,
    required this.aiDailyLimitSec,
    required this.aiBurstUsedSec,
    required this.aiBurstLimitSec,
    required this.aiClassExempt,
    required this.aiStarDeskExempt,
    required this.aiOverLimit,
    required this.pomodoroLockActive,
    required this.bedtimeSlowdownActive,
    required this.aiRouterRunning,
    required this.aiRouterInstalled,
    required this.threeFBrowserInstalled,
    required this.detoxSynced,
    required this.macFfDailySec,
    required this.lastError,
  });

  final bool focusfenseConnected;
  final String appBuild;
  final bool protectionEnabled;
  final bool adultSitesBlocked;
  final Map<String, bool> browserSwitches;
  final int aiDailyUsedSec;
  final int aiDailyLimitSec;
  final int aiBurstUsedSec;
  final int aiBurstLimitSec;
  final bool aiClassExempt;
  final bool aiStarDeskExempt;
  final bool aiOverLimit;
  final bool pomodoroLockActive;
  final bool bedtimeSlowdownActive;
  final bool aiRouterRunning;
  final bool aiRouterInstalled;
  final bool threeFBrowserInstalled;
  final bool detoxSynced;
  final int macFfDailySec;
  final String? lastError;

  static const FocusFenceSnapshot empty = FocusFenceSnapshot(
    focusfenseConnected: false,
    appBuild: 'offline',
    protectionEnabled: false,
    adultSitesBlocked: false,
    browserSwitches: <String, bool>{},
    aiDailyUsedSec: 0,
    aiDailyLimitSec: 5400,
    aiBurstUsedSec: 0,
    aiBurstLimitSec: 1200,
    aiClassExempt: false,
    aiStarDeskExempt: false,
    aiOverLimit: false,
    pomodoroLockActive: false,
    bedtimeSlowdownActive: false,
    aiRouterRunning: false,
    aiRouterInstalled: false,
    threeFBrowserInstalled: false,
    detoxSynced: false,
    macFfDailySec: 0,
    lastError: null,
  );
}

class FocusFenceControlService {
  FocusFenceControlService._();
  static final FocusFenceControlService instance = FocusFenceControlService._();

  static const int _controlPort = 17361;

  String get _localAppData =>
      Platform.environment['LOCALAPPDATA'] ?? r'C:\Users\delig\AppData\Local';

  Future<String?> _readControlToken() async {
    final File f = File('$_localAppData\\SixVPNBlocker\\focusfense_cli.token');
    if (!await f.exists()) return null;
    String raw = (await f.readAsString()).trim();
    if (raw.startsWith('\uFEFF')) raw = raw.substring(1).trim();
    return raw.length >= 32 ? raw : null;
  }

  Future<Map<String, Object?>?> _httpJson(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final String? token = await _readControlToken();
    if (token == null) return null;
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final HttpClientRequest req = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:$_controlPort$path'),
      );
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final HttpClientResponse resp = await req.close().timeout(
        const Duration(seconds: 3),
      );
      final String text = await utf8.decoder.bind(resp).join();
      final Object? decoded = jsonDecode(text);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, Object?>?> _readJsonFile(String path) async {
    final File f = File(path);
    if (!await f.exists()) return null;
    try {
      final Object? decoded = jsonDecode(await f.readAsString());
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } catch (_) {
      return null;
    }
  }

  Future<FocusFenceSnapshot> fetchSnapshot() async {
    String? err;
    Map<String, Object?>? status;
    try {
      status = await _httpJson('GET', '/control/status');
    } catch (e) {
      err = '$e';
    }

    final Map<String, Object?>? aiParity = await _readJsonFile(
      '$_localAppData\\FocusFense\\ai_parity_status_v3.json',
    );
    final Map<String, Object?>? nightLock = await _readJsonFile(
      '$_localAppData\\SixVPNBlocker\\pomodoro_night_lock_active.json',
    );
    final Map<String, Object?>? detoxMirror = await _readJsonFile(
      '$_localAppData\\FocusFense\\detox_usage_sync_mirror.json',
    );

    final bool aiRouterInstalled = await File(
      '$_localAppData\\Programs\\AIAccountRouter\\bin\\server.js',
    ).exists();
    final bool aiRouterRunning = await _checkPortAlive(18880);
    final bool threeFInstalled = await File(
      '$_localAppData\\Programs\\3F Browser\\3F.Browser.exe',
    ).exists();

    final Map<String, Object?> combined =
        (aiParity?['combined'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};

    final Map<String, bool> browsers = <String, bool>{};
    final Object? rawSwitches = status?['browserSwitches'];
    if (rawSwitches is Map) {
      rawSwitches.forEach((Object? k, Object? v) {
        if (k is String && v is bool) {
          browsers[k] = v;
        }
      });
    }

    return FocusFenceSnapshot(
      focusfenseConnected: status != null && status['ok'] == true,
      appBuild: '${status?['appBuild'] ?? 'FocusFense (offline)'}',
      protectionEnabled: status?['protectionEnabled'] == true,
      adultSitesBlocked: status?['adultSitesBlocked'] == true,
      browserSwitches: browsers,
      aiDailyUsedSec: (combined['combinedDailySec'] as num?)?.toInt() ?? 0,
      aiDailyLimitSec: (combined['dailyLimitSec'] as num?)?.toInt() ?? 5400,
      aiBurstUsedSec: (combined['combinedWindowSec'] as num?)?.toInt() ?? 0,
      aiBurstLimitSec: (combined['burstLimitSec'] as num?)?.toInt() ?? 1200,
      aiClassExempt: combined['isClassExempt'] == true,
      aiStarDeskExempt: combined['isStarDeskExempt'] == true,
      aiOverLimit: combined['isOverLimit'] == true,
      pomodoroLockActive: nightLock?['active'] == true,
      bedtimeSlowdownActive: nightLock?['bedtimeSlowdownActive'] == true,
      aiRouterRunning: aiRouterRunning,
      aiRouterInstalled: aiRouterInstalled,
      threeFBrowserInstalled: threeFInstalled,
      detoxSynced: detoxMirror != null,
      macFfDailySec: (combined['remoteDailySec'] as num?)?.toInt() ?? 0,
      lastError: err,
    );
  }

  Future<bool> _checkPortAlive(int port) async {
    try {
      final Socket s = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 350),
      );
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<GithubReleaseInfo?> fetchLatestRelease(
    String repo, {
    String? tagPrefix,
  }) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final Uri url = tagPrefix == null
          ? Uri.parse('https://api.github.com/repos/$repo/releases/latest')
          : Uri.parse('https://api.github.com/repos/$repo/releases?per_page=20');
      final HttpClientRequest req = await client.getUrl(url);
      req.headers.set(HttpHeaders.userAgentHeader, 'FocusFence-Unified-App');
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final HttpClientResponse resp = await req.close().timeout(
        const Duration(seconds: 8),
      );
      if (resp.statusCode != 200) return null;
      final Object? decoded = jsonDecode(await utf8.decoder.bind(resp).join());
      Map<dynamic, dynamic>? chosen;
      if (decoded is Map) {
        chosen = decoded;
      } else if (decoded is List) {
        for (final Object? entry in decoded) {
          if (entry is Map && entry['draft'] != true) {
            final String tag = '${entry['tag_name'] ?? ''}';
            if (tagPrefix == null || tag.startsWith(tagPrefix)) {
              chosen = entry;
              break;
            }
          }
        }
      }
      if (chosen == null) return null;
      String? assetName;
      String? downloadUrl;
      final Object? assets = chosen['assets'];
      if (assets is List) {
        for (final Object? item in assets) {
          if (item is Map) {
            final String name = '${item['name'] ?? ''}';
            if (name.endsWith('.zip') || name.endsWith('.exe')) {
              assetName = name;
              downloadUrl = '${item['browser_download_url'] ?? ''}';
              break;
            }
          }
        }
      }
      return GithubReleaseInfo(
        tagName: '${chosen['tag_name'] ?? ''}',
        name: '${chosen['name'] ?? chosen['tag_name'] ?? ''}',
        htmlUrl: '${chosen['html_url'] ?? 'https://github.com/$repo/releases'}',
        assetName: assetName,
        downloadUrl: downloadUrl,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> installOrUpdate3FBrowser() async {
    final GithubReleaseInfo? rel = await fetchLatestRelease(
      'delight0517/FocusFense-Downloads',
      tagPrefix: '3f-browser-v',
    );
    if (rel == null || rel.downloadUrl == null) {
      return 'GitHub에서 3F Browser 릴리즈를 찾지 못했습니다.';
    }
    final String installDir = '$_localAppData\\Programs\\3F Browser';
    final File versionFile = File('$installDir\\3f_version.txt');
    if (await versionFile.exists()) {
      final String current = (await versionFile.readAsString()).trim();
      if (current == rel.tagName &&
          await File('$installDir\\3F.Browser.exe').exists()) {
        return '3F Browser가 이미 최신 버전(${rel.tagName})입니다.';
      }
    }
    final String zipPath = await downloadGithubAssetToTemp(
      rel.downloadUrl!,
      rel.assetName ?? '3F-Browser-Windows.zip',
    );
    await Process.run('taskkill', <String>['/F', '/IM', '3F.Browser.exe']);
    await Directory(installDir).create(recursive: true);
    final ProcessResult unzip = await Process.run(
      'powershell',
      <String>[
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        "Expand-Archive -LiteralPath '$zipPath' -DestinationPath '$installDir' -Force",
      ],
    );
    if (unzip.exitCode != 0) {
      return '3F Browser 압축 해제 실패: ${unzip.stderr}';
    }
    await versionFile.writeAsString('${rel.tagName}\n');
    try {
      await File(zipPath).delete();
    } catch (_) {}
    final String exePath = '$installDir\\3F.Browser.exe';
    if (await File(exePath).exists()) {
      await Process.start(exePath, const <String>[], mode: ProcessStartMode.detached);
    }
    return '3F Browser ${rel.tagName} 설치·업데이트 완료!';
  }

  Future<String> startAiRouterPlugin() async {
    if (await _checkPortAlive(18880)) {
      return 'AI Auto Router가 이미 실행 중입니다 (127.0.0.1:18880).';
    }
    final File serverJs = File(
      '$_localAppData\\Programs\\AIAccountRouter\\bin\\server.js',
    );
    if (!await serverJs.exists()) {
      return '미설치 상태입니다. GitHub(delight0517/jev-token-saving-system)에서 설치가 필요합니다.';
    }
    await Process.start(
      'node',
      <String>[serverJs.path],
      workingDirectory: serverJs.parent.parent.path,
      mode: ProcessStartMode.detached,
    );
    return 'AI Auto Router 플러그인을 시작했습니다 (127.0.0.1:18880).';
  }

  Future<String> downloadGithubAssetToTemp(
    String url,
    String fileName,
  ) async {
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final HttpClientRequest req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, 'FocusFence-Unified-App');
      final HttpClientResponse resp = await req.close().timeout(
        const Duration(seconds: 60),
      );
      if (resp.statusCode != 200) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final Directory dir = Directory(
        '$_localAppData\\FocusFense\\downloads',
      );
      await dir.create(recursive: true);
      final File out = File('${dir.path}\\$fileName');
      final IOSink sink = out.openWrite();
      await resp.forEach(sink.add);
      await sink.close();
      return out.path;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> cleanResetAllBlocks() async {
    final List<String> actions = <String>[];
    for (final String browser in const <String>[
      'chrome',
      'edge',
      'firefox',
      'aside',
      'whale',
    ]) {
      try {
        await setBrowserAllowed(browser, true);
        actions.add('$browser:허용');
      } catch (_) {}
    }
    try {
      await setAdultSitesBlocked(false);
      actions.add('성인차단:해제');
    } catch (_) {}
    try {
      await runAction('policy.patch', <String, Object?>{
        'adultSitesBlocked': false,
        'forceSafeSearch': false,
      });
    } catch (_) {}
    try {
      await runAction('quickBlock.clear', <String, Object?>{
        'debugOverride': true,
      });
      actions.add('빠른차단:해제');
    } catch (_) {}
    return 'Clean Reset 완료 (${actions.join(", ")})';
  }

  Future<String> sendFeedbackToForAi(String title, String message) async {
    final String cleanTitle = title.trim().isEmpty
        ? 'FocusFence 사용자 피드백'
        : title.trim();
    final String cleanBody = message.trim();
    if (cleanBody.isEmpty) {
      return '피드백 내용을 입력해 주세요.';
    }
    final File localQueue = File(
      '$_localAppData\\FocusFense\\user_feedback_for_ai.jsonl',
    );
    await localQueue.parent.create(recursive: true);
    await localQueue.writeAsString(
      '${jsonEncode(<String, Object?>{'title': cleanTitle, 'message': cleanBody, 'createdAt': DateTime.now().toUtc().toIso8601String()})}\n',
      mode: FileMode.append,
    );

    final File handoffScript = File(
      r'C:\Users\delig\Desktop\app dev\For_AI\For_AI_Windows_Edition\tools\for-ai-bridge\for_ai_handoff.py',
    );
    if (await handoffScript.exists()) {
      final ProcessResult res = await Process.run(
        'python',
        <String>[
          handoffScript.path,
          'handoff',
          'send',
          '--target',
          'windows',
          '--project',
          'focus_fence',
          '--title',
          '[FF 유저 피드백] $cleanTitle',
          '--instructions',
          cleanBody,
        ],
      );
      if (res.exitCode == 0) {
        return 'FOR AI에 피드백이 등록되었습니다!';
      }
    }
    return '로컬 피드백 큐에 저장되었습니다 (${localQueue.path}).';
  }

  Future<Map<String, Object?>?> runAction(
    String action,
    Map<String, Object?> arguments,
  ) async {
    return _httpJson('POST', '/control/action', body: <String, Object?>{
      'action': action,
      'arguments': arguments,
    });
  }

  Future<void> setBrowserAllowed(String browser, bool allow) async {
    await runAction(
      allow ? 'browser.enable' : 'browser.disable',
      <String, Object?>{
        'browser': browser,
        if (!allow) 'debugOverride': true,
      },
    );
  }

  Future<void> setAdultSitesBlocked(bool blocked) async {
    await runAction('policy.patch', <String, Object?>{
      'adultSitesBlocked': blocked,
    });
  }
}
