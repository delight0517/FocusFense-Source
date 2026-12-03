import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import 'local_database.dart';
import 'universal_browser_block_service.dart';
import 'usage_quota_enforcer_service.dart';

/// Persisted book / writing preferences bridged with AIEB (AI Educational Book).
final class AiebBookSettings {
  const AiebBookSettings({
    this.dailyWritingGoalMinutes = 45,
    this.dailyReadingGoalPages = 20,
    this.exemptDuringFocus = true,
    this.autoLinkPomodoro = true,
    this.preferredMode = 'both',
    this.autoLaunchAiebOnFocus = false,
  });

  final int dailyWritingGoalMinutes;
  final int dailyReadingGoalPages;
  final bool exemptDuringFocus;
  final bool autoLinkPomodoro;
  final String preferredMode; // 'write' | 'read' | 'both'
  final bool autoLaunchAiebOnFocus;

  AiebBookSettings copyWith({
    int? dailyWritingGoalMinutes,
    int? dailyReadingGoalPages,
    bool? exemptDuringFocus,
    bool? autoLinkPomodoro,
    String? preferredMode,
    bool? autoLaunchAiebOnFocus,
  }) => AiebBookSettings(
    dailyWritingGoalMinutes:
        dailyWritingGoalMinutes ?? this.dailyWritingGoalMinutes,
    dailyReadingGoalPages: dailyReadingGoalPages ?? this.dailyReadingGoalPages,
    exemptDuringFocus: exemptDuringFocus ?? this.exemptDuringFocus,
    autoLinkPomodoro: autoLinkPomodoro ?? this.autoLinkPomodoro,
    preferredMode: preferredMode ?? this.preferredMode,
    autoLaunchAiebOnFocus:
        autoLaunchAiebOnFocus ?? this.autoLaunchAiebOnFocus,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'dailyWritingGoalMinutes': dailyWritingGoalMinutes,
    'dailyReadingGoalPages': dailyReadingGoalPages,
    'exemptDuringFocus': exemptDuringFocus,
    'autoLinkPomodoro': autoLinkPomodoro,
    'preferredMode': preferredMode,
    'autoLaunchAiebOnFocus': autoLaunchAiebOnFocus,
  };

  factory AiebBookSettings.fromJson(Map<String, dynamic> map) =>
      AiebBookSettings(
        dailyWritingGoalMinutes:
            (map['dailyWritingGoalMinutes'] as num?)?.toInt().clamp(5, 360) ??
            45,
        dailyReadingGoalPages:
            (map['dailyReadingGoalPages'] as num?)?.toInt().clamp(1, 300) ?? 20,
        exemptDuringFocus: (map['exemptDuringFocus'] as bool?) ?? true,
        autoLinkPomodoro: (map['autoLinkPomodoro'] as bool?) ?? true,
        preferredMode: switch (map['preferredMode']) {
          'write' || 'read' || 'both' => map['preferredMode'] as String,
          _ => 'both',
        },
        autoLaunchAiebOnFocus:
            (map['autoLaunchAiebOnFocus'] as bool?) ?? false,
      );
}

final class BrowserLossItem {
  const BrowserLossItem({
    required this.id,
    required this.subject,
    required this.label,
    required this.usedSec,
    required this.limitSec,
    required this.hasLimit,
  });

  final String id;
  final String subject;
  final String label;
  final int usedSec;
  final int limitSec;
  final bool hasLimit;

  double get ratio =>
      limitSec > 0 ? (usedSec / limitSec).clamp(0.0, 1.0) : 0.0;
  bool get exceeded => hasLimit && limitSec > 0 && usedSec >= limitSec;
}

final class BrowserLossSummary {
  const BrowserLossSummary({
    required this.todayGrandSec,
    required this.trackedWebTotalSec,
    required this.items,
  });

  final int todayGrandSec;
  final int trackedWebTotalSec;
  final List<BrowserLossItem> items;
}

/// Manages bundled/companion apps: 3F Browser time loss and AIEB book integration.
final class BundledCompanionService extends ChangeNotifier {
  BundledCompanionService._();
  static final BundledCompanionService instance = BundledCompanionService._();

  static const String _kBookSettingsKey = 'ff_aieb_book_settings_v1';
  static final Uri aiebSiteUri = Uri(
    scheme: 'https',
    host: 'delight0517.github.io',
    path: '/ai-educational-book/',
  );
  static final Uri aiebReleasesUri = Uri(
    scheme: 'https',
    host: 'github.com',
    path: '/delight0517/ai-educational-book/releases/latest',
  );

  static const List<(String host, String label)> _defaultWatchHosts = <(String, String)>[
    ('youtube.com', 'YouTube'),
    ('instagram.com', 'Instagram'),
    ('comic.naver.com', '네이버 웹툰'),
    ('twitch.tv', 'Twitch'),
    ('x.com', 'X (Twitter)'),
  ];

  Future<String?> find3fBrowserExecutable() async {
    if (!Platform.isWindows) return null;
    final String exeDir = File(Platform.resolvedExecutable).parent.path;
    final String? local = Platform.environment['LOCALAPPDATA'];
    final List<String> candidates = <String>[
      '$exeDir\\3FBrowser\\3F.Browser.exe',
      if (local != null && local.isNotEmpty)
        '$local\\Programs\\3F Browser\\3F.Browser.exe',
    ];
    for (final String candidate in candidates) {
      if (await File(candidate).exists()) return candidate;
    }
    return null;
  }

  Future<bool> launch3fBrowser() async {
    final String? exe = await find3fBrowserExecutable();
    if (exe == null) return false;
    await Process.start(
      exe,
      const <String>[],
      workingDirectory: File(exe).parent.path,
      mode: ProcessStartMode.detached,
      runInShell: false,
    );
    return true;
  }

  Future<String?> findAiebExecutable() async {
    if (!Platform.isWindows) return null;
    final String exeDir = File(Platform.resolvedExecutable).parent.path;
    final String? local = Platform.environment['LOCALAPPDATA'];
    final List<String> candidates = <String>[
      '$exeDir\\AIEB\\AiEducationalBook.exe',
      if (local != null && local.isNotEmpty)
        '$local\\AI Educational Book\\AiEducationalBook.exe',
    ];
    for (final String candidate in candidates) {
      if (await File(candidate).exists()) return candidate;
    }
    return null;
  }

  Future<bool> launchAieb() async {
    final String? exe = await findAiebExecutable();
    if (exe == null) return false;
    await Process.start(
      exe,
      const <String>[],
      workingDirectory: File(exe).parent.path,
      mode: ProcessStartMode.detached,
      runInShell: false,
    );
    return true;
  }

  Future<void> openAiebDownloadPage({bool releases = false}) async {
    await launchUrl(
      releases ? aiebReleasesUri : aiebSiteUri,
      mode: LaunchMode.externalApplication,
    );
  }

  Future<String> ensureBookWorkspaceDir() async {
    final String? profile =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final String base = profile ?? Directory.current.path;
    final Directory dir = Directory('$base${Platform.pathSeparator}Documents${Platform.pathSeparator}FocusFence Books');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<void> openBookWorkspaceFolder() async {
    final String dirPath = await ensureBookWorkspaceDir();
    if (Platform.isWindows) {
      await Process.start(
        'explorer.exe',
        <String>[dirPath],
        mode: ProcessStartMode.detached,
        runInShell: false,
      );
    } else if (Platform.isMacOS) {
      await Process.start('open', <String>[dirPath]);
    }
  }

  Future<AiebBookSettings> loadBookSettings() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_kBookSettingsKey);
    if (raw == null || raw.isEmpty) return const AiebBookSettings();
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return AiebBookSettings.fromJson(decoded);
      }
      if (decoded is Map) {
        return AiebBookSettings.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // Return defaults if corrupt.
    }
    return const AiebBookSettings();
  }

  Future<void> saveBookSettings(AiebBookSettings settings) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kBookSettingsKey, jsonEncode(settings.toJson()));
    notifyListeners();
  }

  Future<BrowserLossSummary> loadBrowserLossSummary() async {
    final LocalDatabase db = LocalDatabase.instance;
    final DateTime now = DateTime.now();
    final int grandSec = await db.usageDailyGrandTotal(now);
    final List<Map<String, Object?>> limitRows = await db.usageLimits();

    final Map<String, BrowserLossItem> bySubject = <String, BrowserLossItem>{};
    int webTotal = 0;

    for (final Map<String, Object?> row in limitRows) {
      final String subject = (row['subject'] as String?) ?? '';
      if (subject.isEmpty) continue;
      final String label = (row['display_label'] as String?) ?? subject;
      final int limitSec = (row['max_seconds_per_day'] as int?) ?? 0;
      final String id = (row['id'] as String?) ?? const Uuid().v4();
      final int usedSec = await db.usageDailyTotal(subject, now);
      if (subject.startsWith('web:') ||
          subject.toLowerCase().contains('3f') ||
          subject.toLowerCase().contains('browser')) {
        webTotal += usedSec;
      }
      bySubject[subject] = BrowserLossItem(
        id: id,
        subject: subject,
        label: label,
        usedSec: usedSec,
        limitSec: limitSec,
        hasLimit: true,
      );
    }

    for (final (String host, String label) in _defaultWatchHosts) {
      final String subject = LocalDatabase.usageSubjectForWebHost(host);
      if (bySubject.containsKey(subject)) continue;
      final int usedSec = await db.usageDailyTotal(subject, now);
      webTotal += usedSec;
      if (usedSec > 0) {
        bySubject[subject] = BrowserLossItem(
          id: 'watch:$host',
          subject: subject,
          label: label,
          usedSec: usedSec,
          limitSec: 0,
          hasLimit: false,
        );
      }
    }

    final List<BrowserLossItem> items = bySubject.values.toList()
      ..sort((BrowserLossItem a, BrowserLossItem b) {
        if (a.exceeded != b.exceeded) return a.exceeded ? -1 : 1;
        return b.usedSec.compareTo(a.usedSec);
      });

    return BrowserLossSummary(
      todayGrandSec: grandSec,
      trackedWebTotalSec: webTotal > 0 ? webTotal : grandSec,
      items: items,
    );
  }

  Future<void> applyQuickWebBudget({
    required String host,
    required String label,
    required int dailyMinutes,
  }) async {
    final String cleanHost = host
        .trim()
        .toLowerCase()
        .replaceFirst(RegExp(r'^https?://'), '')
        .split('/')
        .first;
    if (cleanHost.isEmpty) {
      throw ArgumentError('유효한 웹사이트 도메인을 입력해 주세요.');
    }
    final LocalDatabase db = LocalDatabase.instance;
    final String subject = LocalDatabase.usageSubjectForWebHost(cleanHost);
    final List<Map<String, Object?>> existing =
        await db.usageLimitsForSubject(subject);
    final String id = existing.isNotEmpty
        ? (existing.first['id'] as String? ?? const Uuid().v4())
        : const Uuid().v4();
    await db.upsertUsageLimit(
      id: id,
      subject: subject,
      displayLabel: label.trim().isEmpty ? cleanHost : label.trim(),
      maxSecondsPerDay: dailyMinutes * 60,
      quotaMode: 'daily',
      windowSeconds: 0,
      sessionMaxSeconds: 0,
      sessionPeriodSeconds: 0,
    );
    await UsageQuotaEnforcerService.instance.evaluateAndApply();
    UniversalBrowserBlockService.instance.scheduleSync(
      reason: 'quick_browser_budget',
    );
    notifyListeners();
  }
}
