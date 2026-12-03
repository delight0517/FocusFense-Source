import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'app_logger.dart';

/// Client-side "새 버전 나왔어요" checker for the released (MS Store / MSIX)
/// build — MVP_LAUNCH_CHECKLIST.md Q1-5 action item, replacing the abandoned
/// 3-week `install_autofix_schedule.ps1` auto-repair task (that was a
/// dev-only tool for running Claude headlessly against this PC's own
/// checkout — see TODO.md's 2026-07-31 note — not a way to get a new build
/// onto an end user's machine).
///
/// **Deliberately does NOT download or replace the running exe.** Two
/// independent reasons, both checked, not assumed:
///   1. MVP_LAUNCH_CHECKLIST.md §3 (Q3-1) settled on Microsoft Store
///      distribution via MSIX, packaged by the sibling LaunchPad app. An
///      MSIX-installed app's files live under a Store-managed,
///      integrity-protected location (`Program Files\WindowsApps\...`) —
///      the running process cannot legally overwrite its own package
///      directory even if it wanted to, and the Store already provides
///      automatic updates for exactly this distribution path. A
///      self-replacing updater would fight the platform, not complement it.
///   2. This app's `timer1` GitHub repo is **private**
///      (confirmed via `gh repo view delight0517/timer1 --json visibility`
///      -> `PRIVATE`) and the shared `releasepilot-hub` repo is
///      explicitly documented (this project's CLAUDE.md) as "git-based
///      only (no REST API, no PAT)". Neither can be polled anonymously by
///      a copy of this app running on someone else's PC — there is no
///      public endpoint today that a stranger's install could reach
///      without embedding a credential in the shipped binary, which is not
///      an acceptable thing to ship. **This is the server-side piece this
///      session could not stand up solo**: a small, PUBLIC, unauthenticated
///      JSON file (e.g. hosted on the already-public
///      `releasepilot-reports` GitHub Pages site, or a public GitHub
///      Release of a made-public copy of this repo) at a fixed URL, shaped
///      like [kManifestUrlPlaceholder]'s comment below. Until that exists,
///      [checkNow] fails closed (silently, no user-facing error) — the
///      class is safe to ship today and starts working the moment that one
///      file appears.
///
/// What this class DOES do, fully implemented: fetch that manifest (short
/// timeout, any failure = silent no-op, never blocks startup), compare its
/// `version` against the running `PackageInfo.version` (semver major.minor.patch,
/// matching this app's `x.y.z+build` pubspec scheme), and expose
/// [ReleaseUpdateState] for the Settings tab to show a dismissible "새 버전이
///있어요" banner with a link (Store listing once published, else a plain
/// download/notes URL from the manifest) — never an automatic install.
class ReleaseUpdateState {
  const ReleaseUpdateState({
    this.checked = false,
    this.updateAvailable = false,
    this.currentVersion,
    this.latestVersion,
    this.releaseNotesUrl,
    this.storeUrl,
  });

  final bool checked;
  final bool updateAvailable;
  final String? currentVersion;
  final String? latestVersion;
  final String? releaseNotesUrl;
  final String? storeUrl;

  ReleaseUpdateState copyWith({
    bool? checked,
    bool? updateAvailable,
    String? currentVersion,
    String? latestVersion,
    String? releaseNotesUrl,
    String? storeUrl,
  }) {
    return ReleaseUpdateState(
      checked: checked ?? this.checked,
      updateAvailable: updateAvailable ?? this.updateAvailable,
      currentVersion: currentVersion ?? this.currentVersion,
      latestVersion: latestVersion ?? this.latestVersion,
      releaseNotesUrl: releaseNotesUrl ?? this.releaseNotesUrl,
      storeUrl: storeUrl ?? this.storeUrl,
    );
  }
}

class ReleaseUpdateCheckService extends StateNotifier<ReleaseUpdateState> {
  ReleaseUpdateCheckService() : super(const ReleaseUpdateState());
  static final ReleaseUpdateCheckService instance = ReleaseUpdateCheckService();

  /// PLACEHOLDER — not live yet (see class doc, reason 2). Expected shape
  /// once hosted:
  /// `{"version": "0.2.4", "releaseNotesUrl": "https://...", "storeUrl": "https://apps.microsoft.com/detail/..."}`
  /// Swap this for the real public URL as soon as one of the two hosting
  /// options in the class doc is stood up — nothing else in this class
  /// needs to change.
  static const String kManifestUrlPlaceholder =
      'https://delight0517.github.io/releasepilot-reports/apps/35closer-timer/release_manifest.json';

  static const Duration kCheckInterval = Duration(hours: 6);
  static const Duration kHttpTimeout = Duration(seconds: 6);

  Timer? _timer;
  String? _manifestUrl = kManifestUrlPlaceholder;

  /// Tests / future config can point this at a different URL; passing null
  /// disables checking entirely (kept distinct from "checked but failed" in
  /// the log so a deliberately-disabled state doesn't look like a network
  /// error).
  void configureManifestUrl(String? url) {
    _manifestUrl = url;
  }

  void startPeriodicCheck() {
    _timer?.cancel();
    unawaited(checkNow());
    _timer = Timer.periodic(kCheckInterval, (_) => unawaited(checkNow()));
  }

  void stopPeriodicCheck() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> checkNow() async {
    final String? url = _manifestUrl;
    if (url == null || url.isEmpty) return;

    final PackageInfo info = await PackageInfo.fromPlatform();
    final String current = info.version;

    try {
      final HttpClient client = HttpClient();
      client.connectionTimeout = kHttpTimeout;
      final HttpClientRequest req = await client.getUrl(Uri.parse(url)).timeout(kHttpTimeout);
      final HttpClientResponse res = await req.close().timeout(kHttpTimeout);
      if (res.statusCode != 200) {
        AppLogger.instance.info('release_update: manifest fetch non-200 (${res.statusCode}) — skipping this cycle');
        client.close(force: true);
        state = state.copyWith(checked: true, currentVersion: current);
        return;
      }
      final String body = await res.transform(utf8.decoder).join().timeout(kHttpTimeout);
      client.close();

      final Map<String, Object?> json = jsonDecode(body) as Map<String, Object?>;
      final String? latest = json['version'] as String?;
      final String? notesUrl = json['releaseNotesUrl'] as String?;
      final String? storeUrl = json['storeUrl'] as String?;
      if (latest == null || latest.isEmpty) {
        AppLogger.instance.warn('release_update: manifest missing "version" field — ignoring');
        state = state.copyWith(checked: true, currentVersion: current);
        return;
      }

      final bool newer = _isNewer(latest, current);
      state = ReleaseUpdateState(
        checked: true,
        updateAvailable: newer,
        currentVersion: current,
        latestVersion: latest,
        releaseNotesUrl: notesUrl,
        storeUrl: storeUrl,
      );
      if (newer) {
        AppLogger.instance.info('release_update: newer version available ($current -> $latest)');
      }
    } catch (e) {
      // Expected/common today (manifest not hosted yet, offline, etc.) —
      // never surfaced to the user, never retried faster than the normal
      // interval. See class doc reason 2.
      AppLogger.instance.info('release_update: check failed (expected until manifest is hosted): $e');
      state = state.copyWith(checked: true, currentVersion: current);
    }
  }

  /// Plain major.minor.patch comparison — this app's versions are always
  /// that shape (see pubspec.yaml `version: 0.2.3+6`), so no need for a full
  /// semver/pre-release parser.
  bool _isNewer(String remote, String local) {
    List<int> parse(String v) {
      final String core = v.split('+').first.split('-').first;
      return core.split('.').map((String s) => int.tryParse(s) ?? 0).toList();
    }

    final List<int> r = parse(remote);
    final List<int> l = parse(local);
    for (int i = 0; i < 3; i++) {
      final int rv = i < r.length ? r[i] : 0;
      final int lv = i < l.length ? l[i] : 0;
      if (rv != lv) return rv > lv;
    }
    return false;
  }
}

final StateNotifierProvider<ReleaseUpdateCheckService, ReleaseUpdateState> releaseUpdateProvider =
    StateNotifierProvider<ReleaseUpdateCheckService, ReleaseUpdateState>(
        (Ref ref) => ReleaseUpdateCheckService.instance);
