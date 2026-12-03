import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'installed_update_service.dart';
import 'settings_service.dart';
import 'build_info_service.dart';
import 'mac_sync_service.dart';
import 'single_instance_service.dart';
import 'module_update_guard.dart';
import 'lock_exception_api_server.dart';
import 'keyboard_block_service.dart';

enum UpdateApplyBlockedReason {
  timerRunning,
  lockActive,
  syncInFlight,
  notAvailable,
  launchFailed,
  unsavedEdits,
}

class UpdateApplyResult {
  const UpdateApplyResult({required this.ok, this.blockedReason});
  final bool ok;
  final UpdateApplyBlockedReason? blockedReason;
}

class AppUpdateState {
  const AppUpdateState({
    this.available = false,
    this.latestBuildId,
    this.latestBuiltAt,
    this.checking = false,
    this.sourceChanged = false,
    this.rebuilding = false,
  });

  /// A build already sitting on disk (produced by build_and_relaunch.ps1,
  /// possibly by a Claude/human session run manually) is newer than the one
  /// currently running — cheap to apply, just a self-restart.
  final bool available;
  final String? latestBuildId;
  final DateTime? latestBuiltAt;
  final bool checking;

  /// `lib/**/*.dart` has been edited more recently than the running exe was
  /// built, and no newer build exists on disk yet — [rebuildAndRestart]
  /// actually has to compile first. Mutually exclusive with [available] in
  /// practice (a fresh build clears this), but kept as a separate flag
  /// rather than reusing `available` so the UI/button can tell "just
  /// restart" apart from "needs a real rebuild, will take ~20-30s".
  final bool sourceChanged;

  /// True for the few seconds between the user pressing rebuild and the
  /// build script killing this process — purely cosmetic (there's no
  /// meaningful "cancel" once the script starts), so the button can show a
  /// spinner instead of appearing to do nothing.
  final bool rebuilding;

  AppUpdateState copyWith({
    bool? available,
    String? latestBuildId,
    DateTime? latestBuiltAt,
    bool? checking,
    bool? sourceChanged,
    bool? rebuilding,
  }) {
    return AppUpdateState(
      available: available ?? this.available,
      latestBuildId: latestBuildId ?? this.latestBuildId,
      latestBuiltAt: latestBuiltAt ?? this.latestBuiltAt,
      checking: checking ?? this.checking,
      sourceChanged: sourceChanged ?? this.sourceChanged,
      rebuilding: rebuilding ?? this.rebuilding,
    );
  }
}

/// Detects when `scripts/build_and_relaunch.ps1` has produced a newer local
/// build than the one currently running, and self-restarts into it on
/// request — the fix for "코드를 고쳐도 실행 중인 앱은 옛날 버전이라 안 바뀐 것처럼
/// 보인다" (exactly what happened with the tag-picker feature: it was
/// correct in the source, just not yet running).
///
/// Never touches the network and never downloads anything — "latest" means
/// "the exe already sitting on disk next to this one, built more recently
/// than the copy currently in memory". [SingleInstanceService]'s file lock
/// already guarantees at most one instance runs at a time; this only adds
/// "and make sure that one instance is the newest build".
class AppUpdateService extends StateNotifier<AppUpdateState> {
  AppUpdateService() : super(const AppUpdateState());
  static final AppUpdateService instance = AppUpdateService();

  final InstalledUpdateService installed = InstalledUpdateService();
  Future<Map<String, Object?>> Function()? _captureForUpdate;
  Future<void> Function()? _exitForUpdate;
  bool Function()? _timerIdle;
  bool get _activeInputLock =>
      LockExceptionApiServer.instance.mediaLockActive ||
      KeyboardBlockService.instance.isInstalled;
  bool _checkingInstalled = false;
  static const autoUpdateKey = 'auto_apply_installed_updates';
  Future<bool> automaticEnabled() =>
      SettingsService.instance.getBool(autoUpdateKey, true);
  Future<void> setAutomatic(bool enabled) =>
      SettingsService.instance.setBool(autoUpdateKey, enabled);
  void bindRuntime({
    required Future<Map<String, Object?>> Function() capture,
    required Future<void> Function() exitApplication,
    required bool Function() timerIdle,
  }) {
    _captureForUpdate = capture;
    _exitForUpdate = exitApplication;
    _timerIdle = timerIdle;
    unawaited(checkNow());
  }

  Future<Map<String, Object?>> installedStatus() async {
    final next = await installed.candidate();
    Object? receipt;
    if (await installed.journal.exists())
      receipt = jsonDecode(await installed.journal.readAsString());
    return {
      'automatic': await automaticEnabled(),
      'activeExecutable': installed.currentExe,
      'available': next != null,
      'candidateBuildId': next?['buildId'],
      'queuedUntilIdle': next != null && _timerIdle?.call() == false,
      'receipt': receipt,
      'editGuard': ModuleUpdateGuard.instance.status,
    };
  }

  final BuildInfoService _buildInfo = BuildInfoService.instance;

  String? _loadedBuildId;
  DateTime? _loadedExeModifiedAt;
  Timer? _pollTimer;

  /// "자체 rebuilder" (2026-08-05 user request): resolves the project root
  /// (repo containing `scripts/build_and_relaunch.ps1`) from the running
  /// exe's own path — `build\windows\x64\runner\<Config>\vintage_pomodoro.exe`
  /// is always exactly 4 levels under the repo root when launched from a dev
  /// checkout via the build script. Null (feature silently disabled, same
  /// pattern as `_loadedBuildId == null` above) for a packaged end-user
  /// install with no source tree next to it — there is nothing to rebuild
  /// there.
  String? _projectRoot;
  String? _buildConfig; // "Debug" | "Release", read off the exe's own path

  Future<void> _resolveProjectRoot() async {
    try {
      final String exeDir = p.dirname(Platform.resolvedExecutable);
      _buildConfig = p.basename(
        exeDir,
      ); // .../runner/Debug or .../runner/Release
      // exeDir = <root>/build/windows/x64/runner/<Config> — 5 levels up, not
      // 4 (an off-by-one here silently disabled self-rebuild entirely, since
      // it landed on .../build instead of the actual repo root and neither
      // scripts/ nor lib/ exist there — caught by testing this live).
      final String candidateRoot = p.dirname(
        p.dirname(p.dirname(p.dirname(p.dirname(exeDir)))),
      );
      final bool hasScript = await File(
        p.join(candidateRoot, 'scripts', 'build_and_relaunch.ps1'),
      ).exists();
      final bool hasLib = await Directory(
        p.join(candidateRoot, 'lib'),
      ).exists();
      if (hasScript && hasLib) {
        _projectRoot = candidateRoot;
      }
    } catch (_) {
      _projectRoot = null;
    }
  }

  /// Call once at startup, before the first [checkNow] — captures "what am
  /// I right now" so later checks have something to compare against. Silent
  /// no-op (no update-checking ever fires) if no `build_info.json` exists
  /// next to the running exe — e.g. a `flutter run` dev session that didn't
  /// go through the build script.
  Future<void> initLoadedVersion() async {
    final BuildInfo? info = await _buildInfo.readCurrent();
    _loadedBuildId = info?.buildId;
    _loadedExeModifiedAt = await _buildInfo.exeModifiedAt();
    await _resolveProjectRoot();
    AppLogger.instance.info(
      'app_update: loaded build id=${_loadedBuildId ?? "(none — not launched via build script)"}, '
      'projectRoot=${_projectRoot ?? "(none — packaged install, self-rebuild disabled)"}',
    );
  }

  void startPeriodicCheck() {
    _pollTimer?.cancel();
    unawaited(checkNow());
    _pollTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(checkNow()),
    );
  }

  void stopPeriodicCheck() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> checkNow({bool autoApply = true}) async {
    if (_checkingInstalled) return;
    if (Platform.isWindows && !_checkingInstalled) {
      _checkingInstalled = true;
      try {
        final next = await installed.candidate();
        if (next != null) {
          state = AppUpdateState(
            available: true,
            latestBuildId: next['buildId'] as String,
          );
          if (autoApply &&
              _captureForUpdate != null &&
              _timerIdle?.call() == true &&
              await automaticEnabled()) {
            await applyUpdateAndRestart(timerIsIdle: true);
          }
          return;
        }
      } catch (error) {
        AppLogger.instance.warn('app_update: installed update refused: $error');
        return;
      } finally {
        _checkingInstalled = false;
      }
    }
    // Nothing to compare against — this instance wasn't launched via the
    // build script, so it has no baseline buildId. Stay silent rather than
    // false-alarming on every launch.
    if (_loadedBuildId == null) return;

    state = state.copyWith(checking: true);
    final BuildInfo? info = await _buildInfo.readCurrent();
    final DateTime? exeModified = await _buildInfo.exeModifiedAt();

    final bool buildIdChanged = info != null && info.buildId != _loadedBuildId;
    // Belt-and-suspenders per user request: if a build-script bug ever
    // leaves buildId stale despite the binary actually changing, the exe's
    // own mtime moving is still caught.
    final bool exeChanged =
        exeModified != null &&
        _loadedExeModifiedAt != null &&
        exeModified.isAfter(_loadedExeModifiedAt!);

    final bool available = buildIdChanged || exeChanged;
    // Only worth scanning `lib/` when there's ALREADY no newer build sitting
    // on disk — if `available` is true, applying that is strictly cheaper
    // (a restart) than a rebuild, and may well already include whatever
    // source changes exist.
    final bool sourceChanged = !available && await _isSourceNewerThanExe();
    state = AppUpdateState(
      available: available,
      latestBuildId: info?.buildId,
      latestBuiltAt: info?.builtAt,
      checking: false,
      sourceChanged: sourceChanged,
    );
    if (available) {
      AppLogger.instance.info(
        'app_update: newer local build detected (${info?.buildId ?? "exe mtime changed"})',
      );
    } else if (sourceChanged) {
      AppLogger.instance.info(
        'app_update: lib/ has edits newer than the running build — rebuild available',
      );
    }
  }

  /// "자체 rebuilder" step 1: is there a `.dart` file under `lib/` edited
  /// more recently than the exe currently running? Deliberately just an
  /// mtime scan (not a content hash like `.claude/hooks/auto_rebuild.ps1`
  /// uses) — cheap enough to run every 60s poll, and false-positives here
  /// only cost an unnecessary-but-harmless rebuild, not a wrong skip.
  Future<bool> _isSourceNewerThanExe() async {
    final String? root = _projectRoot;
    final DateTime? exeModified = _loadedExeModifiedAt;
    if (root == null || exeModified == null) return false;
    try {
      final Directory libDir = Directory(p.join(root, 'lib'));
      await for (final FileSystemEntity entity in libDir.list(
        recursive: true,
      )) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final DateTime modified = (await entity.stat()).modified;
        if (modified.isAfter(exeModified)) return true;
      }
      return false;
    } catch (e) {
      AppLogger.instance.warn('app_update: source-scan failed: $e');
      return false;
    }
  }

  /// Self-restarts into the newer build. Guarded so an active session is
  /// never interrupted (per user request: never mid-focus/mid-break) and an
  /// in-flight Mac sync push is never cut off mid-request.
  Future<UpdateApplyResult> applyUpdateAndRestart({
    required bool timerIsIdle,
  }) async {
    if (ModuleUpdateGuard.instance.hasActiveEdits) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.unsavedEdits,
      );
    }
    if (!state.available) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.notAvailable,
      );
    }
    final bool liveTimerIsIdle = _timerIdle?.call() ?? timerIsIdle;
    if (!liveTimerIsIdle && !timerIsIdle) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.timerRunning,
      );
    }

    // Give an in-flight sync push up to 5s to finish rather than cutting it
    // off — pushes are small JSON round-trips (a few seconds worst case),
    // never a long-running transfer, so this is a short, bounded wait.
    for (int i = 0; i < 10; i++) {
      if (!MacSyncService.instance.isSyncInFlight) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (MacSyncService.instance.isSyncInFlight) {
      AppLogger.instance.warn(
        'app_update: aborted — sync still in flight after 5s wait',
      );
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.syncInFlight,
      );
    }

    final bool timerStillIdle = _timerIdle?.call() ?? timerIsIdle;
    if (!timerStillIdle && !timerIsIdle) {
      return UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.timerRunning,
      );
    }

    final candidate = await installed.candidate();
    if (!timerStillIdle && candidate == null) {
      // The in-place relaunch fallback has no verified session handoff.
      // Active sessions may restart only through the installed updater.
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.timerRunning,
      );
    }
    if (candidate != null) {
      if (_captureForUpdate == null || _exitForUpdate == null) {
        return const UpdateApplyResult(
          ok: false,
          blockedReason: UpdateApplyBlockedReason.notAvailable,
        );
      }
      try {
        final applied = await installed.apply(
          capture: _captureForUpdate!,
          exitApplication: _exitForUpdate!,
          canExit: () => !ModuleUpdateGuard.instance.hasActiveEdits,
        );
        return UpdateApplyResult(
          ok: applied,
          blockedReason: applied ? null : UpdateApplyBlockedReason.notAvailable,
        );
      } catch (error) {
        AppLogger.instance.warn(
          'app_update: installed apply failed; app kept running: $error',
        );
        return const UpdateApplyResult(
          ok: false,
          blockedReason: UpdateApplyBlockedReason.launchFailed,
        );
      }
    }
    try {
      AppLogger.instance.info(
        'app_update: applying update (build ${state.latestBuildId}) — relaunching',
      );
      final Process process = await Process.start(
        Platform.resolvedExecutable,
        <String>[],
        mode: ProcessStartMode.detached,
      );
      AppLogger.instance.info(
        'app_update: spawned new instance pid=${process.pid}',
      );
      await SingleInstanceService.instance.release();
      // Give the new process a moment to acquire the single-instance lock
      // before this one fully exits, so it never races into "already
      // running" and just refocuses this (about-to-die) window instead.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      exit(0);
    } catch (e) {
      AppLogger.instance.error('app_update: relaunch failed', error: e);
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.launchFailed,
      );
    }
  }

  /// "자체 rebuilder" step 2 (2026-08-05 user request): actually invokes
  /// `scripts/build_and_relaunch.ps1` on itself instead of only ever being
  /// able to relaunch an already-built exe. Same idle/sync guards as
  /// [applyUpdateAndRestart] — a rebuild kills this process outright
  /// (Stop-Process inside the script), so it must never fire mid-session.
  ///
  /// Deliberately does NOT wait for the script to finish or manually exit
  /// itself afterward: the script's own step 1 ("closing running
  /// instance(s)") kills this process forcibly once it reaches the actual
  /// build, and [SingleInstanceService]'s lock is a real OS file lock (see
  /// its doc) that releases automatically on that kill — nothing here needs
  /// to clean that up by hand. This method's job ends the moment the script
  /// is launched; [AppUpdateState.rebuilding] just gives the UI something to
  /// show while that happens in the background.
  Future<UpdateApplyResult> rebuildAndRestart({
    required bool timerIsIdle,
  }) async {
    if (ModuleUpdateGuard.instance.hasActiveEdits) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.unsavedEdits,
      );
    }
    final String? root = _projectRoot;
    if (root == null || !state.sourceChanged) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.notAvailable,
      );
    }
    if (!timerIsIdle) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.timerRunning,
      );
    }
    if (_activeInputLock) {
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.lockActive,
      );
    }
    for (int i = 0; i < 10; i++) {
      if (!MacSyncService.instance.isSyncInFlight) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (MacSyncService.instance.isSyncInFlight) {
      AppLogger.instance.warn(
        'app_update: rebuild aborted — sync still in flight after 5s wait',
      );
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.syncInFlight,
      );
    }
    if (_activeInputLock || _timerIdle?.call() == false) {
      return UpdateApplyResult(
        ok: false,
        blockedReason: _activeInputLock
            ? UpdateApplyBlockedReason.lockActive
            : UpdateApplyBlockedReason.timerRunning,
      );
    }

    try {
      final String scriptPath = p.join(
        root,
        'scripts',
        'build_and_relaunch.ps1',
      );
      AppLogger.instance.info(
        'app_update: self-rebuild starting (config=${_buildConfig ?? "Debug"}, script=$scriptPath)',
      );
      state = state.copyWith(rebuilding: true);
      await Process.start('powershell.exe', <String>[
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        scriptPath,
        '-Config',
        _buildConfig == 'Release' ? 'Release' : 'Debug',
      ], mode: ProcessStartMode.detached);
      return const UpdateApplyResult(ok: true);
    } catch (e) {
      AppLogger.instance.error(
        'app_update: self-rebuild launch failed',
        error: e,
      );
      state = state.copyWith(rebuilding: false);
      return const UpdateApplyResult(
        ok: false,
        blockedReason: UpdateApplyBlockedReason.launchFailed,
      );
    }
  }
}

final StateNotifierProvider<AppUpdateService, AppUpdateState>
appUpdateProvider = StateNotifierProvider<AppUpdateService, AppUpdateState>(
  (Ref ref) => AppUpdateService.instance,
);
