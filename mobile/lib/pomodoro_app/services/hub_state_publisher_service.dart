import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'timer_engine.dart';

/// Publishes this Windows app's state into the shared `releasepilot-hub` git
/// repo, at `apps/35closer-timer/windows/state.json` — the Windows-side
/// mirror of the Mac ReleasePilot side's `apps/35closer-timer/mac/state.json`
/// (see that file's `todo.md` request, 2026-08-05/06).
///
/// Protocol (see the hub's own
/// `apps/launchpad/mac/delivery/hub_bridge_delivery_README.md`, §B): clone/
/// pull the shared repo, write only under our own platform folder, `git add
/// -A`, commit, and push only if a commit actually happened. Implemented
/// with plain `Process.run('git', ...)` the same way this app already talks
/// to git-backed tooling elsewhere (see `six_vpn_bridge_service.dart` /
/// `app_update_service.dart` for the existing `Process.run` usage pattern in
/// this codebase).
///
/// Unlike the Mac side's `autoIdle`/`remoteHold`/`keepAwake`/`claudeProfiles`
/// fields, none of those concepts exist anywhere in this Flutter app today
/// (checked: no matches for `autoIdle`, `remoteHold`, `keepAwake`,
/// `claudeProfiles`, `codexProfiles` anywhere under lib/). Rather than invent
/// fake data for them, this publisher only fills fields this app can back
/// with a real source of truth, and marks the rest as not implemented.
class HubStatePublisherService {
  HubStatePublisherService._();
  static final HubStatePublisherService instance = HubStatePublisherService._();

  // Same cadence as MacSyncService's Wi-Fi poll (45s) would be too chatty
  // for a git push (every push is a new commit in a shared, permanent
  // history). Publish far less often — every 15 minutes — same idea as
  // MacSyncService.kPollInterval but scaled for "cheap to keep, expensive to
  // spam" git history instead of an HTTP poll.
  static const Duration kPublishInterval = Duration(minutes: 15);

  static const String _repoUrl = 'https://github.com/delight0517/releasepilot-hub.git';
  static const String _relativeStatePath = 'apps/35closer-timer/windows/state.json';
  static const String _relativeMacStatePath = 'apps/35closer-timer/mac/state.json';

  Timer? _timer;
  ProviderContainer? _container;
  bool _publishing = false;

  // Read-only mirror of the Mac side's hub state.json — status display only
  // (diagnostics tab), never drives the timer. The hub schema has no
  // lockMode/settings/sessions fields (see class doc), so it can't safely
  // back real mirroring the way MacSyncService's Wi-Fi/iCloud snapshots can.
  Map<String, Object?>? _lastMacHubState;
  DateTime? _lastMacHubReadAt;

  Map<String, Object?>? get lastMacHubState => _lastMacHubState;
  DateTime? get lastMacHubReadAt => _lastMacHubReadAt;

  /// Pulls the hub repo (no push) and reads the Mac side's status.json for
  /// display purposes only. Safe to call even if the hub clone doesn't
  /// exist yet or the Mac side hasn't published anything.
  Future<Map<String, Object?>?> readMacHubStateOnce() async {
    try {
      final Directory hub = Directory(_hubDir);
      if (!await hub.exists()) {
        return null;
      }
      final ProcessResult pull = await Process.run(
        'git',
        <String>['pull', '--ff-only', 'origin', 'main'],
        workingDirectory: hub.path,
      );
      if (pull.exitCode != 0) {
        AppLogger.instance
            .info('hub_state_publisher: mac-state pull non-zero (continuing): ${pull.stderr}');
      }
      final File macStateFile = File(p.join(hub.path, _relativeMacStatePath));
      if (!await macStateFile.exists()) {
        return null;
      }
      final String contents = await macStateFile.readAsString();
      final Object? decoded = jsonDecode(contents);
      if (decoded is! Map<String, Object?>) return null;
      _lastMacHubState = decoded;
      _lastMacHubReadAt = DateTime.now();
      return decoded;
    } catch (e) {
      AppLogger.instance.warn('hub_state_publisher: mac-state read failed: $e');
      return null;
    }
  }

  String get _hubDir =>
      p.join(Platform.environment['LOCALAPPDATA'] ?? '', 'LaunchPad', 'hub', 'releasepilot-hub');

  Timer? _readTimer;

  void start(ProviderContainer container) {
    _container = container;
    _timer?.cancel();
    _timer = Timer.periodic(kPublishInterval, (_) => publishOnce());
    // Fire one publish shortly after startup too, same reasoning as
    // MacSyncService's initial pullOnce() call — no reason to wait a full
    // interval before the very first snapshot lands.
    Future<void>.delayed(const Duration(seconds: 20), publishOnce);

    // Separate, independent read-only poll of the Mac side's hub status —
    // display-only (diagnostics tab), does not touch the publish path above
    // and never mutates timer state.
    _readTimer?.cancel();
    _readTimer = Timer.periodic(kPublishInterval, (_) => readMacHubStateOnce());
    Future<void>.delayed(const Duration(seconds: 25), readMacHubStateOnce);
  }

  void dispose() {
    _timer?.cancel();
    _readTimer?.cancel();
    _timer = null;
  }

  Map<String, Object?> buildStateJson() {
    final ProviderContainer? container = _container;
    final TimerState state =
        container != null ? container.read(timerEngineProvider) : const TimerState();

    String status;
    switch (state.phase) {
      case TimerPhase.idle:
        status = 'idle';
        break;
      case TimerPhase.focusRunning:
        status = state.isPaused ? 'paused' : 'running';
        break;
      case TimerPhase.breakRunning:
        status = state.isPaused ? 'breakPaused' : 'breakRunning';
        break;
    }

    return <String, Object?>{
      'app': '35Closer Timer (Windows / Vintage Pomodoro)',
      'updatedAt': DateTime.now().toIso8601String(),
      'timer': <String, Object?>{
        'status': status,
        'remainingSec': state.remainingSec,
        'totalSec': state.totalSec,
        // Windows build has no configurable "endAction" (shutdown/sleep on
        // completion) concept today — SystemPowerService only exposes a
        // manual shutdown button on the strict-lock break screen, not an
        // automatic end-of-timer action. Not fabricating one.
        'endAction': null,
      },
      // Mac's autoIdle / remoteHold / protectClaudeActivity block has no
      // Windows equivalent anywhere in this codebase (verified via grep
      // across lib/ — no matches for autoIdle/remoteHold/claudeQuietMinutes).
      'autoIdle': null,
      'resumeReminder': null,
      // No wake-lock / keep-awake service exists in this app (checked
      // system_power_service.dart — it only has shutdown/cancelShutdown and
      // a Start Menu escape hatch, no SetThreadExecutionState wake lock).
      'keepAwake': null,
      // No Claude/Codex CLI profile tracking exists in this app.
      'claudeProfiles': <String>[],
      'codexProfiles': <String>[],
      'lastCommand': null,
      'awayCleanup': null,
      'powerSchedule': <String, Object?>{
        'repeating': <Object?>[],
        'oneTime': <Object?>[],
        'summary': '확인 안 됨 (Windows에서 아직 미구현 — Task Scheduler/powercfg 기반 조회 코드 없음)',
      },
    };
  }

  /// Clones/pulls the hub, writes our platform's state.json, and commits +
  /// pushes only if something actually changed. Safe to call repeatedly —
  /// no-ops past the write step if there's nothing new to commit.
  Future<bool> publishOnce() async {
    if (_publishing) return false;
    _publishing = true;
    try {
      final Directory hub = Directory(_hubDir);
      if (!await hub.exists()) {
        AppLogger.instance.info('hub_state_publisher: hub clone missing at $_hubDir, cloning');
        await hub.parent.create(recursive: true);
        final ProcessResult clone =
            await Process.run('git', <String>['clone', _repoUrl, hub.path]);
        if (clone.exitCode != 0) {
          AppLogger.instance.warn('hub_state_publisher: git clone failed: ${clone.stderr}');
          return false;
        }
      } else {
        final ProcessResult pull = await Process.run(
          'git',
          <String>['pull', '--ff-only', 'origin', 'main'],
          workingDirectory: hub.path,
        );
        if (pull.exitCode != 0) {
          // Matches the hub protocol doc: a missing remote ref before the
          // first-ever push is expected/harmless, not fatal.
          AppLogger.instance
              .info('hub_state_publisher: git pull non-zero (continuing): ${pull.stderr}');
        }
      }

      final File stateFile = File(p.join(hub.path, _relativeStatePath));
      await stateFile.parent.create(recursive: true);
      final String json = const JsonEncoder.withIndent('  ').convert(buildStateJson());
      await stateFile.writeAsString('$json\n');

      final ProcessResult add =
          await Process.run('git', <String>['add', '-A'], workingDirectory: hub.path);
      if (add.exitCode != 0) {
        AppLogger.instance.warn('hub_state_publisher: git add failed: ${add.stderr}');
        return false;
      }

      final ProcessResult commit = await Process.run(
        'git',
        <String>['commit', '-m', 'windows: publish 35closer-timer state.json'],
        workingDirectory: hub.path,
      );
      if (commit.exitCode != 0) {
        // "nothing to commit" is the expected no-op case, not an error.
        AppLogger.instance.info('hub_state_publisher: nothing to commit');
        return false;
      }

      final ProcessResult push = await Process.run(
        'git',
        <String>['push', '-u', 'origin', 'HEAD:main'],
        workingDirectory: hub.path,
      );
      if (push.exitCode != 0) {
        AppLogger.instance.warn('hub_state_publisher: git push failed: ${push.stderr}');
        return false;
      }

      AppLogger.instance.info('hub_state_publisher: published state.json to hub and pushed');
      return true;
    } catch (e) {
      AppLogger.instance.warn('hub_state_publisher: publish failed: $e');
      return false;
    } finally {
      _publishing = false;
    }
  }
}
