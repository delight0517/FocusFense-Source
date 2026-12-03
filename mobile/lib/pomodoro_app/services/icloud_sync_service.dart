import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/no_lock_slot.dart';
import 'app_logger.dart';
import 'mac_sync_service.dart';
import 'no_lock_schedule_service.dart';
import 'settings_service.dart';
import 'sync_channel_drift_logger.dart';
import 'time_sync_health_service.dart';
import 'timer_engine.dart';
import 'world_clock_service.dart';

const Uuid _uuid = Uuid();

/// Stable identity for fields in the optional shared-folder mirror.
/// Kept as a pure function so schedule-only changes cannot silently regress.
String buildIcloudSnapshotFingerprintForSync(Map<String, Object?> snapshot) {
  final Map<String, Object?>? timer =
      snapshot['timer'] as Map<String, Object?>?;
  return jsonEncode(<String, Object?>{
    'timer': timer == null
        ? null
        : <String, Object?>{
            'mode': timer['mode'],
            'running': timer['running'],
            'startsAt': timer['startsAt'],
            'endsAt': timer['endsAt'],
          },
    'settings': snapshot['settings'],
    'scheduledBreakRules': snapshot['scheduledBreakRules'],
    'durationOverrideRules': snapshot['durationOverrideRules'],
    'windowsTagData': snapshot['windowsTagData'],
  });
}

/// Second sync channel alongside [MacSyncService]'s Wi-Fi/HTTP one — reads
/// and writes plain JSON files inside the local iCloud Drive folder (which
/// "iCloud for Windows" mirrors to/from Apple's servers, and the Mac app
/// reads/writes directly on its own filesystem). Unlike Wi-Fi discovery,
/// this works over the internet — the two machines don't need to be on the
/// same network, only both signed into the same iCloud account.
///
/// Drive file transport. The user explicitly requested this as a cross-device
/// fallback on 2026-11-15. The Mac producer still needs to publish a fresh
/// snapshot before timer parity can be claimed.
///
/// Shared folder: `<iCloud Drive root>/PomodoroSync/`
///   - `state_windows.json` — written by this app, read by Mac.
///   - `state_mac.json` — written by the Mac app, read by this app.
///   - `commands/*.json` — either side drops a file named
///     `cmd_<epochMs>_<uuid>.json` addressed via a `"target"` field
///     (`"windows"` or `"mac"`); the target polls, executes, then deletes
///     the file it consumed. Same snapshot shape as [MacSyncService.buildSnapshot]
///     (including the `windowsTagData` additive field), so a Mac
///     implementation can reuse its existing merge logic almost verbatim.
///
/// Only two remote command types are understood right now, matching what
/// [TimerEngineRef] can actually drive: `startFocus` and `stopToIdle`.
///
/// iCloud Drive is often simply not present on a Windows machine (Apple's
/// Windows client isn't installed, isn't signed in, or uses a localized/
/// nonstandard folder name) — since the whole point of this channel is
/// "sync without needing the same Wi-Fi," a hard requirement on iCloud
/// specifically would defeat that. So detection here checks iCloud Drive,
/// OneDrive, Google Drive, and Dropbox (in that order), plus lets the user
/// point at literally any folder via [setManualFolder] — any of them works
/// equally well as the shared drop point, since all this needs is a folder
/// that both machines can read/write and that syncs on its own.
class CloudCandidate {
  const CloudCandidate(this.label, this.root);
  final String label;
  final String root;
}

class IcloudSyncService {
  IcloudSyncService._();
  static final IcloudSyncService instance = IcloudSyncService._();

  static const String kSyncFolderName = 'PomodoroSync';
  static const Duration kPollIntervalActive = Duration(seconds: 20);
  // @incident 2026-07-29 (SYNC_BLUEPRINT.md 정기 점검 — user request: "mac이나
  // 윈도우가 서로 사용중이지 않을때는 그것을 읽어서 효율적으로"): a fixed 20s poll wrote a
  // file to the cloud folder forever, even overnight with neither machine's
  // timer running — pure cloud-provider API/battery cost for zero benefit.
  // Backs off to this much longer interval once BOTH sides have been idle
  // for [kIdleCyclesBeforeBackoff] consecutive cycles; see [_nextPollDelay].
  static const Duration kPollIntervalIdle = Duration(minutes: 2);
  static const int kIdleCyclesBeforeBackoff =
      3; // ~1 minute of confirmed both-idle before backing off
  static const Duration kPollInterval =
      kPollIntervalActive; // kept for external references

  static const Duration kPushDebounce = Duration(milliseconds: 700);

  final SettingsService _settings = SettingsService.instance;
  Timer? _pollTimer;
  Timer? _pushDebounceTimer;
  TimerEngineRef? _timerEngineRef;
  ProviderContainer? _container;
  bool _syncInFlight = false;
  // Fingerprint (mode/running/times/settings/tag-data, excluding volatile
  // timestamp-only fields like generatedAt) of the last snapshot actually
  // written to the cloud folder — lets [_push] skip the write+cloud-sync
  // round trip entirely when nothing meaningful changed since last time.
  String? _lastPushedFingerprint;
  // Best-known idle/active status of the OTHER device, updated every time
  // [_pull] reads a real (non-echo) remote state file. Starts true (no
  // reason to poll fast before we've ever seen a remote at all).
  bool _lastKnownRemoteIdle = true;
  int _consecutiveBothIdleCycles = 0;

  bool get isSyncInFlight => _syncInFlight;

  /// Every cloud-provider folder actually found on this machine, in
  /// priority order — feeds the 설정 tab's picker so the user sees exactly
  /// what's available instead of a single silent guess. Each entry's
  /// [CloudCandidate.root] is a root the corresponding client already syncs
  /// (e.g. the OneDrive folder itself); `PomodoroSync` is created inside it.
  Future<List<CloudCandidate>> detectCandidates() async {
    final String home = Platform.environment['USERPROFILE'] ?? '';
    final List<CloudCandidate> found = <CloudCandidate>[];

    Future<void> tryAdd(String label, String? root) async {
      if (root == null || root.isEmpty) return;
      if (await Directory(root).exists())
        found.add(CloudCandidate(label, root));
    }

    if (home.isNotEmpty) {
      // iCloud for Windows — modern installs use "iCloudDrive"; older ones
      // sometimes used the spaced name.
      await tryAdd('iCloud Drive', p.join(home, 'iCloudDrive'));
      await tryAdd('iCloud Drive', p.join(home, 'iCloud Drive'));
      // OneDrive: Windows itself sets the OneDrive env var when installed
      // (more reliable than guessing the folder name, which can be
      // localized), falling back to the plain default path.
      await tryAdd('OneDrive', Platform.environment['OneDriveConsumer']);
      await tryAdd('OneDrive', Platform.environment['OneDriveCommercial']);
      await tryAdd('OneDrive', Platform.environment['OneDrive']);
      await tryAdd('OneDrive', p.join(home, 'OneDrive'));
      // Google Drive desktop client, mounted under the user's profile.
      await tryAdd('Google Drive', p.join(home, 'Google Drive'));
      await tryAdd('Google Drive', p.join(home, 'GoogleDrive'));
      // Dropbox.
      await tryAdd('Dropbox', p.join(home, 'Dropbox'));
    }

    // Google Drive for Desktop can also mount as its own drive letter
    // (e.g. G:\), showing "My Drive" (or a Korean install's "내 드라이브")
    // at its root — scan D:-Z: (skip C: except via the profile check
    // above, since that's virtually never itself a Drive mount).
    for (int code = 'D'.codeUnitAt(0); code <= 'Z'.codeUnitAt(0); code++) {
      final String drive = '${String.fromCharCode(code)}:\\';
      if (!await Directory(drive).exists()) continue;
      await tryAdd('Google Drive ($drive)', p.join(drive, 'My Drive'));
      await tryAdd('Google Drive ($drive)', p.join(drive, '내 드라이브'));
    }

    return found;
  }

  /// Resolves the active sync folder: an explicit user override wins,
  /// otherwise the first auto-detected candidate. Creates `PomodoroSync`
  /// inside it if missing. Returns null only if there's no override AND
  /// nothing was auto-detected — meaning the user needs to either install
  /// one of the supported cloud clients or pick a folder manually via
  /// [setManualFolder] (e.g. a folder inside a sync tool this app doesn't
  /// know to look for by name).
  Future<Directory?> resolveSyncFolder() async {
    final String root = await resolveDriveRootPath() ?? '';
    if (root.isEmpty) return null;
    return _ensureSubfolder(root);
  }

  /// Same resolution as [resolveSyncFolder] (override, else first detected
  /// candidate) but returns the raw shared-drive root — the parent that
  /// `PomodoroSync/`, `LaunchPadSync/`, etc. all live inside as siblings —
  /// instead of this app's own `PomodoroSync` subfolder. Used by
  /// [DriveAppRegistryService], which needs a location every app on the
  /// same drive can share, not one namespaced to Pomodoro alone.
  Future<String?> resolveDriveRootPath() async {
    final String override =
        await _settings.getString(SettingsService.kIcloudSyncFolderOverride) ??
        '';
    if (override.isNotEmpty) return override;
    final List<CloudCandidate> candidates = await detectCandidates();
    if (candidates.isEmpty) return null;
    // The user specified Google Drive as the Mac handoff transport. Prefer
    // that detected root over unrelated installed cloud clients, while still
    // respecting an explicit folder override above.
    final CloudCandidate? googleDrive = candidates
        .where((candidate) => candidate.label.startsWith('Google Drive'))
        .firstOrNull;
    if (googleDrive != null) return googleDrive.root;
    return candidates.first.root;
  }

  // @incident 2026-07-31 ("PathNotFoundException: Creation failed, path =
  // 'G:\'" repeating every sync cycle): a drive-letter cloud mount (Google
  // Drive for Desktop's G:\) can disappear mid-session (unmounted, the
  // client crashed, the drive letter got reassigned) without this app ever
  // noticing — `Directory(root).exists()` in [detectCandidates] was true
  // when last checked, but `dir.create()` here can still throw if the
  // drive vanished in between. This call site had NO try/catch at all, so
  // the exception went all the way up to the app's top-level uncaught-error
  // handler every single poll cycle (20s) — spamming logs and (harmlessly
  // but pointlessly) re-triggering that handler's keyboard-block failsafe
  // cleanup each time. A missing cloud folder should mean "sync unavailable
  // this cycle," exactly like [resolveSyncFolder] returning null for "no
  // candidate found" — not an uncaught exception.
  // @incident 2026-08-03 ("컴터 켜고 5분간 동기화 안 됨"): the July 31 fix above
  // stopped this from crashing, but a drive-letter mount (Google Drive for
  // Desktop's G:\) can easily take a couple minutes to come up after boot —
  // during that whole window this logged the identical WARN every single
  // 20s poll. Not incorrect (sync genuinely is unavailable until the drive
  // mounts — the Wi-Fi/API channel is what actually kept sync alive during
  // that window), but pure noise once the first occurrence has been logged.
  // Log only on a state TRANSITION (newly unavailable, or just recovered).
  bool? _lastSubfolderAvailable;

  Future<Directory?> _ensureSubfolder(String root) async {
    try {
      final Directory dir = Directory(p.join(root, kSyncFolderName));
      if (!await dir.exists()) await dir.create(recursive: true);
      if (_lastSubfolderAvailable == false) {
        AppLogger.instance.info(
          'icloud_sync: sync folder available again ($root)',
        );
      }
      _lastSubfolderAvailable = true;
      return dir;
    } catch (e) {
      if (_lastSubfolderAvailable != false) {
        AppLogger.instance.warn(
          'icloud_sync: sync folder unavailable ($root): $e',
        );
      }
      _lastSubfolderAvailable = false;
      return null;
    }
  }

  /// User explicitly picked a folder (via a native directory dialog, since
  /// auto-detection can't cover every possible sync client or install
  /// location) — persists it as the override so [resolveSyncFolder] always
  /// uses it from now on, bypassing auto-detection entirely. Pass null/empty
  /// to clear the override and go back to auto-detecting.
  Future<void> setManualFolder(String? root) async {
    await _settings.setString(
      SettingsService.kIcloudSyncFolderOverride,
      root ?? '',
    );
  }

  Future<String?> get manualFolderOverride async {
    final String v =
        await _settings.getString(SettingsService.kIcloudSyncFolderOverride) ??
        '';
    return v.isEmpty ? null : v;
  }

  /// Whether a sync folder is resolvable right now (auto-detected or
  /// overridden) — drives the 설정 tab's "감지됨"/실패 status.
  Future<bool> isAvailable() async => (await resolveSyncFolder()) != null;

  /// Re-enabled by the user's explicit Drive-sync request on 2026-11-15.
  /// A persisted opt-out still wins in [syncOnce].
  bool fileChannelEnabled = true;

  void start(TimerEngineRef ref, ProviderContainer container) {
    _timerEngineRef = ref;
    _container = container;
    _consecutiveBothIdleCycles = 0;
    if (!fileChannelEnabled) {
      AppLogger.instance.info(
        'icloud_sync: file channel disabled — cloud account is the sync transport',
      );
      return;
    }
    _scheduleNextPoll(Duration.zero);
  }

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = null;
  }

  /// Self-rescheduling (not `Timer.periodic`) so the interval can adapt
  /// every cycle based on [_nextPollDelay] — speeds back up to
  /// [kPollIntervalActive] the moment either side becomes active again,
  /// without waiting for a slow backed-off tick to notice.
  void _scheduleNextPoll(Duration delay) {
    _pollTimer?.cancel();
    _pollTimer = Timer(delay, () async {
      await syncOnce();
      unawaited(pullConnectionInfoOnce());
      _scheduleNextPoll(_nextPollDelay());
    });
  }

  Duration _nextPollDelay() {
    // "컴터 시작시에 더 민감해야 되는거 아니냐" (2026-08-04) — a drive-letter cloud
    // mount (Google Drive/iCloud for Windows) can take a couple minutes to
    // come up after boot (@incident 2026-08-03's doc on _ensureSubfolder).
    // While it's unavailable we genuinely don't know whether there's
    // something to sync — that's not the same as "both sides confirmed
    // idle," so never let this state count toward the idle backoff. Once
    // the drive reappears, this keeps polling at the fast interval instead
    // of being stuck checking only every 2 minutes for a mount that could
    // come back at any moment.
    if (_lastSubfolderAvailable == false) {
      _consecutiveBothIdleCycles = 0;
      return kPollIntervalActive;
    }
    final bool localIdle =
        (_timerEngineRef?.currentPhase() ?? TimerPhase.idle) == TimerPhase.idle;
    if (localIdle && _lastKnownRemoteIdle) {
      _consecutiveBothIdleCycles++;
    } else {
      _consecutiveBothIdleCycles = 0;
    }
    return _consecutiveBothIdleCycles >= kIdleCyclesBeforeBackoff
        ? kPollIntervalIdle
        : kPollIntervalActive;
  }

  /// Debounced trigger for "local state changed" — mirrors
  /// [MacSyncService.schedulePush]'s coalescing so rapid local changes
  /// don't hammer the iCloud-synced folder with one write each.
  void schedulePush() {
    if (!fileChannelEnabled)
      return; // retired transport — see [fileChannelEnabled]
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = Timer(kPushDebounce, () => unawaited(syncOnce()));
  }

  /// One push + pull + command-drain cycle. Safe to call directly (e.g.
  /// right after the user enables the feature in 설정) rather than waiting
  /// for the next poll tick.
  Future<void> syncOnce() async {
    if (!fileChannelEnabled) return;
    if (!await _settings.getBool(SettingsService.kIcloudSyncEnabled, true))
      return;
    final TimerEngineRef? ref = _timerEngineRef;
    if (ref == null) return;
    final Directory? folder = await resolveSyncFolder();
    if (folder == null) return;

    _syncInFlight = true;
    try {
      await _push(folder, ref);
      await _pull(folder, ref);
      await _drainCommands(folder, ref);
    } catch (e) {
      AppLogger.instance.warn('icloud_sync: cycle failed: $e');
    } finally {
      _syncInFlight = false;
    }
  }

  /// Excludes every purely-volatile, changes-every-call field
  /// (`generatedAt`/`localTimeLabel`/`timer.updatedAt`, all just "what time
  /// is it right now") so two snapshots that differ ONLY in current
  /// timestamp fingerprint as equal — that's the whole point: skip writing
  /// when nothing a receiver would actually care about has changed.
  String _fingerprint(Map<String, Object?> snapshot) {
    return buildIcloudSnapshotFingerprintForSync(snapshot);
  }

  Future<void> _push(Directory folder, TimerEngineRef ref) async {
    final Map<String, Object?> snapshot = await MacSyncService.instance
        .buildSnapshot(ref);
    final String fingerprint = _fingerprint(snapshot);
    if (fingerprint == _lastPushedFingerprint) {
      return; // nothing a receiver would care about changed — skip the cloud-folder write entirely
    }
    final File out = File(p.join(folder.path, 'state_windows.json'));
    // Write to a temp file then rename — avoids the Mac side (or iCloud's
    // own upload watcher) ever reading a half-written file mid-write.
    final File tmp = File('${out.path}.tmp');
    await tmp.writeAsString(jsonEncode(snapshot));
    // @incident 2026-07-28 ("Access is denied" on rename): a cloud sync
    // client (iCloud for Windows uses the Cloud Files API) can transiently
    // hold the destination file while it's mid-upload/mid-hydration —
    // rename() then fails with a PathAccessException that has nothing to
    // do with real permissions and clears itself within a second or two.
    // A few short retries covers this without adding real latency to the
    // common (no contention) case.
    Object? lastError;
    for (int attempt = 0; attempt < 4; attempt++) {
      try {
        await tmp.rename(out.path);
        _lastPushedFingerprint = fingerprint;
        final Object? timerField = snapshot['timer'];
        if (timerField is Map) {
          SyncChannelDriftLogger.instance.recordPush(
            channel: 'file',
            mode: '${timerField['mode']}',
            running: timerField['running'] == true,
          );
        }
        return;
      } catch (e) {
        lastError = e;
        await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
    AppLogger.instance.warn(
      'icloud_sync: rename to state_windows.json failed after retries: $lastError',
    );
    // Best-effort fallback: a plain overwrite-write can succeed even when
    // the atomic rename can't (some cloud providers lock the rename op
    // specifically but allow a direct write) — try once before giving up,
    // then clean up the leftover .tmp file either way.
    try {
      await out.writeAsString(jsonEncode(snapshot));
      _lastPushedFingerprint = fingerprint;
    } catch (e) {
      AppLogger.instance.warn(
        'icloud_sync: fallback direct write also failed: $e',
      );
    } finally {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {
          /* best-effort */
        }
      }
    }
  }

  /// @incident 2026-07-28 (deep-dive on "왜 mac이랑 동기화가 안돼"): this used to
  /// hardcode `state_mac.json` as the only file it would ever read. The
  /// actual file present in this user's real, live-syncing iCloud Drive
  /// folder is `state_ios.json` (deviceName "iPhone") — a real Shortcuts-
  /// based iOS client, not a Mac app, was already writing valid state the
  /// whole time and this code never looked at it. Now scans for ANY
  /// `state_*.json` other than our own `state_windows.json` and picks the
  /// most recently modified one, so it works regardless of what the other
  /// device calls itself (mac/ios/iphone/whatever a future client uses).
  Future<File?> _findRemoteStateFile(Directory folder) async {
    File? best;
    DateTime? bestModified;
    await for (final FileSystemEntity entity in folder.list()) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.startsWith('state_') || !name.endsWith('.json')) continue;
      // Excludes not just our own canonical file but also iCloud's own
      // conflict-duplicate copies of it ("state_windows 2.json",
      // "state_windows(1).json", etc., created when a write races the
      // cloud provider's own sync cycle) — those would otherwise get
      // treated as if they were a genuine other device's file.
      if (name.startsWith('state_windows')) continue;
      final DateTime modified = (await entity.stat()).modified;
      if (bestModified == null || modified.isAfter(bestModified)) {
        best = entity;
        bestModified = modified;
      }
    }
    return best;
  }

  Future<void> _pull(Directory folder, TimerEngineRef ref) async {
    final File? remoteFile = await _findRemoteStateFile(folder);
    if (remoteFile == null) {
      _lastKnownRemoteIdle =
          true; // no other device's file present at all — nothing to poll fast for
      return;
    }

    Map<String, Object?> remote;
    try {
      remote =
          jsonDecode(await remoteFile.readAsString()) as Map<String, Object?>;
    } catch (e) {
      AppLogger.instance.warn(
        'icloud_sync: ${p.basename(remoteFile.path)} unreadable: $e',
      );
      return;
    }

    // @incident 2026-07-28: the real iOS state file is FLAT (mode/running/
    // updatedAt/updatedBy directly at the top level) — the exact same
    // flat-vs-nested mismatch MAC_SYNC_HANDOFF.md already documented for
    // the Mac app's /state endpoint (see normalizeState there). This used
    // to only look under a nested `timer` key, which doesn't exist in the
    // iOS file at all — every field silently read as null/0/'', so a
    // valid, fully-populated iOS state was parsed as "nothing happened"
    // and never applied. Accept either shape: nested `timer` object if
    // present, otherwise treat the root object itself as the flat timer
    // fields.
    final Map<String, Object?> timer =
        (remote['timer'] as Map<String, Object?>?) ?? remote;
    final int remoteUpdatedAt =
        (timer['updatedAt'] as num?)?.toInt() ??
        (remote['timerUpdatedAt'] as num?)?.toInt() ??
        (remote['updatedAt'] as num?)?.toInt() ??
        (remote['generatedAt'] as num?)?.toInt() ??
        0;
    final String remoteUpdatedBy =
        (timer['updatedBy'] as String?) ??
        (remote['timerUpdatedBy'] as String?) ??
        (remote['updatedBy'] as String?) ??
        (timer['deviceId'] as String?) ??
        (remote['deviceId'] as String?) ??
        '';
    final String myDeviceId = await MacSyncService.instance.deviceId;
    final int nowMs = WorldClockService.instance.now().millisecondsSinceEpoch;
    final int? startsAtMs = (timer['startsAt'] as num?)?.toInt();
    final int? endsAtMs = (timer['endsAt'] as num?)?.toInt();
    final bool liveSession = MacSyncService.isLiveRunningRemoteSession(
      running: timer['running'] == true,
      startsAtMs: startsAtMs,
      endsAtMs: endsAtMs,
      nowMs: nowMs,
    );
    final int? generatedAt =
        generatedAtForTimeHealth(remote) ?? generatedAtForTimeHealth(timer);
    final int freshnessTimestamp = <int>[
      if (remoteUpdatedAt > 0) remoteUpdatedAt,
      if (generatedAt != null && generatedAt > 0) generatedAt,
      (remote['settingsUpdatedAt'] as num?)?.toInt() ?? 0,
    ].where((value) => value > 0).fold<int>(0, (a, b) => a > b ? a : b);
    if (!liveSession &&
        (freshnessTimestamp == 0 ||
            (nowMs - freshnessTimestamp).abs() >
                MacSyncService.kMaxRemoteStalenessForMirror.inMilliseconds)) {
      AppLogger.instance.warn(
        'icloud_sync: ignoring stale shared snapshot '
        '(${p.basename(remoteFile.path)}, updatedAt=$freshnessTimestamp)',
      );
      _lastKnownRemoteIdle = true;
      return;
    }

    // Feeds the adaptive poll backoff (see [_nextPollDelay]) — only from a
    // genuine OTHER device's file, never our own echoed-back state.
    if (remoteUpdatedBy != myDeviceId) {
      final String remoteMode = (timer['mode'] as String?) ?? 'idle';
      final bool remoteRunning = timer['running'] == true;
      _lastKnownRemoteIdle = remoteMode == 'idle' || !remoteRunning;
    }

    // Same "sync_delay:" tag as MacSyncService's Wi-Fi channel — a large,
    // roughly-constant deltaMs across both channels points at clock skew
    // between the two machines rather than network/queue lag; see
    // SYNC_BLUEPRINT.md and scripts/diagnose_sync.ps1.
    if (remoteUpdatedAt > 0) {
      final int deltaMs =
          WorldClockService.instance.now().millisecondsSinceEpoch -
          remoteUpdatedAt;
      AppLogger.instance.info(
        'sync_delay: icloud_sync/${p.basename(remoteFile.path)} remoteUpdatedAt=$remoteUpdatedAt deltaMs=$deltaMs',
      );
      final int? remoteGeneratedAt =
          generatedAtForTimeHealth(remote) ?? generatedAtForTimeHealth(timer);
      if (remoteGeneratedAt != null) {
        _container
            ?.read(timeSyncHealthProvider.notifier)
            .recordCheck(
              source: 'icloud',
              remoteGeneratedAtMs: remoteGeneratedAt,
              remoteTzOffsetMinutes: (remote['tzOffsetMinutes'] as num?)
                  ?.toInt(),
              remoteLocalTimeLabel: remote['localTimeLabel'] as String?,
            );
      }
    }

    if (remoteUpdatedBy == myDeviceId) return;

    MacSyncService.instance.recordPeerPresence(remote, myDeviceId);

    await MacSyncService.instance.applyRemoteSharedSettings(remote);
    await _applyRemoteNoLockSchedule(remote);
    await MacSyncService.instance.applyRemoteScheduleSets(remote);
    await MacSyncService.instance.applyRemoteStrictLock(remote);
    await MacSyncService.instance.applyRemoteLockSchedule(remote);
    // `timer` here is already unwrapped to the nested/flat-normalized map
    // above (see the `remote['timer'] ?? remote` line) — completedFocusCount
    // lives inside it, unlike the Wi-Fi channel's already-flat /state shape.
    await MacSyncService.instance.applyRemoteCompletedFocusCount(timer);

    // Shared cross-channel gate (see [MacSyncService.claimRemoteUpdate]'s
    // doc) — replaces this channel's own private
    // kIcloudSyncLastAppliedRemoteUpdatedAt tracking. Before this fix, the
    // Wi-Fi channel and this file channel each independently decided "is
    // this remote update newer than what I've applied," so the SAME Mac
    // event delivered ~12s apart through both transports triggered two
    // separate mirrored break sessions (@incident 2026-08-12). Now both
    // channels check-and-set one key, atomically serialized through
    // MacSyncService's applyRemoteMode queue.
    final bool claimed = await MacSyncService.instance.claimRemoteUpdate(
      remoteUpdatedAt,
      source: 'icloud_sync',
    );
    if (!claimed) return;

    AppLogger.instance.info(
      'icloud_sync: remote state changed via iCloud (${p.basename(remoteFile.path)}, mode=${timer['mode']}, '
      'running=${timer['running']}, by=$remoteUpdatedBy, deviceName=${timer['deviceName']})',
    );

    // Reuses the exact same mirroring decision as the Wi-Fi channel — see
    // MacSyncService.applyRemoteMode's doc (SYNC_BLUEPRINT.md §8) for why
    // break mirroring interrupts an active local session while focus
    // mirroring stays idle-only. Gated behind the same kSyncMirrorRemoteEnabled
    // switch as the Wi-Fi channel, since both ultimately drive the same
    // TimerEngineRef.
    final bool mirror = await _settings.getBool(
      SettingsService.kSyncMirrorRemoteEnabled,
      true,
    );
    if (mirror) {
      // @incident 2026-08-03: same staleness gate as MacSyncService's Wi-Fi
      // channel — `remoteUpdatedAt <= lastApplied` only rejects repeats, not
      // absolute age, so a stale multi-day-old `state_mac.json` (e.g. Mac
      // hasn't touched this file since before this device was last off) can
      // still read as "newer than lastApplied" and force a real session
      // start on stale data. See MacSyncService._handleRemoteState's doc.
      final int deltaMs = remoteUpdatedAt > 0
          ? WorldClockService.instance.now().millisecondsSinceEpoch -
                remoteUpdatedAt
          : 0;
      // 2026-08-31 인시던트: 나이만 보면 "돌고 있는 세션"과 "재생된 옛 데이터"를
      // 구분할 수 없다 — 상세 배경은 MacSyncService.isLiveRunningRemoteSession 참고.
      final bool liveSession = MacSyncService.isLiveRunningRemoteSession(
        running: timer['running'] == true,
        startsAtMs: (timer['startsAt'] as num?)?.toInt(),
        endsAtMs: (timer['endsAt'] as num?)?.toInt(),
        nowMs: WorldClockService.instance.now().millisecondsSinceEpoch,
      );
      if (deltaMs.abs() >
              MacSyncService.kMaxRemoteStalenessForMirror.inMilliseconds &&
          !liveSession) {
        AppLogger.instance.warn(
          'icloud_sync: remote state is ${(deltaMs.abs() / 60000).toStringAsFixed(1)}min stale '
          '(updatedAt=$remoteUpdatedAt) — skipping mirror to avoid acting on replayed/skewed data',
        );
      } else {
        final String mode = (timer['mode'] as String?) ?? 'idle';
        final bool running = timer['running'] == true;
        final int? startedAtMs = (timer['startsAt'] as num?)?.toInt();
        await MacSyncService.instance.applyRemoteMode(
          mode: mode,
          running: running,
          startedAtMs: startedAtMs,
          // Same session-length adoption as the Wi-Fi channel — see
          // MacSyncService.remoteSessionDurationSec (@incident 2026-08-27).
          remoteDurationSec: MacSyncService.remoteSessionDurationSec(
            startedAtMs,
            (timer['endsAt'] as num?)?.toInt(),
          ),
          remoteStopReason: timer['stopReason'] as String?,
          remotePauseReason: timer['pauseReason'] as String?,
          ref: ref,
          source: 'icloud_sync',
        );
      }
    }
  }

  /// Bootstraps the Wi-Fi/API channel's connection details (see
  /// [SettingsService.kSyncApiBaseUrl]/[SettingsService.kSyncApiToken])
  /// from `connection_mac.json` in the shared cloud folder, so the user
  /// never has to manually type the Mac's IP or paste its token — Mac
  /// writes this file (see MAC_SYNC_HANDOFF.md §8), the cloud provider
  /// (iCloud/OneDrive/etc.) syncs it to this machine like any other file,
  /// and Windows just reads it.
  ///
  /// Deliberately independent of [SettingsService.kIcloudSyncEnabled]: this
  /// is only exchanging an endpoint address + a token, not mirroring timer
  /// state or driving the local session, so it's safe to run unconditionally
  /// as long as some cloud folder is detected at all.
  Future<void> pullConnectionInfoOnce() async {
    final Directory? folder = await resolveSyncFolder();
    if (folder == null) return;
    final File f = File(p.join(folder.path, 'connection_mac.json'));
    if (!await f.exists()) return;

    Map<String, Object?> info;
    try {
      info = jsonDecode(await f.readAsString()) as Map<String, Object?>;
    } catch (e) {
      AppLogger.instance.warn(
        'icloud_sync: connection_mac.json unreadable: $e',
      );
      return;
    }

    final String? apiBaseUrl = info['apiBaseUrl'] as String?;
    if (apiBaseUrl != null && apiBaseUrl.isNotEmpty) {
      final String current =
          await _settings.getString(SettingsService.kSyncApiBaseUrl) ?? '';
      if (current != apiBaseUrl) {
        await _settings.setString(SettingsService.kSyncApiBaseUrl, apiBaseUrl);
        AppLogger.instance.info(
          'icloud_sync: auto-applied Mac apiBaseUrl from cloud folder ($apiBaseUrl)',
        );
      }
    }

    final String? apiToken = info['apiToken'] as String?;
    if (apiToken != null) {
      final String current =
          await _settings.getString(SettingsService.kSyncApiToken) ?? '';
      if (current != apiToken) {
        await _settings.setString(SettingsService.kSyncApiToken, apiToken);
        AppLogger.instance.info(
          'icloud_sync: auto-applied Mac API token from cloud folder',
        );
      }
    }
  }

  Future<void> _applyRemoteNoLockSchedule(Map<String, Object?> remote) async {
    final Map<String, Object?>? settings =
        remote['settings'] as Map<String, Object?>?;
    final Map<String, Object?>? noLock =
        settings?['noLockSchedule'] as Map<String, Object?>?;
    if (noLock == null) return;

    final int remoteUpdatedAt = (noLock['updatedAt'] as num?)?.toInt() ?? 0;
    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kNoLockScheduleUpdatedAt,
      0,
    );
    if (remoteUpdatedAt <= localUpdatedAt) return;

    final Object? rawSlots = noLock['slots'];
    if (rawSlots is! List) {
      AppLogger.instance.warn(
        'icloud_sync: noLockSchedule slots missing or invalid',
      );
      return;
    }

    final List<NoLockSlot> slots = <NoLockSlot>[];
    for (final Object? raw in rawSlots) {
      final NoLockSlot? slot = NoLockSlot.fromJson(raw);
      if (slot != null) slots.add(slot);
    }

    final ProviderContainer? container = _container;
    if (container == null) {
      AppLogger.instance.warn(
        'icloud_sync: no provider container available for no-lock schedule sync',
      );
      return;
    }

    await container
        .read(noLockScheduleProvider.notifier)
        .applyFromSync(slots, updatedAtMs: remoteUpdatedAt);
    AppLogger.instance.info(
      'icloud_sync: applied remote no-lock schedule (${slots.length} slots, updatedAt=$remoteUpdatedAt)',
    );
  }

  /// Reads every `commands/cmd_*.json` file addressed to "windows",
  /// executes recognized ones via [ref], then deletes the file so it's
  /// consumed exactly once.
  Future<void> _drainCommands(Directory folder, TimerEngineRef ref) async {
    final Directory cmdDir = Directory(p.join(folder.path, 'commands'));
    if (!await cmdDir.exists()) return;

    final bool mirrorEnabled = await _settings.getBool(
      SettingsService.kSyncMirrorRemoteEnabled,
      false,
    );

    await for (final FileSystemEntity entity in cmdDir.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      Map<String, Object?> cmd;
      try {
        cmd = jsonDecode(await entity.readAsString()) as Map<String, Object?>;
      } catch (e) {
        AppLogger.instance.warn(
          'icloud_sync: bad command file ${entity.path}: $e',
        );
        await entity.delete();
        continue;
      }
      if (cmd['target'] != 'windows') continue;

      final String type = (cmd['type'] as String?) ?? '';
      AppLogger.instance.info(
        'icloud_sync: received command "$type" (mirroring ${mirrorEnabled ? "on" : "off"})',
      );
      if (mirrorEnabled) {
        await _executeCommand(type, ref);
      }
      await entity.delete();
    }
  }

  Future<void> _executeCommand(String type, TimerEngineRef ref) async {
    switch (type) {
      case 'startFocus':
        if (ref.currentPhase() == TimerPhase.idle) await ref.startFocus();
        break;
      case 'stopToIdle':
        if (ref.currentPhase() != TimerPhase.idle) {
          await ref.stopToIdle(
            suppressAutoStart: true,
            recordAsManualStop: false,
          );
        } else {
          ref.suppressAutoStartUntilExplicitStart();
        }
        break;
      default:
        AppLogger.instance.warn(
          'icloud_sync: unknown command type "$type" — ignored',
        );
    }
  }

  /// Sends a command to the Mac app the same way it would send one to us —
  /// drops `commands/cmd_<ts>_<uuid>.json` targeted `"mac"`. Not driven by
  /// any UI yet (the current ask was "receive" commands), but symmetric and
  /// ready for a future "이 명령 Mac으로 보내기" button.
  Future<bool> sendCommandToMac(String type) async {
    final Directory? folder = await resolveSyncFolder();
    if (folder == null) return false;
    final Directory cmdDir = Directory(p.join(folder.path, 'commands'));
    if (!await cmdDir.exists()) await cmdDir.create(recursive: true);
    final String id = _uuid.v4();
    final File f = File(
      p.join(
        cmdDir.path,
        'cmd_${DateTime.now().millisecondsSinceEpoch}_$id.json',
      ),
    );
    await f.writeAsString(
      jsonEncode(<String, Object?>{
        'target': 'mac',
        'type': type,
        'issuedAt': DateTime.now().millisecondsSinceEpoch,
        'id': id,
      }),
    );
    return true;
  }
}
