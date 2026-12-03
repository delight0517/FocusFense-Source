import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:package_info_plus/package_info_plus.dart';
import 'package:uuid/uuid.dart';

import 'app_logger.dart';
import 'bluecloud_class_schedule.dart';
import 'cloud_timer_source_policy.dart';
import 'class_lock_preparation_service.dart';
import 'cloud_request_backoff.dart';
import 'cloud_heartbeat_policy.dart';
import 'account_state_cas.dart';
import 'cloud_push_request_latch.dart';
import 'revision_conflict_backoff.dart';
import 'google_sign_in_desktop_service.dart';
import 'activity_focus_starter.dart';
import 'human_input_presence_service.dart';
import 'mac_sync_service.dart';
import 'pomodoro_schedule_sync_service.dart';
import 'session_repository.dart';
import 'settings_service.dart';
import 'shared_presence_policy.dart';
import 'timer_engine.dart';
import 'timer_logical_clock.dart';
import 'world_clock_service.dart';
import '../developer_hot_reload_profile.dart';

class BlueCloudDiagnosticStage {
  const BlueCloudDiagnosticStage({
    required this.label,
    required this.value,
    required this.ok,
  });

  final String label;
  final String value;
  final bool ok;
}

class BlueCloudDiagnosticReport {
  const BlueCloudDiagnosticReport({
    required this.checkedAt,
    required this.verdict,
    required this.stages,
  });

  final DateTime checkedAt;
  final String verdict;
  final List<BlueCloudDiagnosticStage> stages;

  bool get ok => stages.every((BlueCloudDiagnosticStage stage) => stage.ok);
}

class BlueCloudSyncIncident {
  const BlueCloudSyncIncident({
    required this.detectedAt,
    required this.revision,
    required this.summary,
    required this.cause,
    required this.differences,
  });

  final DateTime detectedAt;
  final int revision;
  final String summary;
  final String cause;
  final List<String> differences;
}

class BlueCloudSyncAnalysis {
  const BlueCloudSyncAnalysis(this.differences, this.cause);

  final List<String> differences;
  final String cause;
  bool get matches => differences.isEmpty;
}

class _PullApplyOutcome {
  const _PullApplyOutcome(this.succeeded, this.retryable);

  final bool succeeded;
  final bool retryable;
}

class BlueCloudSyncAnalyzer {
  /// A live peer focus session is intentionally not mirrored while neither
  /// device has recent verified input. That policy leaves this device idle;
  /// reporting it as a failed convergence is misleading and repeats on every
  /// pull even though the timer decision is working as designed.
  static bool focusStartWithheldByPresence({
    required Map<String, Object?> peer,
    required Map<String, Object?> local,
    required int localInputIdleMs,
    required int? peerInputIdleMs,
    required int thresholdMs,
  }) {
    final String peerMode = _mode(peer['mode']);
    final String localMode = _mode(local['mode']);
    if (peerMode != 'focus' ||
        peer['running'] != true ||
        localMode != 'idle' ||
        local['running'] != false) {
      return false;
    }
    return !SharedPresencePolicy.anyDeviceActive(
      localIdleMs: localInputIdleMs,
      peerIdleMs: peerInputIdleMs,
      thresholdMs: thresholdMs,
    );
  }

  static BlueCloudSyncAnalysis analyze(
    Map<String, Object?> peer,
    Map<String, Object?> local,
  ) {
    final List<String> differences = <String>[];
    final String peerMode = _mode(peer['mode']);
    final String localMode = _mode(local['mode']);
    if (peerMode != localMode) differences.add('mode:$peerMode->$localMode');
    if (peer['running'] != local['running']) {
      differences.add('running:${peer['running']}->${local['running']}');
    }
    _compareTime(differences, 'startsAt', peer, local, 2000);
    _compareTime(differences, 'endsAt', peer, local, 5000);

    String cause = 'íƒ€ì´ë¨¸ ìƒíƒœ ì¼ì¹˜';
    final Object? peerStart = peer['startsAt'];
    final Object? localStart = local['startsAt'];
    if (peerMode == localMode &&
        peerStart is num &&
        localStart is num &&
        (peerStart - localStart).abs() <= 2000 &&
        differences.any((String item) => item.startsWith('endsAt:'))) {
      cause =
          'ê°™ì€ ì„¸ì…˜ì˜ startsAtì€ ê°™ê³  endsAtë§Œ ë‹¤ë¦…ë‹ˆë‹¤. pause/resume ëˆ„ì ì‹œê°„ ë°˜ì˜ ë˜ëŠ” ì¤‘ë³µ ì´ë²¤íŠ¸ ìž¬ì ìš© íŒì •ì„ í™•ì¸í•˜ì„¸ìš”.';
    } else if (differences.any((String item) => item.startsWith('mode:'))) {
      cause =
          'ì„œë²„ì™€ ë¡œì»¬ì˜ phaseê°€ ë‹¤ë¦…ë‹ˆë‹¤. ìµœì‹  snapshot ì ìš©ì´ ê±°ë¶€Â·ì¤‘ë³µ ì²˜ë¦¬ëê±°ë‚˜ ì´í›„ ë¡œì»¬ ì „ì´ê°€ ìžˆì—ˆëŠ”ì§€ í™•ì¸í•˜ì„¸ìš”.';
    } else if (differences.any((String item) => item.startsWith('startsAt:'))) {
      cause =
          'ì„¸ì…˜ ì‹œìž‘ì‹œê°ì´ ë‹¤ë¦…ë‹ˆë‹¤. ì„œë¡œ ë‹¤ë¥¸ ì„¸ì…˜ ì¶©ëŒ íŒì • ë˜ëŠ” ì˜¤ëž˜ëœ snapshot ê°€ëŠ¥ì„±ì´ ìžˆìŠµë‹ˆë‹¤.';
    } else if (differences.isNotEmpty) {
      cause =
          'pullì€ ì„±ê³µí–ˆì§€ë§Œ ìƒíƒœê°€ ìˆ˜ë ´í•˜ì§€ ì•Šì•˜ìŠµë‹ˆë‹¤. remote apply ë¡œê·¸ì™€ ì´í›„ ë¡œì»¬ timer ë³€ê²½ì„ í™•ì¸í•˜ì„¸ìš”.';
    }
    return BlueCloudSyncAnalysis(List<String>.unmodifiable(differences), cause);
  }

  static String _mode(Object? value) {
    final String mode = value as String? ?? 'unknown';
    return mode == 'longBreak' ? 'break' : mode;
  }

  static void _compareTime(
    List<String> differences,
    String field,
    Map<String, Object?> peer,
    Map<String, Object?> local,
    int toleranceMs,
  ) {
    final Object? peerValue = peer[field];
    final Object? localValue = local[field];
    if (peerValue is num &&
        localValue is num &&
        (peerValue - localValue).abs() > toleranceMs) {
      differences.add('$field:${peerValue.toInt()}->${localValue.toInt()}');
    }
  }
}

/// "ì˜¤ë¥¸ìª½ ìƒë‹¨ì— í´ë¼ìš°ë“œ ê³„ì • ë¡œê·¸ì¸ ê°€ëŠ¥í•˜ê²Œ í•´ì£¼ê³ , ê·¸ ê³„ì •ìœ¼ë¡œ ì•„ì´í°
/// ë¦¬í¬íŠ¸í—ˆë¸Œ(ReportHubApp) ë“±ê³¼ ë™ê¸°í™”" (2026-08-22 user request).
///
/// 2026-09-07: switched off the standalone `cloud-account-storage` Cloudflare
/// Worker (username+PIN, server-side field-wise merge, Workers KV) and onto
/// brainwire's blue-cloud account system instead â€” see the hub mailbox
/// request `apps/_shared/cross_queue/windows_inbox/..._switch-to-bluecloud-
/// only-sync.md`: Mac/iOS already sync through brainwire
/// (`https://brainwire-f2gf.onrender.com`) alone, under one account
/// (`cloudUserId`) with a `pomodoroCloud` namespace
/// (`server/routes/cloudAppState.js` in the brainwire repo), and Windows
/// needs to be the SAME single source, not a second independent cloud.
///
/// brainwire's `/api/cloud-state/:appId` does NOT merge fields server-side
/// (unlike the old Worker) â€” PUT replaces the whole document, guarded by an
/// optimistic-concurrency `_rev` (409 on a stale rev). So this class does the
/// merge client-side on every push: GET the latest document (which also
/// gives the current `_rev`), overlay this device's fields on top of it, PUT
/// the merged whole. Self-echo/staleness/dedup on the way IN still goes
/// through the exact same [MacSyncService.handleRemoteFlatState] pipeline
/// the old Wi-Fi/Worker channels used â€” only the transport changed.
class CloudAccountService {
  /// A compare-and-swap conflict can carry a field-wise merged snapshot whose
  /// timer phase and logical transition came from different writes. Do not let
  /// that ambiguous timer overwrite a local phase; shared settings can still be
  /// consumed independently through `ignoreTimerState`.
  static bool shouldIgnoreConflictTimerState({
    required Object? conflictState,
    required String localDeviceId,
    required int nowMs,
  }) {
    if (conflictState is! Map) return true;
    final Object? rawSnapshot = conflictState['snapshot'];
    if (rawSnapshot is! Map) return true;
    final Map<String, Object?> snapshot = rawSnapshot.cast<String, Object?>();
    final String remoteDeviceId = snapshot['deviceId'] as String? ?? '';
    if (remoteDeviceId == localDeviceId) return false;
    final Object? rawTimer = snapshot['timer'];
    if (rawTimer is! Map) return true;
    final Map timer = rawTimer;
    final remoteClock = TimerLogicalClock.fromSnapshot(snapshot);
    return !MacSyncService.isPeerTimerAuthoritativeBeforeLocalStart(
      updatedAtMs: remoteClock.updatedAtMs,
      running: timer['running'] == true,
      startsAtMs: (timer['startsAt'] as num?)?.toInt(),
      endsAtMs: (timer['endsAt'] as num?)?.toInt(),
      nowMs: nowMs,
    );
  }

  CloudAccountService._();
  static final CloudAccountService instance = CloudAccountService._();

  static const String _kAccountApiUrl = 'https://brainwire-f2gf.onrender.com';
  static const String _kSyncV2Base = '/api/pomodoro-sync';
  static const String _kCloudAppHeader = 'pomodoro';
  static const Uuid _uuid = Uuid();
  static const Duration _kPushInterval = Duration(seconds: 30);
  static const Duration _kHeartbeatInterval = Duration(minutes: 5);
  final CloudRequestBackoff _requestBackoff = CloudRequestBackoff();
  Duration get requestCooldown => _requestBackoff.remaining();

  String safeCloudErrorLabel(Object error) => error is _HttpStatusException
      ? error.locallyDeferred
            ? 'shared request cooldown active'
            : 'HTTP ${error.statusCode}'
      : error.runtimeType.toString();

  final RevisionConflictBackoff _revisionConflictBackoff =
      RevisionConflictBackoff();
  int _accountCredentialEpoch = 0;

  final SettingsService _settings = SettingsService.instance;
  final SessionRepository _repo = SessionRepository.instance;

  Future<void> _tokenPersistenceQueue = Future<void>.value();
  Future<void> _credentialTransactionQueue = Future<void>.value();
  int _accountSessionGeneration = 0;

  String? _username;
  bool get isLoggedIn => _username != null;
  bool _peerTimerStateUnresolved = false;
  bool get hasUnresolvedPeerTimerState => _peerTimerStateUnresolved;
  String? get username => _username;
  String? _cloudUserId;
  String? get cloudUserId => _cloudUserId;

  /// Short-lived credential for authenticated local expedition account linking.
  /// Callers may send it only to loopback APIs or the HTTPS expedition Worker.
  String? get expeditionLinkAccessToken {
    if (DeveloperHotReloadProfile.enabled || !isLoggedIn) return null;
    final String? token = _token?.trim();
    return token == null || token.isEmpty ? null : token;
  }

  String? lastError;
  DateTime? lastSyncedAt;
  DateTime? lastPulledAt;
  DateTime? lastHeartbeatAt;
  DateTime? _lastHeartbeatAttemptAt;
  int? _lastHeartbeatHumanInputAtMs;
  int? _lastSnapshotHumanInputAtMs;
  int _presenceAccountStartedAtMs = 0;
  bool _heartbeatInProgress = false;
  Future<void> _heartbeatRequestQueue = Future<void>.value();
  BlueCloudSyncIncident? get latestSyncIncident => _latestSyncIncident;
  BlueCloudSyncIncident? _latestSyncIncident;
  String? _pendingMismatchSignature;
  int _consecutiveMismatchCount = 0;

  /// Read-only runtime evidence for the Diagnostics tab. This deliberately
  /// does not push a timer snapshot or apply a remote snapshot: it sends only
  /// a heartbeat, then reads the current state and device diagnostics. That
  /// makes it safe to use while a timer is running and lets the UI distinguish
  /// "Windows is connected" from "Mac is actually on the same cloud account".
  Future<BlueCloudDiagnosticReport> runDiagnostic() async {
    final DateTime checkedAt = DateTime.now();
    final List<BlueCloudDiagnosticStage> stages = <BlueCloudDiagnosticStage>[];
    if (!isLoggedIn || _token == null) {
      _lastDiagnosticAt = checkedAt;
      _lastDiagnosticVerdict = 'Blue Cloud ê³„ì • ë¡œê·¸ì¸ì´ í•„ìš”í•©ë‹ˆë‹¤';
      unawaited(_persistRuntimeStatus());
      return BlueCloudDiagnosticReport(
        checkedAt: checkedAt,
        verdict: 'Blue Cloud ê³„ì • ë¡œê·¸ì¸ì´ í•„ìš”í•©ë‹ˆë‹¤',
        stages: const <BlueCloudDiagnosticStage>[
          BlueCloudDiagnosticStage(
            label: 'Blue Cloud ì¸ì¦',
            value: 'ë¡œê·¸ì¸ë˜ì§€ ì•ŠìŒ',
            ok: false,
          ),
        ],
      );
    }

    stages.add(
      BlueCloudDiagnosticStage(
        label: 'Blue Cloud ì¸ì¦',
        value: 'ë¡œê·¸ì¸ë¨ Â· ${_username ?? 'ê³„ì • í™•ì¸ë¨'}',
        ok: true,
      ),
    );

    String myDeviceId = '';
    Map<String, Object?> windowsTimer = <String, Object?>{};
    bool heartbeatOk = false;
    final diagnosticAccount = _username;
    final diagnosticGeneration = _accountSessionGeneration;
    try {
      final TimerEngineRef? ref = _ref;
      if (ref == null) {
        throw StateError('íƒ€ì´ë¨¸ ì—”ì§„ì´ ì•„ì§ ì¤€ë¹„ë˜ì§€ ì•ŠìŒ');
      }
      myDeviceId = await MacSyncService.instance.deviceId;
      final Map<String, Object?> snapshot = await MacSyncService.instance
          .buildSnapshot(ref);
      windowsTimer = _asStringMap(snapshot['timer']);
      final PackageInfo package = await PackageInfo.fromPlatform();
      await _postHeartbeat(
        <String, Object?>{
          'device': <String, Object?>{
            'deviceId': myDeviceId,
            'deviceName': Platform.environment['COMPUTERNAME'] ?? 'Windows PC',
            'platform': 'win32',
            'appVersion': package.version,
            'appBuild': package.buildNumber,
            'syncStatus': 'diagnostic',
            'lastError': '',
            'timer': snapshot['timer'],
            'computerPresence': _accountPresence(snapshot['computerPresence']),
            'clockCheck': <String, Object?>{
              'checkedAt': DateTime.now().toUtc().toIso8601String(),
              'timezone': DateTime.now().timeZoneName,
              'utcOffsetMin': DateTime.now().timeZoneOffset.inMinutes,
              'ok': true,
            },
          },
          'acknowledgedRequestIds': const <String>[],
        },
        account: diagnosticAccount,
        sessionGeneration: diagnosticGeneration,
      );
      heartbeatOk = true;
      lastHeartbeatAt = DateTime.now();
      stages.add(
        const BlueCloudDiagnosticStage(
          label: 'Windows â†’ Blue Cloud',
          value: 'heartbeat ì „ì†¡ ì„±ê³µ',
          ok: true,
        ),
      );
    } catch (e) {
      final String error = _describeError(e);
      lastError = error;
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Windows â†’ Blue Cloud',
          value: error,
          ok: false,
        ),
      );
    }

    Map<String, Object?> stateBody = <String, Object?>{};
    bool stateReadOk = false;
    try {
      stateBody = await _post('$_kSyncV2Base/state', null, method: 'GET');
      lastPulledAt = DateTime.now();
      final Map<String, Object?> state = _asStringMap(stateBody['state']);
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Blue Cloud â†’ Windows',
          value:
              'state ì¡°íšŒ ì„±ê³µ Â· revision ${(state['revision'] as num?)?.toInt() ?? 0}',
          ok: true,
        ),
      );
      stateReadOk = true;
    } catch (e) {
      final String error = _describeError(e);
      lastError = error;
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Blue Cloud â†’ Windows',
          value: error,
          ok: false,
        ),
      );
    }

    List<Map<String, Object?>> devices = <Map<String, Object?>>[];
    bool diagnosticsReadOk = false;
    try {
      final Map<String, Object?> body = await _post(
        '$_kSyncV2Base/diagnostics',
        null,
        method: 'GET',
      );
      final Object? rawDevices = body['devices'];
      if (rawDevices is List) {
        devices = rawDevices
            .whereType<Map>()
            .map((Map item) => item.cast<String, Object?>())
            .toList();
      }
      _recordPeerEvidence(body);
      diagnosticsReadOk = true;
    } catch (e) {
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'ê¸°ê¸° ì§„ë‹¨ ì¡°íšŒ',
          value: _describeError(e),
          ok: false,
        ),
      );
    }

    Map<String, Object?>? macDevice;
    for (final Map<String, Object?> device in devices) {
      final String platform = (device['platform'] as String? ?? '')
          .toLowerCase();
      final String name = (device['deviceName'] as String? ?? '').toLowerCase();
      if (isMacCloudPeer(platform: platform, name: name)) {
        final String deviceId = device['deviceId'] as String? ?? '';
        if (deviceId.isNotEmpty) {
          _knownMacDeviceIds.add(deviceId);
          _lastMacDeviceId ??= deviceId;
        }
        macDevice ??= device;
      }
    }
    _peerDevicesLoaded = true;
    final bool macOnline = macDevice?['online'] == true;
    final String macDeviceId = _lastMacDeviceId ?? '';
    final Map<String, Object?> state = _asStringMap(stateBody['state']);
    final Map<String, Object?> snapshot = _asStringMap(state['snapshot']);
    final String snapshotDeviceId = snapshot['deviceId'] as String? ?? '';
    final bool macSnapshotSeen =
        macDeviceId.isNotEmpty && snapshotDeviceId == macDeviceId;
    final Map<String, Object?> cloudTimer = _asStringMap(snapshot['timer']);
    final Map<String, Object?> macTimer = _asStringMap(macDevice?['timer']);
    final String cloudMode = (cloudTimer['mode'] as String?) ?? 'unknown';
    final String macMode = (macTimer['mode'] as String?) ?? 'unknown';
    final bool? cloudRunning = cloudTimer['running'] as bool?;
    final bool? macRunning = macTimer['running'] as bool?;
    final int revision = (state['revision'] as num?)?.toInt() ?? 0;
    final String windowsMode = (windowsTimer['mode'] as String?) ?? 'unknown';
    final bool? windowsRunning = windowsTimer['running'] as bool?;
    final BlueCloudSyncAnalysis macWindowsTimerAnalysis =
        BlueCloudSyncAnalyzer.analyze(macTimer, windowsTimer);
    final BlueCloudSyncAnalysis macCloudTimerAnalysis =
        BlueCloudSyncAnalyzer.analyze(macTimer, cloudTimer);
    final bool macCloudTimerMatches =
        macOnline && macCloudTimerAnalysis.matches;
    final bool macTimerShapeValid =
        macTimer['mode'] is String &&
        macRunning != null &&
        windowsTimer['mode'] is String &&
        windowsRunning != null &&
        (!macRunning ||
            (macTimer['startsAt'] is num && macTimer['endsAt'] is num)) &&
        (!windowsRunning ||
            (windowsTimer['startsAt'] is num && windowsTimer['endsAt'] is num));
    final bool macWindowsTimerMatches =
        macOnline && macTimerShapeValid && macWindowsTimerAnalysis.matches;
    final bool timerMatches =
        cloudMode == windowsMode &&
        cloudRunning != null &&
        windowsRunning != null &&
        cloudRunning == windowsRunning &&
        _timerEndsMatch(cloudTimer['endsAt'], windowsTimer['endsAt']);
    final int? lastPulledRevision = _lastPulledRevision;
    final Object? rawSnapshotAt =
        snapshot['generatedAt'] ?? snapshot['updatedAt'];
    final String snapshotAt;
    if (rawSnapshotAt is num) {
      final int rawEpoch = rawSnapshotAt.toInt();
      final int epochMs = rawEpoch.abs() < 100000000000
          ? rawEpoch * 1000
          : rawEpoch;
      snapshotAt = DateTime.fromMillisecondsSinceEpoch(
        epochMs,
        isUtc: true,
      ).toIso8601String();
    } else if (rawSnapshotAt is String && rawSnapshotAt.isNotEmpty) {
      snapshotAt = rawSnapshotAt;
    } else {
      snapshotAt = 'ì‹œê° ì •ë³´ ì—†ìŒ';
    }

    if (diagnosticsReadOk) {
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Mac heartbeat',
          value: macDevice == null
              ? 'ê°™ì€ ê³„ì •ì—ì„œ Mac ê¸°ê¸°ë¥¼ ì°¾ì§€ ëª»í•¨'
              : macOnline
              ? 'Mac ì—°ê²°ë¨ Â· ${macDevice['lastSeenSecondsAgo'] ?? '?'}ì´ˆ ì „'
              : 'Mac ë“±ë¡ì€ ìžˆìœ¼ë‚˜ ì˜¤í”„ë¼ì¸ Â· ${macDevice['lastSeenSecondsAgo'] ?? '?'}ì´ˆ ì „',
          ok: macOnline,
        ),
      );
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'í˜„ìž¬ ì„œë²„ ìŠ¹ìž',
          value:
              'revision $revision Â· ${snapshotDeviceId.isEmpty ? 'ìž‘ì„± ê¸°ê¸° ì •ë³´ ì—†ìŒ' : 'device $snapshotDeviceId'} Â· $snapshotAt',
          ok: snapshotDeviceId.isNotEmpty,
        ),
      );
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Mac ↔ cloud timer state',
          value: macCloudTimerMatches
              ? macSnapshotSeen
                    ? 'Mac heartbeat timer matches the current Mac-authored server snapshot'
                    : 'Mac heartbeat timer matches the current server timer; latest snapshot was authored by another device'
              : 'Mac heartbeat timer differs from the current server timer: ${macCloudTimerAnalysis.differences.join(', ')}',
          ok: macCloudTimerMatches,
        ),
      );
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Mac ↔ Windows live timer parity',
          value: !macTimerShapeValid
              ? 'Current timer fields are unavailable or incomplete'
              : macWindowsTimerMatches
              ? 'Mac heartbeat timer matches Windows mode, running state, and session timestamps'
              : 'Mac and Windows timer differ: ${macWindowsTimerAnalysis.differences.join(', ')}',
          ok: macWindowsTimerMatches,
        ),
      );
      stages.add(
        BlueCloudDiagnosticStage(
          label: 'Windows pull/apply ìƒíƒœ',
          value: lastPulledRevision == null
              ? 'Windowsì—ì„œ ì„±ê³µí•œ pull ê¸°ë¡ ì—†ìŒ Â· ì„œë²„ revision $revision'
              : !timerMatches
              ? 'revision $lastPulledRevisionê¹Œì§€ pull ì„±ê³µí–ˆì§€ë§Œ í˜„ìž¬ íƒ€ì´ë¨¸ê°€ ì„œë²„ì™€ ë‹¤ë¦„ Â· mirror ì°¨ë‹¨/ì´í›„ ë¡œì»¬ ë³€ê²½ ê°€ëŠ¥'
              : revision > lastPulledRevision
              ? 'ì„œë²„ íƒ€ì´ë¨¸ì™€ Windows ë¡œì»¬ íƒ€ì´ë¨¸ ì¼ì¹˜. Windows pull revision $lastPulledRevision, ì§„ë‹¨ ì¤‘ ì„œë²„ revision $revision (ìƒˆ revisionì€ í˜„ìž¬ long-poll ì§„í–‰ ì¤‘)'
              : 'ì„œë²„ íƒ€ì´ë¨¸ì™€ Windows ë¡œì»¬ íƒ€ì´ë¨¸ ì¼ì¹˜ Â· revision $lastPulledRevisionê¹Œì§€ pull ì„±ê³µ',
          ok: lastPulledRevision != null && timerMatches,
        ),
      );
    }

    String verdict;
    if (!heartbeatOk || !stateReadOk || !diagnosticsReadOk) {
      verdict =
          'Blue Cloud ì „ì†¡/ì¡°íšŒ ë‹¨ê³„ ì‹¤íŒ¨ â€” ìœ„ ë‹¨ê³„ì˜ ì˜¤ë¥˜ë¥¼ í™•ì¸í•˜ì„¸ìš”';
    } else if (macDevice == null) {
      verdict =
          'WindowsëŠ” Blue Cloudì— ì—°ê²°ë¨. Macì€ ê°™ì€ ê³„ì •ì— ì ‘ì†í•˜ì§€ ì•Šì•˜ìŠµë‹ˆë‹¤';
    } else if (!macOnline) {
      verdict = 'Mac ê³„ì •ì€ ë°œê²¬ëì§€ë§Œ í˜„ìž¬ ì˜¤í”„ë¼ì¸ìž…ë‹ˆë‹¤';
    } else if (macWindowsTimerMatches) {
      verdict =
          'Mac and Windows current heartbeat timer states match; server revision $revision, Windows pulled ${lastPulledRevision ?? 'none'}';
    } else if (macTimerShapeValid && !macWindowsTimerAnalysis.matches) {
      verdict =
          'Mac and Windows current timers differ: ${macWindowsTimerAnalysis.differences.join(', ')}';
    } else if (lastPulledRevision == null) {
      verdict =
          'ì„œë²„ revision $revisionì„ Windowsê°€ ì•„ì§ pullí•˜ì§€ ì•Šì•˜ìŠµë‹ˆë‹¤ (ë§ˆì§€ë§‰ ì„±ê³µ pull: ${lastPulledRevision ?? 'ì—†ìŒ'})';
    } else if (revision > lastPulledRevision) {
      verdict =
          'Windows ìµœì‹  pull revision $lastPulledRevision Â· ì§„ë‹¨ ì¤‘ ì„œë²„ revision $revision; íƒ€ì´ë¨¸ parityëŠ” ì¼ì¹˜í•˜ë©° ìƒˆ revisionì€ long-pollìœ¼ë¡œ ë°˜ì˜ ëŒ€ê¸° ì¤‘ìž…ë‹ˆë‹¤';
    } else if (!timerMatches) {
      verdict =
          'WindowsëŠ” revision $lastPulledRevisionê¹Œì§€ pullí–ˆì§€ë§Œ ë¡œì»¬ íƒ€ì´ë¨¸ê°€ ì„œë²„ ìƒíƒœì™€ ë‹¤ë¦…ë‹ˆë‹¤';
    } else if (!macSnapshotSeen) {
      verdict =
          'Windows ë¡œì»¬ íƒ€ì´ë¨¸ëŠ” ì„œë²„ì™€ ì¼ì¹˜í•˜ì§€ë§Œ í˜„ìž¬ snapshot ìž‘ì„± ê¸°ê¸°ëŠ” Macì´ ì•„ë‹™ë‹ˆë‹¤';
    } else {
      verdict = 'Mac â†” Windows Blue Cloud ë™ê¸°í™” ì™•ë³µ í™•ì¸ë¨';
    }
    if (heartbeatOk && stateReadOk && diagnosticsReadOk) lastError = null;
    _lastDiagnosticAt = checkedAt;
    _lastDiagnosticVerdict = verdict;
    await _persistRuntimeStatus();
    return BlueCloudDiagnosticReport(
      checkedAt: checkedAt,
      verdict: verdict,
      stages: stages,
    );
  }

  Future<void> _loadKnownMacDeviceId() async {
    try {
      final Directory? logDirectory = await AppLogger.instance.logDirectory;
      if (logDirectory == null) return;
      final File file = File(
        '${logDirectory.parent.path}${Platform.pathSeparator}bluecloud_runtime.json',
      );
      if (!await file.exists()) return;
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      final Map<String, Object?> data = decoded.cast<String, Object?>();
      final String? storedMacId = data['lastMacDeviceId'] as String?;
      final String? previousSnapshotId = data['macSnapshotSeen'] == true
          ? data['lastCloudDeviceId'] as String?
          : null;
      final String? knownMacId = storedMacId ?? previousSnapshotId;
      if (knownMacId != null && knownMacId.isNotEmpty) {
        _lastMacDeviceId = knownMacId;
        _knownMacDeviceIds.add(knownMacId);
      }
    } catch (e) {
      AppLogger.instance.warn('cloud_account_v2: peer cache read failed: $e');
    }
  }

  bool _timerEndsMatch(Object? cloudValue, Object? windowsValue) {
    if (cloudValue == null && windowsValue == null) return true;
    if (cloudValue is! num || windowsValue is! num) return false;
    return (cloudValue - windowsValue).abs() <= 2000;
  }

  Map<String, Object?> _asStringMap(Object? raw) {
    if (raw is Map) return raw.cast<String, Object?>();
    return <String, Object?>{};
  }

  void _recordPeerEvidence(Map<String, Object?> diagnostics) {
    final bool wasPeerOnline = _hasOnlinePeerDevice;
    final Object? rawDevices = diagnostics['devices'];
    final List<Map<String, Object?>> devices = rawDevices is List
        ? rawDevices
              .whereType<Map>()
              .map((Map item) => item.cast<String, Object?>())
              .toList()
        : <Map<String, Object?>>[];
    Map<String, Object?>? macDevice;
    int onlinePeers = 0;
    final String selfId = _localDeviceId ?? '';
    for (final Map<String, Object?> device in devices) {
      final String deviceId = device['deviceId'] as String? ?? '';
      if (device['online'] == true &&
          deviceId.isNotEmpty &&
          deviceId != selfId) {
        onlinePeers++;
      }
      final String platform = (device['platform'] as String? ?? '')
          .toLowerCase();
      final String name = (device['deviceName'] as String? ?? '').toLowerCase();
      if (isMacCloudPeer(platform: platform, name: name)) {
        if (deviceId.isNotEmpty) {
          _knownMacDeviceIds.add(deviceId);
          _lastMacDeviceId ??= deviceId;
        }
        macDevice ??= device;
      }
    }
    _peerDevicesLoaded = true;
    _onlinePeerCount = onlinePeers;
    _hasOnlinePeerDevice = onlinePeers > 0;
    _lastMacSeen = macDevice != null;
    _lastMacOnline = macDevice?['online'] == true;
    _lastMacDeviceId = macDevice?['deviceId'] as String? ?? _lastMacDeviceId;
    final Map<String, Object?> state = _asStringMap(diagnostics['state']);
    _lastCloudRevision = (state['revision'] as num?)?.toInt() ?? 0;
    final Map<String, Object?> snapshot = _asStringMap(state['snapshot']);
    _lastCloudDeviceId = snapshot['deviceId'] as String?;
    final String macDeviceId = macDevice?['deviceId'] as String? ?? '';
    _lastMacSnapshotSeen =
        macDeviceId.isNotEmpty && macDeviceId == _lastCloudDeviceId;
    if (!wasPeerOnline &&
        _hasOnlinePeerDevice &&
        _ref != null &&
        _ref!.currentPhase() != TimerPhase.idle) {
      AppLogger.instance.info(
        'cloud_account_v2: peer device woke up ($_onlinePeerCount online peer(s)) while timer active -> pushing immediate sync snapshot',
      );
      unawaited(pushNow(force: true));
    }
  }

  void _resetPeerEvidenceForAccountChange() {
    _peerDevicesLoaded = false;
    _knownMacDeviceIds.clear();
    _lastMacDeviceId = null;
    _lastMacSeen = false;
    _lastMacOnline = false;
    _lastMacSnapshotSeen = false;
    _hasOnlinePeerDevice = false;
    _onlinePeerCount = 0;
    _lastCloudDeviceId = null;
  }

  Future<bool> _refreshPeerEvidence() async {
    if (!isLoggedIn || _token == null) return false;
    try {
      final Map<String, Object?> diagnostics = await _post(
        '$_kSyncV2Base/diagnostics',
        null,
        method: 'GET',
      );
      _recordPeerEvidence(diagnostics);
      return _peerDevicesLoaded;
    } catch (e) {
      AppLogger.instance.warn(
        'cloud_account_v2: peer inventory refresh failed: ${_describeError(e)}',
      );
      return false;
    }
  }

  /// Persists redacted, non-secret runtime evidence beside the app logs so a
  /// headless Windows script can still distinguish "app never ran" from a
  /// Blue Cloud or peer-account failure. It intentionally stores no token or
  /// password and serializes writes to avoid corrupting the evidence file.
  Future<void> _persistRuntimeStatus() {
    final Future<void> next = _runtimeStatusWrite.then((_) async {
      final Directory? logDirectory = await AppLogger.instance.logDirectory;
      if (logDirectory == null) return;
      final File file = File(
        '${logDirectory.parent.path}${Platform.pathSeparator}bluecloud_runtime.json',
      );
      final Map<String, Object?> payload = <String, Object?>{
        'schemaVersion': 1,
        'pid': pid,
        'appRunning': true,
        'username': _username,
        'loggedIn': isLoggedIn && _token != null,
        'revision': _revision,
        'lastError': lastError,
        'lastPushAt': lastSyncedAt?.toUtc().toIso8601String(),
        'lastPullAt': lastPulledAt?.toUtc().toIso8601String(),
        'lastHeartbeatAt': lastHeartbeatAt?.toUtc().toIso8601String(),
        'lastPublishedHeartbeatHumanInputAt': _lastHeartbeatHumanInputAtMs,
        'lastPublishedSnapshotHumanInputAt': _lastSnapshotHumanInputAtMs,
        'presenceAccountStartedAt': _presenceAccountStartedAtMs,
        'lastCloudDeviceId': _lastCloudDeviceId,
        'lastMacDeviceId': _lastMacDeviceId,
        'lastCloudRevision': _lastCloudRevision,
        'lastPulledRevision': _lastPulledRevision,
        'macSeen': _lastMacSeen,
        'macOnline': _lastMacOnline,
        'macSnapshotSeen': _lastMacSnapshotSeen,
        'onlinePeerCount': _onlinePeerCount,
        'hasOnlinePeerDevice': _hasOnlinePeerDevice,
        'lastDiagnosticAt': _lastDiagnosticAt?.toUtc().toIso8601String(),
        'lastDiagnosticVerdict': _lastDiagnosticVerdict,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      };
      await file.writeAsString(jsonEncode(payload), flush: true);
    });
    _runtimeStatusWrite = next.catchError((_) {});
    return next;
  }

  Timer? _pushTimer;
  Timer? _deferredPushTimer;
  final StreamController<void> _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  TimerEngineRef? _ref;
  Timer? _debounceTimer;
  String? _lastPushedHash;
  String? _lastAttemptHash;
  DateTime? _lastAttemptAt;
  DateTime? _lastPresencePushAt;
  Future<void> _runtimeStatusWrite = Future<void>.value();
  String? _lastDiagnosticVerdict;
  DateTime? _lastDiagnosticAt;
  int _lastCloudRevision = 0;
  int? _lastPulledRevision;
  bool _revisionInitializedFromServer = false;
  String? _scheduleSnapshotHydratedForAccount;
  String? _lastCloudDeviceId;
  bool _lastMacSeen = false;
  bool _lastMacOnline = false;
  bool _lastMacSnapshotSeen = false;
  bool _hasOnlinePeerDevice = false;
  int _onlinePeerCount = 0;
  String? _localDeviceId;
  String? _lastMacDeviceId;
  final Set<String> _knownMacDeviceIds = <String>{};
  bool _peerDevicesLoaded = false;

  String? _token;
  int _revision = 0;
  bool _pushInProgress = false;
  final CloudPushRequestLatch _pendingPushRequests = CloudPushRequestLatch();
  bool _pullInProgress = false;
  bool _changeLoopRunning = false;
  bool _disposed = false;
  bool _accountSettingsRestorePending = false;

  /// Restores a saved login (if any) and, if present, starts the periodic
  /// sync. Safe to call once at app startup â€” mirrors HubStatePublisherService
  /// / MacSyncService's own start() pattern.
  Future<void> start(TimerEngineRef ref) async {
    if (DeveloperHotReloadProfile.enabled) return;
    _ref = ref;
    _disposed = false;
    _localDeviceId = await MacSyncService.instance.deviceId;
    _scheduleSnapshotHydratedForAccount = null;
    await _loadSyncIncident();
    _revisionInitializedFromServer = false;
    _revision = await _settings.getInt(SettingsService.kCloudAccountRev, 0);
    await _loadKnownMacDeviceId();
    final String? savedUsername = await _settings.getString(
      SettingsService.kCloudAccountUsername,
    );
    final String? savedToken = await _settings.getString(
      SettingsService.kCloudAccountToken,
    );
    final String? savedCloudUserId = await _settings.getString(
      SettingsService.kCloudAccountUserId,
    );
    _cloudUserId = savedCloudUserId == null || savedCloudUserId.trim().isEmpty
        ? null
        : savedCloudUserId.trim();
    if (savedUsername != null &&
        savedUsername.isNotEmpty &&
        savedToken != null &&
        savedToken.isNotEmpty) {
      _resetPeerEvidenceForAccountChange();
      _accountSettingsRestorePending = true;
      _username = savedUsername;
      _token = savedToken;
      _accountCredentialEpoch++;
      _requestBackoff.useCredential(savedToken, _accountCredentialEpoch);
      unawaited(_refreshCloudUserId());
      _changes.add(null);
      _startPushTimer();
      unawaited(_startChangeLoop());
      // Identify peers before the first pull. A Mac can share this account
      // while intentionally running a separate Pomodoro from Windows/iOS.
      await _refreshPeerEvidence();
      // Pull first so a newer setting from the other PC (e.g. changed while
      // this device was closed) applies before this device's own push
      // potentially overwrites it with stale local values.
      final bool pulled = await pullAndApply(refreshClassSchedule: true);
      if (pulled) await pushNow();
    }
    unawaited(_persistRuntimeStatus());
  }

  Future<bool> _persistTokenForEpoch(String? token, int credentialEpoch) async {
    final Future<void> previous = _tokenPersistenceQueue;
    final Completer<void> release = Completer<void>();
    _tokenPersistenceQueue = release.future;
    try {
      await previous;
      if (_accountCredentialEpoch != credentialEpoch || _token != token) {
        return false;
      }
      await _settings.setString(
        SettingsService.kCloudAccountToken,
        token ?? '',
      );
      return _accountCredentialEpoch == credentialEpoch && _token == token;
    } finally {
      release.complete();
    }
  }

  Future<T> _withCredentialTransaction<T>(Future<T> Function() action) async {
    final Future<void> previous = _credentialTransactionQueue;
    final Completer<void> release = Completer<void>();
    _credentialTransactionQueue = release.future;
    await previous;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  void schedulePush({bool immediate = false, bool force = false}) {
    // Immediate or debounced push trigger for when phase/settings change locally.
    if (!isLoggedIn) return;
    _deferredPushTimer?.cancel();
    _deferredPushTimer = null;
    _debounceTimer?.cancel();
    if (immediate) {
      unawaited(pushNow(force: force));
    } else {
      _debounceTimer = Timer(const Duration(milliseconds: 500), () {
        unawaited(pushNow(force: force));
      });
    }
  }

  void _startPushTimer() {
    _pushTimer?.cancel();
    _presenceAccountStartedAtMs = WorldClockService.instance
        .now()
        .millisecondsSinceEpoch;
    _lastHeartbeatHumanInputAtMs = null;
    _lastSnapshotHumanInputAtMs = null;
    _lastHeartbeatAttemptAt = null;
    _lastPresencePushAt = null;
    // 30s periodic loop is primarily PULL-ONLY. Unconditional frequent pushes are strictly
    // avoided to protect Cloudflare KV's 1,000 puts/day free limit.
    _pushTimer = Timer.periodic(_kPushInterval, (_) async {
      final now = WorldClockService.instance.now();
      final presence = _currentAccountPresence(now);
      if (cloudHeartbeatIsDue(
            lastAttemptAt: _lastHeartbeatAttemptAt,
            now: now,
            interval: _kHeartbeatInterval,
          ) ||
          cloudActivityRefreshIsDue(
            rawPresence: presence,
            lastPublishedHumanInputAtMs: _lastHeartbeatHumanInputAtMs,
            lastAttemptAt: _lastHeartbeatAttemptAt,
            now: now,
            interval: _kPushInterval,
          )) {
        unawaited(_heartbeatAndDiagnostics());
      }
      await pullAndApply();
      final TimerEngineRef? ref = _ref;
      if (ref != null &&
          (!_peerDevicesLoaded || _hasOnlinePeerDevice) &&
          ((ref.currentPhase() == TimerPhase.focusRunning &&
                  cloudHeartbeatIsDue(
                    lastAttemptAt: _lastPresencePushAt,
                    now: now,
                    interval: const Duration(minutes: 1),
                  )) ||
              cloudActivityRefreshIsDue(
                rawPresence: presence,
                lastPublishedHumanInputAtMs: _lastSnapshotHumanInputAtMs,
                lastAttemptAt: _lastPresencePushAt,
                now: now,
                interval: const Duration(minutes: 1),
              ))) {
        schedulePush();
      }
    });
    unawaited(_heartbeatAndDiagnostics());
  }

  /// Logs into an EXISTING brainwire account (unlike the old Worker, this
  /// does not auto-create one on a typo'd username â€” brainwire is a real
  /// email/password account system shared by other apps, not a
  /// personal-tool-only PIN slot). On success, caches the JWT (brainwire
  /// tokens last 30 days) and the password (so a future 401 â€” expired or
  /// rotated token â€” can silently re-login instead of surfacing an error
  /// mid-session), and immediately pushes this app's current stats.
  Future<bool> login(String username, String password) async {
    if (DeveloperHotReloadProfile.enabled) return false;
    return _withCredentialTransaction<bool>(() async {
      _accountSessionGeneration++;
      _revisionConflictBackoff.reset();
      return _authenticateCredentialTransaction('/api/auth/login', username, password);
    });
  }

  /// Creates a new brainwire (Blue Cloud) account via `/api/auth/signup` and
  /// signs into it using the exact same credential transaction as [login].
  Future<bool> signup(String username, String password) async {
    if (DeveloperHotReloadProfile.enabled) return false;
    return _withCredentialTransaction<bool>(() async {
      _accountSessionGeneration++;
      _revisionConflictBackoff.reset();
      return _authenticateCredentialTransaction('/api/auth/signup', username, password);
    });
  }

  Future<bool> _authenticateCredentialTransaction(
    String endpoint,
    String username,
    String password,
  ) async {
    lastError = null;
    _lastPushedHash = null;
    try {
      final Map<String, Object?> body = await _post(
        endpoint,
        <String, Object?>{'username': username, 'password': password},
        auth: false,
      );
      final String? token = body['token'] as String?;
      if (token == null || token.isEmpty)
        throw StateError('ë¡œê·¸ì¸ ì‘ë‹µì— í† í°ì´ ì—†ìŒ');
      await _settings.setString(
        SettingsService.kCloudAccountUsername,
        username,
      );
      await _settings.setString(
        SettingsService.kCloudAccountPassword,
        password,
      );
      await _settings.setString(
        SettingsService.kCloudAccountAuthMethod,
        'password',
      );
      _deferredPushTimer?.cancel();
      _accountCredentialEpoch++;
      final int credentialEpoch = _accountCredentialEpoch;
      _resetPeerEvidenceForAccountChange();
      _revisionInitializedFromServer = false;
      if (_username != username) {
        _scheduleSnapshotHydratedForAccount = null;
        _revision = 0;
      }
      _username = username;
      _token = token;
      _cloudUserId = _readCloudUserId(body['user']);
      await _settings.setString(
        SettingsService.kCloudAccountUserId,
        _cloudUserId ?? '',
      );
      if (!await _persistTokenForEpoch(token, credentialEpoch) ||
          _accountCredentialEpoch != credentialEpoch ||
          _username != username ||
          _token != token) {
        throw StateError('cloud_account_changed');
      }
      _requestBackoff.useCredential(token, credentialEpoch);
      _accountSessionGeneration++;
      _accountSettingsRestorePending = true;
      _lastClassSchedulePull = null;
      AppLogger.instance.info(
        'cloud_account: logged in as $username (brainwire)',
      );
      _changes.add(null);
      _startPushTimer();
      unawaited(_startChangeLoop());
      unawaited(_refreshCloudUserId());
      unawaited(
        pullAndApply(refreshClassSchedule: true).then((bool pulled) {
          if (pulled) return pushNow(force: true);
        }),
      );
      unawaited(_persistRuntimeStatus());
      return true;
    } catch (e) {
      lastError = _describeError(e);
      AppLogger.instance.warn('cloud_account: login failed: $lastError');
      _changes.add(null);
      unawaited(_persistRuntimeStatus());
      return false;
    }
  }

  /// Links FocusFence's BlueCloud login directly into Pomodoro's sync engine
  /// so any user who signs into BlueCloud in FocusFence immediately gets
  /// their 60/10 timer, wake lock, 00:00~07:00 sleep lock, and stats synced.
  Future<void> syncFromFocusFenceBlueCloud({
    required String? jwt,
    required String? username,
  }) async {
    if (DeveloperHotReloadProfile.enabled) return;
    final String? cleanJwt = jwt?.trim();
    final String? cleanUser = username?.trim();
    if (cleanJwt == null ||
        cleanJwt.isEmpty ||
        cleanUser == null ||
        cleanUser.isEmpty) {
      return;
    }
    if (_username == cleanUser && _token == cleanJwt && isLoggedIn) {
      return;
    }
    await _withCredentialTransaction<void>(() async {
      _accountCredentialEpoch++;
      final int credentialEpoch = _accountCredentialEpoch;
      _resetPeerEvidenceForAccountChange();
      _revisionInitializedFromServer = false;
      if (_username != cleanUser) {
        _scheduleSnapshotHydratedForAccount = null;
        _revision = 0;
      }
      _username = cleanUser;
      _token = cleanJwt;
      await _settings.setString(
        SettingsService.kCloudAccountUsername,
        cleanUser,
      );
      await _settings.setString(
        SettingsService.kCloudAccountAuthMethod,
        'focusfense-bluecloud',
      );
      await _persistTokenForEpoch(cleanJwt, credentialEpoch);
      _requestBackoff.useCredential(cleanJwt, credentialEpoch);
      _accountSessionGeneration++;
      _accountSettingsRestorePending = true;
      _lastClassSchedulePull = null;
      AppLogger.instance.info(
        'cloud_account: bridged FocusFence BlueCloud login for $cleanUser',
      );
      _changes.add(null);
      _startPushTimer();
      unawaited(_startChangeLoop());
      unawaited(_refreshCloudUserId());
      unawaited(
        pullAndApply(refreshClassSchedule: true).then((bool pulled) {
          if (pulled) return pushNow(force: true);
        }),
      );
      unawaited(_persistRuntimeStatus());
    });
  }

  /// Logs in via Google (opens the system browser for consent, per
  /// [GoogleSignInDesktopService]) instead of a brainwire password â€” the
  /// SAME blue-cloud account Mac/iOS already sign into with Google. Unlike
  /// [login], there's no password to cache for a silent 401 re-login later;
  /// [_reLoginWithSavedPassword] checks [SettingsService.kCloudAccountAuthMethod]
  /// and skips itself for a Google-authenticated session (the UI has to
  /// prompt the user to sign in again â€” a browser round-trip can't happen
  /// silently in the background).
  Future<bool> loginWithGoogle() async {
    if (DeveloperHotReloadProfile.enabled) return false;
    return _withCredentialTransaction<bool>(() async {
      _accountSessionGeneration++;
      _revisionConflictBackoff.reset();
      return _loginWithGoogleTransaction();
    });
  }

  Future<bool> _loginWithGoogleTransaction() async {
    lastError = null;
    _lastPushedHash = null;
    try {
      final String idToken = await GoogleSignInDesktopService.instance.signIn();
      final Map<String, Object?> body = await _post(
        '/api/auth/google',
        <String, Object?>{'idToken': idToken},
        auth: false,
      );
      final String? token = body['token'] as String?;
      final Object? userRaw = body['user'];
      final String? username = userRaw is Map
          ? userRaw['username'] as String?
          : null;
      if (token == null || token.isEmpty || username == null) {
        throw StateError('êµ¬ê¸€ ë¡œê·¸ì¸ ì‘ë‹µì´ ì˜¬ë°”ë¥´ì§€ ì•ŠìŒ');
      }
      await _settings.setString(
        SettingsService.kCloudAccountUsername,
        username,
      );
      await _settings.setString(SettingsService.kCloudAccountPassword, '');
      await _settings.setString(
        SettingsService.kCloudAccountAuthMethod,
        'google',
      );
      _deferredPushTimer?.cancel();
      _accountCredentialEpoch++;
      final int credentialEpoch = _accountCredentialEpoch;
      _resetPeerEvidenceForAccountChange();
      _revisionInitializedFromServer = false;
      if (_username != username) {
        _scheduleSnapshotHydratedForAccount = null;
        _revision = 0;
      }
      _username = username;
      _token = token;
      _cloudUserId = _readCloudUserId(body['user']);
      await _settings.setString(
        SettingsService.kCloudAccountUserId,
        _cloudUserId ?? '',
      );
      if (!await _persistTokenForEpoch(token, credentialEpoch) ||
          _accountCredentialEpoch != credentialEpoch ||
          _username != username ||
          _token != token) {
        throw StateError('cloud_account_changed');
      }
      _requestBackoff.useCredential(token, credentialEpoch);
      _accountSessionGeneration++;
      _accountSettingsRestorePending = true;
      _lastClassSchedulePull = null;
      AppLogger.instance.info(
        'cloud_account: logged in as $username via Google (brainwire)',
      );
      _changes.add(null);
      _startPushTimer();
      unawaited(_startChangeLoop());
      unawaited(
        pullAndApply(refreshClassSchedule: true).then((bool pulled) {
          if (pulled) return pushNow(force: true);
        }),
      );
      unawaited(_persistRuntimeStatus());
      return true;
    } catch (e) {
      lastError = e is GoogleSignInNotConfiguredException
          ? e.message
          : _describeError(e);
      AppLogger.instance.warn('cloud_account: google login failed: $lastError');
      _changes.add(null);
      unawaited(_persistRuntimeStatus());
      return false;
    }
  }

  /// Re-authenticates with the saved password after a 401 (expired/rotated
  /// token). Returns false (and leaves the user logged out) if there's no
  /// saved password or the re-login itself fails â€” a stale/removed password
  /// shouldn't retry forever.
  Future<int?> _reLoginWithSavedPassword({
    required int expectedCredentialEpoch,
  }) => _withCredentialTransaction<int?>(
    () => _reLoginCredentialTransaction(
      expectedCredentialEpoch: expectedCredentialEpoch,
    ),
  );

  Future<int?> _reLoginCredentialTransaction({
    required int expectedCredentialEpoch,
  }) async {
    final String? savedUsername = await _settings.getString(
      SettingsService.kCloudAccountUsername,
    );
    final String? savedPassword = await _settings.getString(
      SettingsService.kCloudAccountPassword,
    );
    if (savedUsername == null ||
        savedUsername.isEmpty ||
        savedPassword == null ||
        savedPassword.isEmpty) {
      return null;
    }
    if (_accountCredentialEpoch != expectedCredentialEpoch ||
        _username != savedUsername) {
      return null;
    }
    try {
      final Map<String, Object?> body = await _post(
        '/api/auth/login',
        <String, Object?>{'username': savedUsername, 'password': savedPassword},
        auth: false,
      );
      final String? token = body['token'] as String?;
      if (token == null ||
          token.isEmpty ||
          _accountCredentialEpoch != expectedCredentialEpoch ||
          _username != savedUsername) {
        return null;
      }
      _deferredPushTimer?.cancel();
      _accountCredentialEpoch++;
      final int newEpoch = _accountCredentialEpoch;
      _token = token;
      final String? refreshedId = _readCloudUserId(body['user']);
      if (refreshedId != null) {
        _cloudUserId = refreshedId;
        await _settings.setString(
          SettingsService.kCloudAccountUserId,
          refreshedId,
        );
      }
      if (!await _persistTokenForEpoch(token, newEpoch) ||
          _accountCredentialEpoch != newEpoch ||
          _username != savedUsername ||
          _token != token) {
        return null;
      }
      _requestBackoff.useCredential(token, newEpoch);
      AppLogger.instance.info(
        'cloud_account: token expired, re-logged in as $savedUsername',
      );
      return newEpoch;
    } catch (e) {
      AppLogger.instance.warn(
        'cloud_account: re-login after 401 failed: ${_describeError(e)}',
      );
      return null;
    }
  }

  Future<void> logout() async {
    await _withCredentialTransaction<void>(() async {
      _accountSessionGeneration++;
      await _logoutCredentialTransaction();
    });
  }

  Future<void> _logoutCredentialTransaction() async {
    _pushTimer?.cancel();
    _pushTimer = null;
    _deferredPushTimer?.cancel();
    _deferredPushTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _accountCredentialEpoch++;
    _requestBackoff.useCredential(null, _accountCredentialEpoch);
    _revisionConflictBackoff.reset();
    _lastPushedHash = null;
    _lastAttemptHash = null;
    _lastAttemptAt = null;
    _scheduleSnapshotHydratedForAccount = null;
    _username = null;
    _token = null;
    _cloudUserId = null;
    final int logoutEpoch = _accountCredentialEpoch;
    await _persistTokenForEpoch(null, logoutEpoch);
    if (_accountCredentialEpoch != logoutEpoch ||
        _username != null ||
        _token != null) {
      return;
    }
    _revision = 0;
    _revisionInitializedFromServer = false;
    lastError = null;
    lastSyncedAt = null;
    lastPulledAt = null;
    lastHeartbeatAt = null;
    _lastCloudDeviceId = null;
    _lastCloudRevision = 0;
    _lastPulledRevision = null;
    _lastMacSeen = false;
    _lastMacOnline = false;
    _lastMacSnapshotSeen = false;
    _hasOnlinePeerDevice = false;
    _onlinePeerCount = 0;
    _lastMacDeviceId = null;
    _knownMacDeviceIds.clear();
    _peerDevicesLoaded = false;
    await _settings.setString(SettingsService.kCloudAccountUsername, '');
    if (_accountCredentialEpoch != logoutEpoch || _username != null) return;
    await _settings.setString(SettingsService.kCloudAccountUserId, '');
    if (_accountCredentialEpoch != logoutEpoch || _username != null) return;
    await _settings.setString(SettingsService.kCloudAccountPassword, '');
    if (_accountCredentialEpoch != logoutEpoch || _username != null) return;
    await _settings.setString(SettingsService.kCloudAccountAuthMethod, '');
    if (_accountCredentialEpoch != logoutEpoch || _username != null) return;
    await _settings.setInt(SettingsService.kCloudAccountRev, 0);
    _accountSessionGeneration++;
    AppLogger.instance.info('cloud_account: logged out');
    _changes.add(null);
    unawaited(_persistRuntimeStatus());
  }

  /// Pushes this app's current stats AND real-time timer state/settings to
  /// the account's `pomodoroCloud` document on brainwire.
  ///
  /// Unlike the old Worker (server-side field-wise merge), brainwire's
  /// `/api/cloud-state/:appId` replaces the WHOLE document on PUT, guarded by
  /// `_rev`. So this GETs the latest document first, overlays this device's
  /// fields on top of whatever's there (preserving anything Mac/iOS wrote
  /// that Windows doesn't itself own), and PUTs the merged result with the
  /// rev it just read. A 409 (someone else wrote in between) means the doc
  /// moved under us â€” retried once against the fresh copy the 409 response
  /// includes; a second collision just waits for the next scheduled push
  /// rather than looping, since this runs every 10s anyway.
  static String? _readCloudUserId(Object? rawUser) {
    if (rawUser is! Map) return null;
    final Object? rawId = rawUser['cloudUserId'];
    if (rawId is! String) return null;
    final String id = rawId.trim();
    return id.isEmpty ? null : id;
  }

  /// Resolves the canonical Brainwire identity through its authenticated
  /// `/api/auth/me` contract. This also follows server-side account merges,
  /// unlike username or a cached pre-merge ID.
  Future<void> _refreshCloudUserId() async {
    if (!isLoggedIn || _token == null) return;
    final String? requestUsername = _username;
    final int requestSession = _accountSessionGeneration;
    try {
      final Map<String, Object?> response = await _post(
        '/api/auth/me',
        null,
        method: 'GET',
      );
      if (_accountSessionGeneration != requestSession ||
          _username != requestUsername ||
          !isLoggedIn) {
        return;
      }
      final String? id = _readCloudUserId(response);
      if (id == null) return;
      _cloudUserId = id;
      await _settings.setString(SettingsService.kCloudAccountUserId, id);
    } catch (error) {
      AppLogger.instance.warn(
        'cloud_account: stable identity unavailable (${error.runtimeType})',
      );
    }
  }

  /// Reads another first-party app's account-scoped state through the same
  /// authenticated Brainwire identity. Used by the Selah desktop handoff.
  Future<Map<String, Object?>> readCloudAppState(String appId) async {
    if (!isLoggedIn || _token == null) throw StateError('로그인이 필요함');
    final account = _username;
    final generation = _accountSessionGeneration;
    final credentialEpoch = _accountCredentialEpoch;
    if (!RegExp(r'^[a-z0-9_-]{1,64}$', caseSensitive: false).hasMatch(appId)) {
      throw ArgumentError.value(appId, 'appId');
    }
    final Map<String, Object?> response = await _post(
      '/api/cloud-state/$appId',
      null,
      method: 'GET',
    );
    if (!_isDiagnosticSessionCurrent(account, generation) ||
        credentialEpoch != _accountCredentialEpoch) {
      throw StateError('cloud_account_changed');
    }
    final Object? raw = response['state'];
    return raw is Map ? raw.cast<String, Object?>() : <String, Object?>{};
  }

  /// Merges only the caller-owned keys into the latest document. A stale
  /// revision is retried once from the 409 body so unrelated Selah data stays.
  Future<Map<String, Object?>> updateCloudAppState(
    String appId,
    Map<String, Object?> Function(Map<String, Object?> current) changes,
  ) async {
    final account = _username;
    final generation = _accountSessionGeneration;
    final credentialEpoch = _accountCredentialEpoch;
    return runAccountStateCas(
      read: () => readCloudAppState(appId),
      write: (next) async {
        await _post('/api/cloud-state/$appId', next, method: 'PUT');
      },
      changes: changes,
      isCurrent: () =>
          _isDiagnosticSessionCurrent(account, generation) &&
          credentialEpoch == _accountCredentialEpoch,
      isConflict: (error) =>
          error is _HttpStatusException && error.statusCode == 409,
    );
  }

  Future<void> pushNow({bool force = false}) async {
    final String? username = _username;
    if (username == null || _token == null) return;
    if (_accountSettingsRestorePending) {
      AppLogger.instance.info(
        'cloud_account: deferring local snapshot push until account settings hydration completes',
      );
      return;
    }
    if (_pushInProgress) {
      _pendingPushRequests.request(force: force);
      return;
    }
    final int credentialEpoch = _accountCredentialEpoch;
    final Duration conflictDelay = _revisionConflictBackoff.remaining();
    if (conflictDelay > Duration.zero) {
      _scheduleCurrentSnapshotPush(username, credentialEpoch, conflictDelay);
      return;
    }
    _pushInProgress = true;

    try {
      await _ensurePomodoroScheduleSnapshotHydrated(username, credentialEpoch);
      final DateTime today = DateTime.now();
      final int todayFocusSec = await _repo.totalFocusSecondsSince(
        DateTime(today.year, today.month, today.day),
      );
      final int allTimeFocusSec = await _repo.totalFocusSecondsAllTime();

      // Build the full real-time state using MacSyncService's snapshot builder.
      // This includes the exact same `timer` block (mode, running, startsAt, etc.)
      // and settings block that local Wi-Fi uses, allowing seamless Shorter-Wins
      // resolution across the internet.
      final TimerEngineRef? ref = _ref;
      if (ref == null) return;
      final Map<String, Object?> fullSnapshot = await MacSyncService.instance
          .buildSnapshot(ref);
      fullSnapshot['pomodoroSchedules'] = await PomodoroScheduleSyncService
          .instance
          .buildSnapshot(accountScope: username);
      fullSnapshot['computerPresence'] = _accountPresence(
        fullSnapshot['computerPresence'],
      );
      final Map<String, Object?> settings = await _readLocalSettingsSnapshot();
      if (_accountCredentialEpoch != credentialEpoch || _username != username) {
        return;
      }

      // Dirty check: only push if the semantic state actually changed since
      // last push â€” brainwire is free-tier too, no reason to hammer it every
      // 10s with an identical document.
      final Map<String, Object?> stateToCompare = <String, Object?>{
        'timer': fullSnapshot['timer'],
        'computerPresence': fullSnapshot['computerPresence'],
        'settings': fullSnapshot['settings'],
        'scheduledBreakRules': fullSnapshot['scheduledBreakRules'],
        'durationOverrideRules': fullSnapshot['durationOverrideRules'],
        'pomodoroSchedules': fullSnapshot['pomodoroSchedules'],
        'todayFocusSec': todayFocusSec,
        'allTimeFocusSec': allTimeFocusSec,
        'flatSettings': settings,
      };
      final String currentHash = jsonEncode(stateToCompare);
      if (!force && currentHash == _lastPushedHash) {
        return;
      }

      final DateTime now = DateTime.now();
      if (!force &&
          currentHash == _lastAttemptHash &&
          _lastAttemptAt != null &&
          now.difference(_lastAttemptAt!).inSeconds < 60) {
        return; // 60ì´ˆ ì¿¨ë‹¤ìš´
      }
      _lastAttemptHash = currentHash;
      _lastAttemptAt = now;

      final String deviceId = await MacSyncService.instance.deviceId;
      if (_accountCredentialEpoch != credentialEpoch || _username != username) {
        return;
      }
      final Map<String, Object?> winSnapshot = <String, Object?>{
        ...fullSnapshot,
        'version': 2,
        'deviceId': deviceId,
        'deviceName': Platform.environment['COMPUTERNAME'] ?? 'Windows PC',
        'todayFocusSec': todayFocusSec,
        'allTimeFocusSec': allTimeFocusSec,
        'pomodoroLastUsedAt': (fullSnapshot['timer'] as Map?)?['updatedAt'] ??
            DateTime.now().millisecondsSinceEpoch,
        'timerUpdatedAt': (fullSnapshot['timer'] as Map?)?['updatedAt'],
        'timerUpdatedBy': (fullSnapshot['timer'] as Map?)?['updatedBy'],
      };

      Future<void> attemptPush() async {
        if (_accountCredentialEpoch != credentialEpoch ||
            _username != username) {
          throw StateError('cloud_account_changed');
        }
        final Map<String, Object?> body =
            await _post('$_kSyncV2Base/snapshot', <String, Object?>{
              'expectedRevision': _revision,
              'commandId': '$deviceId-${DateTime.now().microsecondsSinceEpoch}',
              'deviceId': deviceId,
              'snapshot': winSnapshot,
            });
        await _acceptV2State(body['state']);
      }

      try {
        await attemptPush();
      } on _HttpStatusException catch (e) {
        if (e.statusCode != 409 && e.statusCode != 410) rethrow;
        final Object? conflictState = e.body?['state'];
        final bool localSessionIsNewer = _localRunningSessionWinsConflict(
          localSnapshot: winSnapshot,
          conflictState: conflictState,
        );
        final bool ambiguousServerTimer =
            CloudAccountService.shouldIgnoreConflictTimerState(
              conflictState: conflictState,
              localDeviceId: deviceId,
              nowMs: WorldClockService.instance.now().millisecondsSinceEpoch,
            );
        // A stale idle winner must never erase a newer running session merely
        // because both devices raced on the same revision. Accept its revision
        // for the next compare-and-swap, but let the newer local session retry.
        await _acceptV2State(
          conflictState,
          applyRemote: true,
          ignoreTimerState: localSessionIsNewer || ambiguousServerTimer,
        );
        _lastPushedHash = null;
        _lastAttemptHash = null;
        _lastAttemptAt = null;
        final Duration conflictDelay = _revisionConflictBackoff.recordConflict(
          jitterMilliseconds: math.Random().nextInt(24001),
        );
        AppLogger.instance.info(
          'cloud_account_v2: revision conflict; ${localSessionIsNewer
              ? "kept newer local running session"
              : ambiguousServerTimer
              ? "ignored ambiguous server timer"
              : "adopted authoritative server winner"} and deferred a fresh push for ${conflictDelay.inSeconds}s',
        );
        _scheduleCurrentSnapshotPush(username, credentialEpoch, conflictDelay);
        return;
      }
      _lastPushedHash = currentHash;
      _lastPresencePushAt = WorldClockService.instance.now();
      _lastSnapshotHumanInputAtMs =
          (fullSnapshot['computerPresence'] as Map?)?['lastHumanInputAt']
              as int?;
      _revisionConflictBackoff.reset();
      _deferredPushTimer?.cancel();
      _deferredPushTimer = null;
      lastError = null;
      lastSyncedAt = DateTime.now();
      unawaited(_persistRuntimeStatus());
      // AppLogger.instance.info('cloud_account: pushed real-time snapshot');
    } catch (e) {
      lastError = _describeError(e);
      AppLogger.instance.warn('cloud_account: push failed: $lastError');
      final Duration retryDelay = _requestBackoff.remaining();
      if (retryDelay > Duration.zero &&
          _accountCredentialEpoch == credentialEpoch &&
          _username == username) {
        _scheduleCurrentSnapshotPush(username, credentialEpoch, retryDelay);
      }
      unawaited(_persistRuntimeStatus());
    } finally {
      _pushInProgress = false;
      final bool? pendingForce = _pendingPushRequests.take();
      if (pendingForce != null &&
          !_disposed &&
          _accountCredentialEpoch == credentialEpoch &&
          _username == username &&
          _token != null) {
        // Rebuild from the current local state after the prior request finishes.
        // This prevents a Stop/phase update from being lost during an in-flight
        // snapshot push while avoiding replay across account changes.
        scheduleMicrotask(() => unawaited(pushNow(force: pendingForce)));
      }
    }
    _changes.add(null);
  }

  /// Publishes a temporary shared lock exception and requires server
  /// read-after-write proof before the caller reports success to ChatGPT.
  /// The record is part of the authenticated Pomodoro v2 account snapshot;
  /// revision conflicts are resolved by the normal merge/apply pipeline.
  Future<int> publishLockExceptionAndVerify(
    Map<String, Object?> expectedException,
  ) async {
    if (!isLoggedIn) throw StateError('pomodoro_account_required');
    if (_accountSettingsRestorePending) {
      throw StateError('account_settings_restore_pending');
    }
    final Object? expectedIdRaw = expectedException['id'];
    final Object? expectedEndRaw = expectedException['endAtMs'];
    if (expectedIdRaw is! String ||
        expectedIdRaw.isEmpty ||
        expectedEndRaw is! num ||
        expectedException['scope'] != 'allDevices' ||
        expectedException['targetRuleId'] != 'nightly_safe_mode_v1') {
      throw ArgumentError('invalid_shared_night_exception');
    }
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 25));
    for (int attempt = 0; attempt < 2; attempt++) {
      while (_pushInProgress && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('pomodoro_server_push_timeout');
      }
      await pushNow(force: true);
      while (_pushInProgress && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError(lastError ?? 'pomodoro_server_push_timeout');
      }
      final Map<String, Object?> body = await _post(
        '$_kSyncV2Base/state',
        null,
        method: 'GET',
      );
      final Object? rawState = body['state'];
      if (rawState is! Map) {
        throw StateError('pomodoro_server_readback_invalid');
      }
      final Map<String, Object?> serverState = rawState.cast<String, Object?>();
      if (_serverSnapshotContainsLockException(
        serverState['snapshot'],
        expectedException,
      )) {
        await _acceptV2State(serverState, applyRemote: false);
        final int revision = (serverState['revision'] as num).toInt();
        return revision;
      }
      await _acceptV2State(serverState, applyRemote: true);
    }
    throw StateError('pomodoro_server_lock_exception_readback_mismatch');
  }

  bool _serverSnapshotContainsLockException(
    Object? rawSnapshot,
    Map<String, Object?> expected,
  ) {
    if (rawSnapshot is! Map) return false;
    final Object? rawSettings = rawSnapshot['settings'];
    if (rawSettings is! Map) return false;
    final Object? rawLockMode = rawSettings['lockMode'];
    if (rawLockMode is! Map) return false;
    final Object? rawExceptions = rawLockMode['temporaryExceptions'];
    if (rawExceptions is! List) return false;
    return rawExceptions.any((Object? raw) {
      if (raw is! Map) return false;
      return raw['id'] == expected['id'] &&
          raw['scope'] == 'allDevices' &&
          raw['targetRuleId'] == 'nightly_safe_mode_v1' &&
          raw['endAtMs'] == expected['endAtMs'] &&
          raw['cancelledAtMs'] == null;
    });
  }

  bool _localRunningSessionWinsConflict({
    required Map<String, Object?> localSnapshot,
    required Object? conflictState,
  }) {
    if (conflictState is! Map) return false;
    final Object? remoteSnapshotRaw = conflictState['snapshot'];
    if (remoteSnapshotRaw is! Map) return false;
    final Object? localTimerRaw = localSnapshot['timer'];
    final Object? remoteTimerRaw = remoteSnapshotRaw['timer'];
    if (localTimerRaw is! Map || remoteTimerRaw is! Map) return false;
    final Map localTimer = localTimerRaw;
    final Map remoteTimer = remoteTimerRaw;
    return newerLocalTimerEditWinsConflict(localSnapshot, conflictState);
  }

  /// A v2 snapshot write replaces the complete server document. Before this
  /// client publishes the new schedule field for an account, read the current
  /// document and preserve any Mac-authored schedules. This GET is applied to
  /// schedule storage only; it never drives the live timer from a preflight.
  Future<void> _ensurePomodoroScheduleSnapshotHydrated(
    String username,
    int credentialEpoch,
  ) async {
    if (_scheduleSnapshotHydratedForAccount == username) return;
    final Map<String, Object?> body = await _post(
      '$_kSyncV2Base/state',
      null,
      method: 'GET',
    );
    if (_accountCredentialEpoch != credentialEpoch || _username != username) {
      throw StateError('cloud_account_changed');
    }
    await _acceptV2State(body['state'], applyRemote: false);
    if (_scheduleSnapshotHydratedForAccount != username) {
      throw StateError('pomodoro_schedule_snapshot_not_hydrated');
    }
  }

  void _scheduleCurrentSnapshotPush(
    String username,
    int credentialEpoch,
    Duration delay,
  ) {
    if (delay <= Duration.zero ||
        _accountCredentialEpoch != credentialEpoch ||
        _username != username) {
      return;
    }
    _deferredPushTimer?.cancel();
    _deferredPushTimer = Timer(delay, () {
      _deferredPushTimer = null;
      if (_disposed ||
          !isLoggedIn ||
          _accountCredentialEpoch != credentialEpoch ||
          _username != username) {
        return;
      }
      if (_pushInProgress) {
        _scheduleCurrentSnapshotPush(
          username,
          credentialEpoch,
          const Duration(seconds: 1),
        );
        return;
      }
      // Rebuild from current local state; never retain/replay a stale request body.
      unawaited(pushNow(force: true));
    });
  }

  /// Pulls the account's `pomodoroCloud` document from brainwire.
  /// Completely replaces local Wi-Fi sync for live state: passes the remote
  /// state directly into MacSyncService's robust apply engine.
  DateTime? _lastClassSchedulePull;

  Future<void> _pullClassSchedule({bool force = false}) async {
    final DateTime now = DateTime.now();
    if (!force && requestCooldown > Duration.zero) return;
    if (!force &&
        _lastClassSchedulePull != null &&
        now.difference(_lastClassSchedulePull!) < const Duration(minutes: 1)) {
      return;
    }
    try {
      final Map<String, Object?> body = await _post(
        '/api/state',
        null,
        method: 'GET',
      );
      final List<Map<String, Object?>>? classes = blueCloudClasses(
        body['state'],
      );
      if (classes == null) return;
      final bool? blockPomodoroDuringIntervals =
          blueCloudBlocksPomodoroDuringClasses(body['state']);
      final List<Map<String, Object?>>? pomodoroClasses =
          blueCloudPomodoroBlockIntervals(body['state']);
      final List<Map<String, Object?>>? breakLockExemptionClasses =
          blueCloudBreakLockExemptionIntervals(body['state']);
      final Object? fullPack =
          (body['state'] as Map?)?['everytimeReminderFullPack'];
      final bool hasPomodoroClasses =
          fullPack is Map && fullPack.containsKey('pomodoroBlockIntervals');
      final bool hasBreakLockExemptionClasses =
          breakLockExemptionClasses != null;
      _lastClassSchedulePull = DateTime.now();
      final Map<String, Object?> local =
          await ClassLockPreparationService.read();
      if (jsonEncode(local['classes']) == jsonEncode(classes)) {
        // A successful unchanged fetch still proves the timetable is current.
        // Refresh the freshness timestamp or the wake-lock gate will reject
        // every event once this identical schedule is more than 24h old.
        await ClassLockPreparationService.replaceClasses(
          classes,
          blockPomodoroDuringIntervals: blockPomodoroDuringIntervals,
          pomodoroClasses: pomodoroClasses,
          hasPomodoroClasses: hasPomodoroClasses,
          breakLockExemptionClasses: breakLockExemptionClasses,
          hasBreakLockExemptionClasses: hasBreakLockExemptionClasses,
        );
        AppLogger.instance.info(
          'bluecloud_classes: unchanged timetable freshness refreshed',
        );
        return;
      }
      await ClassLockPreparationService.replaceClasses(
        classes,
        blockPomodoroDuringIntervals: blockPomodoroDuringIntervals,
        pomodoroClasses: pomodoroClasses,
        hasPomodoroClasses: hasPomodoroClasses,
        breakLockExemptionClasses: breakLockExemptionClasses,
        hasBreakLockExemptionClasses: hasBreakLockExemptionClasses,
      );
      AppLogger.instance.info(
        'bluecloud_classes: received ' +
            classes.length.toString() +
            ' class intervals from schedule account',
      );
    } catch (e) {
      AppLogger.instance.warn(
        'bluecloud_classes: keeping existing timetable; ' + _describeError(e),
      );
    }
  }

  Future<bool> pullAndApply({bool refreshClassSchedule = false}) async {
    return (await _pullAndApplyWithOutcome(
      refreshClassSchedule: refreshClassSchedule,
    )).succeeded;
  }

  Future<_PullApplyOutcome> _pullAndApplyWithOutcome({
    bool refreshClassSchedule = false,
  }) async {
    final String? username = _username;
    if (username == null || _token == null) {
      return const _PullApplyOutcome(false, false);
    }
    if (_pullInProgress) {
      return const _PullApplyOutcome(false, true);
    }
    _pullInProgress = true;
    bool succeeded = false;

    try {
      if (!_peerDevicesLoaded && !await _refreshPeerEvidence()) {
        lastError = 'peer_inventory_unavailable';
        AppLogger.instance.warn(
          'cloud_account: delaying account pull and local push until peer inventory is available',
        );
        await _persistRuntimeStatus();
        return const _PullApplyOutcome(false, true);
      }
      final Map<String, Object?> body = await _post(
        '$_kSyncV2Base/state',
        null,
        method: 'GET',
      );
      await _acceptV2State(body['state'], applyRemote: true);
      await _pullClassSchedule(force: refreshClassSchedule);
      final Map<String, Object?> pulledState = _asStringMap(body['state']);
      _lastPulledRevision = (pulledState['revision'] as num?)?.toInt();
      await _checkPulledTimerConvergence(pulledState);
      lastError = null;
      lastPulledAt = DateTime.now();
      await _persistRuntimeStatus();
      succeeded = true;
    } catch (e, st) {
      lastError = _describeError(e);
      final bool retryable = _isRetryableSyncFailure(e);
      AppLogger.instance.warn('cloud_account: pull failed: $lastError\n$st');
      unawaited(_persistRuntimeStatus());
      _changes.add(null);
      return _PullApplyOutcome(false, retryable);
    } finally {
      _pullInProgress = false;
    }
    _changes.add(null);
    return _PullApplyOutcome(succeeded, false);
  }

  Future<void> _checkPulledTimerConvergence(Map<String, Object?> state) async {
    final TimerEngineRef? ref = _ref;
    if (ref == null) return;
    final Map<String, Object?> snapshot = _asStringMap(state['snapshot']);
    final String ownDeviceId = await MacSyncService.instance.deviceId;
    if ((snapshot['deviceId'] as String?) == ownDeviceId) {
      _pendingMismatchSignature = null;
      _consecutiveMismatchCount = 0;
      return;
    }

    final Map<String, Object?> peerTimer = _asStringMap(snapshot['timer']);
    final Map<String, Object?> localSnapshot = await MacSyncService.instance
        .buildSnapshot(ref);
    final Map<String, Object?> localTimer = _asStringMap(
      localSnapshot['timer'],
    );
    if (peerTimer['mode'] == 'focus' &&
        peerTimer['running'] == true &&
        localTimer['mode'] == 'idle' &&
        localTimer['running'] == false) {
      final HumanInputPresenceService input =
          HumanInputPresenceService.instance;
      final bool verifiedInput = activityInputIsVerified(
        hooksInstalled: input.isInstalled,
        hasObservedGenuineInput: input.hasObservedGenuineInput,
        inputSource: input.lastGenuineInputSource,
      );
      final int pauseThresholdMin = await _settings.getInt(
        SettingsService.kFocusAutoPauseThresholdMin,
        2,
      );
      if (BlueCloudSyncAnalyzer.focusStartWithheldByPresence(
        peer: peerTimer,
        local: localTimer,
        localInputIdleMs: verifiedInput
            ? input.msSinceLastGenuineInput()
            : 1 << 40,
        peerInputIdleMs: MacSyncService.instance.peerActivityAgeMs(),
        thresholdMs: pauseThresholdMin.clamp(1, 60) * 60000,
      )) {
        _pendingMismatchSignature = null;
        _consecutiveMismatchCount = 0;
        final BlueCloudSyncIncident? incident = _latestSyncIncident;
        final bool matchingIncident =
            incident?.differences.contains('mode:focus->idle') == true &&
            incident?.differences.contains('running:true->false') == true;
        if (matchingIncident) {
          _latestSyncIncident = null;
          await _persistSyncRecovery((state['revision'] as num?)?.toInt() ?? 0);
          _changes.add(null);
        }
        AppLogger.instance.info(
          'sync_auto_diagnosis: peer focus start intentionally withheld because no paired device has recent verified input',
        );
        return;
      }
    }
    final BlueCloudSyncAnalysis analysis = BlueCloudSyncAnalyzer.analyze(
      peerTimer,
      localTimer,
    );
    final List<String> differences = analysis.differences;

    if (differences.isEmpty) {
      _pendingMismatchSignature = null;
      _consecutiveMismatchCount = 0;
      if (_latestSyncIncident != null) {
        _latestSyncIncident = null;
        await _persistSyncRecovery((state['revision'] as num?)?.toInt() ?? 0);
        _changes.add(null);
      }
      return;
    }

    final String signature =
        '${snapshot['deviceId']}|${peerTimer['mode']}|${peerTimer['running']}|${differences.map((String d) => d.split(':').first).join(',')}';
    if (_pendingMismatchSignature == signature) {
      _consecutiveMismatchCount++;
    } else {
      _pendingMismatchSignature = signature;
      _consecutiveMismatchCount = 1;
    }
    if (_consecutiveMismatchCount < 2) return;

    final String cause = analysis.cause;
    final BlueCloudSyncIncident incident = BlueCloudSyncIncident(
      detectedAt: DateTime.now(),
      revision: (state['revision'] as num?)?.toInt() ?? 0,
      summary:
          'Blue Cloud pull í›„ì—ë„ ë¡œì»¬ íƒ€ì´ë¨¸ê°€ ì„œë²„ snapshotê³¼ ë‹¤ë¦…ë‹ˆë‹¤.',
      cause: cause,
      differences: differences,
    );
    final bool isNewIncident =
        _latestSyncIncident?.revision != incident.revision ||
        _latestSyncIncident?.cause != incident.cause ||
        _latestSyncIncident?.differences
                .map((String d) => d.split(':').first)
                .join(',') !=
            differences.map((String d) => d.split(':').first).join(',');
    _latestSyncIncident = incident;
    if (isNewIncident) {
      AppLogger.instance.warn(
        'sync_auto_diagnosis: revision=${incident.revision}; $cause; ${differences.join(', ')}',
      );
      await _persistSyncIncident(incident);
      _changes.add(null);
    }
  }

  Future<void> _persistSyncIncident(BlueCloudSyncIncident incident) async {
    try {
      final Directory? logDirectory = await AppLogger.instance.logDirectory;
      if (logDirectory == null) return;
      final File file = File(
        '${logDirectory.parent.path}${Platform.pathSeparator}bluecloud_sync_incident.json',
      );
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'detectedAt': incident.detectedAt.toUtc().toIso8601String(),
          'revision': incident.revision,
          'summary': incident.summary,
          'cause': incident.cause,
          'differences': incident.differences,
        }),
        flush: true,
      );
    } catch (e) {
      AppLogger.instance.warn('sync_auto_diagnosis: report write failed: $e');
    }
  }

  Future<void> _persistSyncRecovery(int revision) async {
    try {
      final Directory? logDirectory = await AppLogger.instance.logDirectory;
      if (logDirectory == null) return;
      final File file = File(
        '${logDirectory.parent.path}${Platform.pathSeparator}bluecloud_sync_incident.json',
      );
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'status': 'resolved',
          'revision': revision,
          'checkedAt': DateTime.now().toUtc().toIso8601String(),
          'differences': <String>[],
        }),
        flush: true,
      );
      AppLogger.instance.info(
        'sync_auto_diagnosis: timer converged at revision $revision',
      );
    } catch (e) {
      AppLogger.instance.warn('sync_auto_diagnosis: recovery write failed: $e');
    }
  }

  Future<void> _loadSyncIncident() async {
    try {
      final Directory? logDirectory = await AppLogger.instance.logDirectory;
      if (logDirectory == null) return;
      final File file = File(
        '${logDirectory.parent.path}${Platform.pathSeparator}bluecloud_sync_incident.json',
      );
      if (!await file.exists()) return;
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      final Map<String, Object?> data = decoded.cast<String, Object?>();
      final Object? checkedRaw = data['detectedAt'];
      final Object? revisionRaw = data['revision'];
      final Object? differencesRaw = data['differences'];
      if (checkedRaw is! String ||
          revisionRaw is! num ||
          data['cause'] is! String ||
          differencesRaw is! List)
        return;
      _latestSyncIncident = BlueCloudSyncIncident(
        detectedAt: DateTime.parse(checkedRaw).toLocal(),
        revision: revisionRaw.toInt(),
        summary: data['summary'] as String? ?? 'ìžë™ ë™ê¸°í™” ì§„ë‹¨ ê¸°ë¡',
        cause: data['cause'] as String,
        differences: differencesRaw.whereType<String>().toList(),
      );
    } catch (e) {
      AppLogger.instance.warn('sync_auto_diagnosis: report read failed: $e');
    }
  }

  Future<void> _acceptV2State(
    Object? rawState, {
    bool applyRemote = false,
    bool ignoreTimerState = false,
  }) async {
    if (rawState is! Map) return;
    final Map<String, Object?> state = rawState.cast<String, Object?>();
    final Object? rawRevision = state['revision'];
    if (rawRevision is! num) return;
    final int revision = rawRevision.toInt();
    _lastCloudRevision = revision;
    if (_revisionInitializedFromServer && revision < _revision) return;
    if (!_revisionInitializedFromServer && revision < _revision) {
      AppLogger.instance.warn(
        'cloud_account_v2: resetting cached revision $_revision to server revision $revision '
        '(revision namespace changed or cache is stale)',
      );
    }
    _revision = revision;
    _revisionInitializedFromServer = true;
    await _settings.setInt(SettingsService.kCloudAccountRev, revision);
    final Object? rawSnapshot = state['snapshot'];
    final String? accountScope = _username;
    if (accountScope != null) {
      if (rawSnapshot is Map) {
        final Map<String, Object?> scheduleSnapshot = rawSnapshot
            .cast<String, Object?>();
        if (scheduleSnapshot['pomodoroSchedules'] != null) {
          await PomodoroScheduleSyncService.instance.applyRemote(
            scheduleSnapshot['pomodoroSchedules'],
            accountScope: accountScope,
          );
        } else {
          await PomodoroScheduleSyncService.instance.initializeIfMissing(
            accountScope: accountScope,
          );
        }
        _scheduleSnapshotHydratedForAccount = accountScope;
      } else if (rawSnapshot == null) {
        await PomodoroScheduleSyncService.instance.initializeIfMissing(
          accountScope: accountScope,
        );
        _scheduleSnapshotHydratedForAccount = accountScope;
      }
    }
    if (!applyRemote) return;
    if (rawSnapshot == null) {
      _accountSettingsRestorePending = false;
      return;
    }
    if (rawSnapshot is! Map) return;
    final Map<String, Object?> snapshot = rawSnapshot.cast<String, Object?>();
    if (!_peerDevicesLoaded && !await _refreshPeerEvidence()) {
      AppLogger.instance.warn(
        'cloud_account_v2: kept account settings restore pending because peer inventory is unavailable',
      );
      return;
    }
    if (_accountSettingsRestorePending) {
      if (snapshot['settings'] is! Map) {
        AppLogger.instance.warn(
          'cloud_account_v2: kept account settings restore pending because the authenticated snapshot has no settings block; local pushes remain deferred',
        );
        return;
      }
      await MacSyncService.instance.applyRemoteSharedSettings(<String, Object?>{
        'authenticatedCloud': true,
        'settings': snapshot['settings'],
      }, preferAccountRestore: true);
      _accountSettingsRestorePending = false;
      AppLogger.instance.info(
        'cloud_account_v2: processed initial authenticated account settings restore at revision $revision',
      );
    }
    _lastCloudDeviceId = snapshot['deviceId'] as String?;
    final String myDeviceId = await MacSyncService.instance.deviceId;
    final String remoteDeviceId = (snapshot['deviceId'] as String?) ?? '';
    if (!mayApplyCloudTimerSnapshot(
      remoteDeviceId: remoteDeviceId,
      localDeviceId: myDeviceId,
      peerInventoryLoaded: _peerDevicesLoaded,
    )) {
      if (remoteDeviceId == myDeviceId) {
        return;
      }
      if (remoteDeviceId.isEmpty) return;
      AppLogger.instance.warn(
        'cloud_account_v2: skipped unverified peer snapshot '
        '(deviceId=$remoteDeviceId, revision=$revision); peer inventory is unavailable',
      );
      return;
    }
    final bool isMacPeer = _knownMacDeviceIds.contains(remoteDeviceId);
    if (isMacPeer) {
      AppLogger.instance.info(
        'cloud_account_v2: accepting Mac timer snapshot as a shared session '
        '(deviceId=$remoteDeviceId, revision=$revision)',
      );
    }
    final Object? rawTimer = snapshot['timer'];
    if (rawTimer is! Map) return;
    final Map<String, Object?> timer = rawTimer.cast<String, Object?>();
    final remoteClock = TimerLogicalClock.fromSnapshot(snapshot);
    _peerTimerStateUnresolved =
        !MacSyncService.isPeerTimerAuthoritativeBeforeLocalStart(
          updatedAtMs: remoteClock.updatedAtMs,
          running: timer['running'] == true,
          startsAtMs: (timer['startsAt'] as num?)?.toInt(),
          endsAtMs: (timer['endsAt'] as num?)?.toInt(),
          nowMs: WorldClockService.instance.now().millisecondsSinceEpoch,
        );
    if (_peerTimerStateUnresolved) {
      AppLogger.instance.warn(
        'cloud_account_v2: peer timer transition is ambiguous; local activity auto-start will wait for a fresh phase snapshot '
        '(revision=$revision, mode=${timer['mode']}, running=${timer['running']}, logicalAt=${remoteClock.updatedAtMs})',
      );
    }
    final Map<String, Object?> flat = <String, Object?>{
      'version': snapshot['version'],
      'deviceId': snapshot['deviceId'],
      'computerPresence': snapshot['computerPresence'],
      'authenticatedCloud': true,
      'settingsUpdatedAt': snapshot['settingsUpdatedAt'],
      'settingsUpdatedBy': snapshot['settingsUpdatedBy'],
      ...timer,
      'updatedAt': remoteClock.updatedAtMs,
      'updatedBy': remoteClock.updatedBy,
      'timerLogicalUpdatedAtMs': remoteClock.updatedAtMs,
      'timerLogicalUpdatedBy': remoteClock.updatedBy,
      'settings': snapshot['settings'],
      'scheduledBreakRules': snapshot['scheduledBreakRules'],
      'durationOverrideRules': snapshot['durationOverrideRules'],
      'tzOffsetMinutes': snapshot['tzOffsetMinutes'],
      'localTimeLabel': snapshot['localTimeLabel'],
      'generatedAt': snapshot['generatedAt'],
    };
    AppLogger.instance.info(
      'cloud_account_v2: applying revision $revision from $remoteDeviceId '
      '(mode=${timer['mode']}, running=${timer['running']})',
    );
    await MacSyncService.instance.handleRemoteFlatState(
      flat,
      source: 'cloud',
      ignoreTimerState: ignoreTimerState || _peerTimerStateUnresolved,
    );
  }

  Future<List<String>> _acknowledgedRequestIds({String? account}) async {
    final String? owner = account ?? _username;
    if (owner == null || owner.isEmpty) return <String>[];
    final String key =
        'cloud.account.diagnosticAckIds.v2.${Uri.encodeComponent(owner)}';
    final String raw = await _settings.getString(key, '[]') ?? '[]';
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<String>().take(100).toList();
      }
    } catch (_) {
      // A corrupt diagnostics cache must never stop normal timer sync.
    }
    return <String>[];
  }

  Future<bool> _acknowledgeRequest(
    String requestId, {
    required String account,
    required int sessionGeneration,
  }) => _withCredentialTransaction<bool>(() async {
    if (requestId.isEmpty ||
        !_isDiagnosticSessionCurrent(account, sessionGeneration)) {
      return false;
    }
    final List<String> ids = await _acknowledgedRequestIds(account: account);
    if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return false;
    if (!ids.contains(requestId)) ids.add(requestId);
    await _settings.setString(
      'cloud.account.diagnosticAckIds.v2.${Uri.encodeComponent(account)}',
      jsonEncode(ids.length > 100 ? ids.sublist(ids.length - 100) : ids),
    );
    return _isDiagnosticSessionCurrent(account, sessionGeneration);
  });

  Map<String, Object?> _accountPresence(Object? rawPresence) =>
      cloudPresenceForAccount(
        rawPresence: rawPresence,
        notBeforeEpochMs: _presenceAccountStartedAtMs,
      );

  Map<String, Object?> _currentAccountPresence(DateTime now) {
    final input = HumanInputPresenceService.instance;
    return _accountPresence(
      buildHumanInputPresenceSnapshot(
        hookInstalled: input.isInstalled,
        hasObservedGenuineInput: input.hasObservedGenuineInput,
        nowEpochMs: now.millisecondsSinceEpoch,
        idleMs: input.msSinceLastGenuineInput(),
        inputSource: input.lastGenuineInputSource,
      ),
    );
  }

  /// Serialize diagnostic and activity heartbeats. A queued body cannot cross
  /// an account switch or silently turn old activity into a new wake signal.
  Future<Map<String, Object?>> _postHeartbeat(
    Map<String, Object?> body, {
    required String? account,
    required int sessionGeneration,
  }) async {
    final previous = _heartbeatRequestQueue;
    final release = Completer<void>();
    _heartbeatRequestQueue = release.future;
    try {
      await previous;
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) {
        throw StateError('cloud_account_changed');
      }
      _lastHeartbeatAttemptAt = WorldClockService.instance.now();
      final response = await _post('$_kSyncV2Base/heartbeat', body);
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) {
        throw StateError('cloud_account_changed');
      }
      final device = body['device'];
      final presence = device is Map ? device['computerPresence'] : null;
      _lastHeartbeatHumanInputAtMs =
          (presence is Map ? presence['lastHumanInputAt'] : null) as int?;
      return response;
    } finally {
      release.complete();
    }
  }

  Future<void> _heartbeatAndDiagnostics() async {
    final TimerEngineRef? ref = _ref;
    if (!isLoggedIn || _token == null || ref == null || _heartbeatInProgress) {
      return;
    }
    _heartbeatInProgress = true;
    final String? account = _username;
    final int sessionGeneration = _accountSessionGeneration;
    try {
      final String deviceId = await MacSyncService.instance.deviceId;
      final Map<String, Object?> snapshot = await MacSyncService.instance
          .buildSnapshot(ref);
      final PackageInfo package = await PackageInfo.fromPlatform();
      final List<String> acknowledgedIds = await _acknowledgedRequestIds(
        account: account,
      );
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      final Map<String, Object?> response = await _postHeartbeat(
        <String, Object?>{
          'device': <String, Object?>{
            'deviceId': deviceId,
            'deviceName': Platform.environment['COMPUTERNAME'] ?? 'Windows PC',
            'platform': 'win32',
            'appVersion': package.version,
            'appBuild': package.buildNumber,
            'syncStatus': lastError == null ? 'active' : 'degraded',
            'lastError': lastError ?? '',
            'timer': snapshot['timer'],
            'computerPresence': _accountPresence(snapshot['computerPresence']),
            'clockCheck': <String, Object?>{
              'checkedAt': DateTime.now().toUtc().toIso8601String(),
              'timezone': DateTime.now().timeZoneName,
              'utcOffsetMin': DateTime.now().timeZoneOffset.inMinutes,
              'ok': true,
            },
          },
          'acknowledgedRequestIds': acknowledgedIds,
        },
        account: account,
        sessionGeneration: sessionGeneration,
      );
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      final Object? rawActions = response['actions'];
      lastHeartbeatAt = DateTime.now();
      // Keep a compact peer verdict on disk so the headless Windows
      // diagnostic can report whether Mac is absent, offline, or writing a
      // snapshot without needing the app UI to be open.
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      await _refreshPeerEvidence();
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      unawaited(_persistRuntimeStatus());
      if (rawActions is List) {
        for (final Object? raw in rawActions) {
          if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
          if (raw is! Map) continue;
          await _handleDiagnosticAction(raw.cast<String, Object?>(), snapshot);
        }
      }
    } catch (e) {
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      lastError = _describeError(e);
      AppLogger.instance.warn('cloud_account_v2: heartbeat failed: $lastError');
      unawaited(_persistRuntimeStatus());
    } finally {
      _heartbeatInProgress = false;
    }
  }

  Future<void> _diagnosticQueue = Future<void>.value();

  Future<void> _handleDiagnosticAction(
    Map<String, Object?> request,
    Map<String, Object?> snapshot,
  ) {
    final String? account = _username;
    final int sessionGeneration = _accountSessionGeneration;
    final Future<void> next = _diagnosticQueue.then(
      (_) => _processDiagnosticAction(
        request,
        snapshot,
        account,
        sessionGeneration,
      ),
    );
    _diagnosticQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _processDiagnosticAction(
    Map<String, Object?> request,
    Map<String, Object?> snapshot,
    String? account,
    int sessionGeneration,
  ) async {
    final String id = request['id'] as String? ?? '';
    final String action = request['action'] as String? ?? '';
    if (id.isEmpty ||
        action.isEmpty ||
        account == null ||
        !_isDiagnosticSessionCurrent(account, sessionGeneration)) {
      return;
    }
    if ((await _acknowledgedRequestIds(account: account)).contains(id) ||
        !_isDiagnosticSessionCurrent(account, sessionGeneration)) {
      return;
    }
    final String key =
        'cloud.diagnostic.journal.v1.${Uri.encodeComponent(account)}';
    try {
      final String rawJournal = await _settings.getString(key, '{}') ?? '{}';
      final Map<String, Object?> journal = (jsonDecode(rawJournal) as Map)
          .cast<String, Object?>();
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      if (!journal.containsKey(id) && journal.length >= 200) return;
      Map<String, Object?>? event;
      if (journal.containsKey(id)) {
        final Object? saved = journal[id];
        if (saved is Map && saved['status'] != 'retryable') {
          event = saved.cast<String, Object?>();
        } else if (saved == null) {
          event = <String, Object?>{
            'id': '$id-result',
            'occurredAt': DateTime.now().toUtc().toIso8601String(),
            'deviceId': await MacSyncService.instance.deviceId,
            'category': 'windows-pomodoro',
            'action': action,
            'outcome': 'interrupted_unknown',
            'details': <String, Object?>{'requestId': id, 'platform': 'win32'},
          };
          if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
        }
      } else {
        journal[id] = <String, Object?>{'status': 'retryable'};
        await _settings.setString(key, jsonEncode(journal));
        if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      }
      if (event == null) {
        String outcome = 'completed';
        try {
          switch (action) {
            case 'force_pull':
              // A diagnostic acknowledgement must follow the actual pull result.
              // A busy or unauthenticated pull returns false, not completion.
              final _PullApplyOutcome pull = await _pullAndApplyWithOutcome(
                refreshClassSchedule: true,
              );
              if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) {
                return;
              }
              if (!pull.succeeded && pull.retryable) {
                journal[id] = <String, Object?>{'status': 'retryable'};
                await _settings.setString(key, jsonEncode(journal));
                return;
              }
              if (!pull.succeeded) outcome = 'failed:pull_not_applied';
              break;
            case 'health_check':
              AppLogger.instance.info(
                'cloud_account_v2: remote health check requested',
              );
              outcome = 'recorded_local_health';
              break;
            case 'clock_check':
              AppLogger.instance.info(
                'cloud_account_v2: remote clock check '
                '(utc=${DateTime.now().toUtc().toIso8601String()}, offset=${DateTime.now().timeZoneOffset.inMinutes})',
              );
              outcome = 'recorded_clock_state';
              break;
            case 'upload_logs':
              await _uploadSanitizedLogTail(
                id,
                account: account,
                sessionGeneration: sessionGeneration,
              );
              if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) {
                return;
              }
              break;
            default:
              outcome = 'ignored_unsupported_action';
              break;
          }
        } catch (e) {
          if (_isRetryableSyncFailure(e)) {
            journal[id] = <String, Object?>{'status': 'retryable'};
            await _settings.setString(key, jsonEncode(journal));
            return;
          }
          outcome = 'failed';
        }
        if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
        event = <String, Object?>{
          'id': '$id-result',
          'occurredAt': DateTime.now().toUtc().toIso8601String(),
          'deviceId': await MacSyncService.instance.deviceId,
          'category': 'windows-pomodoro',
          'action': action,
          'outcome': outcome,
          'details': <String, Object?>{'requestId': id, 'platform': 'win32'},
        };
      }
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      journal[id] = event;
      await _settings.setString(key, jsonEncode(journal));
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      bool received = false;
      try {
        final Map<String, Object?> response = await _post(
          '$_kSyncV2Base/events',
          <String, Object?>{
            'events': <Map<String, Object?>>[event],
          },
        );
        received = response['ok'] == true && response['accepted'] == 1;
      } catch (_) {
        /* Read back ambiguous uploads; do not rerun the action. */
      }
      if (!received &&
          _isDiagnosticSessionCurrent(account, sessionGeneration)) {
        final Map<String, Object?> response = await _post(
          '$_kSyncV2Base/diagnostics',
          null,
          method: 'GET',
        );
        if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
        final Object? events = response['events'];
        final Map<String, Object?> expected = event;
        received =
            response['ok'] == true &&
            events is List &&
            events.any(
              (Object? item) =>
                  item is Map &&
                  item['id'] == expected['id'] &&
                  item['deviceId'] == expected['deviceId'] &&
                  item['action'] == expected['action'] &&
                  item['outcome'] == expected['outcome'],
            );
      }
      if (!received ||
          !_isDiagnosticSessionCurrent(account, sessionGeneration)) {
        return;
      }
      final bool acknowledged = await _acknowledgeRequest(
        id,
        account: account,
        sessionGeneration: sessionGeneration,
      );
      if (!acknowledged ||
          !_isDiagnosticSessionCurrent(account, sessionGeneration)) {
        return;
      }
      journal.remove(id);
      await _settings.setString(key, jsonEncode(journal));
    } catch (_) {
      AppLogger.instance.warn('cloud_account_v2: diagnostic result pending');
    }
  }

  bool _isDiagnosticSessionCurrent(String? account, int sessionGeneration) =>
      account != null &&
      _username == account &&
      _accountSessionGeneration == sessionGeneration;

  Future<void> _uploadSanitizedLogTail(
    String requestId, {
    required String account,
    required int sessionGeneration,
  }) async {
    final List<String> lines = AppLogger.instance.recentLines.reversed
        .take(40)
        .toList()
        .reversed
        .toList();
    final RegExp bearer = RegExp(
      r'(authorization|bearer|token|password)[=: ]+[^ ,;]+',
      caseSensitive: false,
    );
    final RegExp jwt = RegExp(
      r'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+',
    );
    final String deviceId = await MacSyncService.instance.deviceId;
    if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
    final List<Map<String, Object?>> events = <Map<String, Object?>>[];
    for (int i = 0; i < lines.length; i++) {
      final String safe = lines[i]
          .replaceAll(bearer, '[REDACTED]')
          .replaceAll(jwt, '[REDACTED_JWT]');
      events.add(<String, Object?>{
        'id': '$requestId-log-$i',
        'occurredAt': DateTime.now()
            .toUtc()
            .subtract(Duration(milliseconds: lines.length - i))
            .toIso8601String(),
        'deviceId': deviceId,
        'category': 'windows-pomodoro-log',
        'action': 'log_tail',
        'outcome': safe,
        'details': const <String, Object?>{'platform': 'win32'},
      });
    }
    if (events.isNotEmpty) {
      if (!_isDiagnosticSessionCurrent(account, sessionGeneration)) return;
      await _post('$_kSyncV2Base/events', <String, Object?>{'events': events});
    }
  }

  bool _isRetryableSyncFailure(Object error) {
    if (error is _HttpStatusException) {
      return error.locallyDeferred ||
          error.statusCode == 429 ||
          error.statusCode >= 500;
    }
    return error is SocketException ||
        error is TimeoutException ||
        error is HttpException;
  }

  Future<void> _startChangeLoop() async {
    if (_changeLoopRunning || !isLoggedIn) return;
    _changeLoopRunning = true;
    try {
      while (!_disposed && isLoggedIn && _token != null) {
        try {
          final Map<String, Object?> body = await _post(
            '$_kSyncV2Base/changes?afterRevision=$_revision&waitMs=25000',
            null,
            method: 'GET',
          );
          if (body['changed'] == true) {
            await _acceptV2State(body['state'], applyRemote: true);
          } else {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        } catch (e) {
          AppLogger.instance.warn(
            'cloud_account_v2: change stream failed: ${_describeError(e)}',
          );
          // A local cooldown rejection (or an HTTP 429) must not be retried
          // on the old fixed five-second cadence: each rejected request
          // extends the shared backoff and starves all subsequent sync reads.
          // Respect the actual remaining account cooldown, including short
          // intervals, and retain a small floor only for ordinary failures.
          final Duration delay =
              e is _HttpStatusException && e.retryAfter != null
              ? e.retryAfter! > const Duration(seconds: 1)
                    ? e.retryAfter!
                    : const Duration(seconds: 1)
              : const Duration(seconds: 5);
          await Future<void>.delayed(delay);
        }
      }
    } finally {
      _changeLoopRunning = false;
    }
  }

  Future<Map<String, Object?>> _readLocalSettingsSnapshot() async {
    return <String, Object?>{
      'focusDurationSec': await _settings.getInt(
        SettingsService.kFocusDurationSec,
        25 * 60,
      ),
      'breakDurationSec': await _settings.getInt(
        SettingsService.kBreakDurationSec,
        5 * 60,
      ),
      'breakPauseEnabled': await _settings.getBool(
        SettingsService.kBreakPauseEnabled,
        true,
      ),
      'breakStrictLockEnabled': await _settings.getBool(
        SettingsService.kBreakStrictLockEnabled,
        false,
      ),
      'breakLockScheduleEnabled': await _settings.getBool(
        SettingsService.kBreakLockScheduleEnabled,
        false,
      ),
      'breakLockScheduleStartMin': await _settings.getInt(
        SettingsService.kBreakLockScheduleStartMin,
        0,
      ),
      'breakLockScheduleEndMin': await _settings.getInt(
        SettingsService.kBreakLockScheduleEndMin,
        0,
      ),
      'breakLockScheduleDays':
          await _settings.getString(
            SettingsService.kBreakLockScheduleDays,
            '',
          ) ??
          '',
      'scheduledBreakRulesJson':
          await _settings.getString(
            SettingsService.kScheduledBreakRulesJson,
            '',
          ) ??
          '',
    };
  }

  /// Single low-level HTTP call used for auth (`auth: false`, no token
  /// needed yet) and every `/api/cloud-state/...` call (`auth: true`,
  /// default) â€” attaches `Authorization: Bearer <token>`, and on a 401
  /// (expired/rotated token) transparently re-logs-in once with the saved
  /// password and retries before giving up.
  Future<Map<String, Object?>> _post(
    String path,
    Map<String, Object?>? body, {
    String method = 'POST',
    bool auth = true,
    bool isRetryAttempt = false,
    bool allowApplication429 = false,
  }) async {
    final bool budgeted = auth && !path.startsWith('/api/auth/');
    final int requestCredentialEpoch = _accountCredentialEpoch;
    final String? requestToken = auth ? _token : null;
    final String? requestUsername = _username;
    if (budgeted) {
      if (requestToken == null) throw StateError('로그인이 필요함');
      _requestBackoff.useCredential(requestToken, requestCredentialEpoch);
      final Duration remaining = _requestBackoff.remaining();
      if (remaining > Duration.zero) {
        throw _HttpStatusException(
          429,
          'sync_transport_deferred',
          null,
          remaining,
          true,
        );
      }
    }
    final int requestGeneration = _requestBackoff.generation;
    bool requestIsCurrent() =>
        _accountCredentialEpoch == requestCredentialEpoch &&
        _token == requestToken &&
        _username == requestUsername;
    final HttpClient client = HttpClient();
    try {
      late final HttpClientRequest req;
      try {
        req = await client
            .openUrl(method, Uri.parse('$_kAccountApiUrl$path'))
            .timeout(const Duration(seconds: 35));
      } on SocketException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      } on TimeoutException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      } on HttpException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      }
      if (auth && !requestIsCurrent()) {
        throw StateError('cloud_account_changed');
      }
      req.headers.contentType = ContentType.json;
      req.headers.set('x-cloud-app', _kCloudAppHeader);
      if (auth) {
        if (requestToken == null) throw StateError('ë¡œê·¸ì¸ì´ í•„ìš”í•¨');
        req.headers.set('authorization', 'Bearer $requestToken');
      }
      if (body != null) req.write(jsonEncode(body));
      late final HttpClientResponse res;
      try {
        res = await req.close().timeout(const Duration(seconds: 35));
      } on SocketException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      } on TimeoutException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      } on HttpException {
        if (budgeted && requestIsCurrent()) _requestBackoff.failed();
        rethrow;
      }
      if (auth && !requestIsCurrent()) {
        throw StateError('cloud_account_changed');
      }
      final String? retryAfter = res.headers.value(
        HttpHeaders.retryAfterHeader,
      );
      if (budgeted &&
          requestIsCurrent() &&
          ((res.statusCode == 429 && !allowApplication429) ||
              res.statusCode >= 500)) {
        _requestBackoff.failed(retryAfter: retryAfter);
      }
      final bool responseBackedOff =
          budgeted &&
          ((res.statusCode == 429 && !allowApplication429) ||
              res.statusCode >= 500);
      late final String raw;
      try {
        raw = await res
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 35));
      } on SocketException {
        if (budgeted && !responseBackedOff && requestIsCurrent()) {
          _requestBackoff.failed();
        }
        rethrow;
      } on TimeoutException {
        if (budgeted && !responseBackedOff && requestIsCurrent()) {
          _requestBackoff.failed();
        }
        rethrow;
      } on HttpException {
        if (budgeted && !responseBackedOff && requestIsCurrent()) {
          _requestBackoff.failed();
        }
        rethrow;
      }
      if (auth && !requestIsCurrent()) {
        throw StateError('cloud_account_changed');
      }

      if (auth && res.statusCode == 401 && !isRetryAttempt) {
        final int? reauthenticatedEpoch = await _reLoginWithSavedPassword(
          expectedCredentialEpoch: requestCredentialEpoch,
        );
        if (reauthenticatedEpoch != null) {
          if (_username != requestUsername ||
              _accountCredentialEpoch != reauthenticatedEpoch) {
            throw StateError('cloud_account_changed');
          }
          return await _post(
            path,
            body,
            method: method,
            auth: auth,
            isRetryAttempt: true,
            allowApplication429: allowApplication429,
          );
        }
      }

      // Decode only after the status check â€” a non-2xx response (e.g. a
      // Render cold-start error page) is often plain text/HTML, not JSON.
      // Parsing it first threw a raw FormatException that leaked to the
      // user instead of a readable "HTTP 404"-style message (found
      // 2026-08-22 against the old Worker â€” same class of bug, same fix).
      if (res.statusCode < 200 || res.statusCode >= 300) {
        String message = 'HTTP ${res.statusCode}';
        Map<String, Object?>? errorBody;
        try {
          final Object? decoded = raw.isEmpty ? null : jsonDecode(raw);
          if (decoded is Map) errorBody = decoded.cast<String, Object?>();
          if (decoded is Map && decoded['message'] is String) {
            message = decoded['message'] as String;
          } else if (decoded is Map && decoded['error'] is String) {
            message = decoded['error'] as String;
          }
        } catch (_) {
          // Body wasn't JSON â€” keep the HTTP-status message above.
        }
        if (allowApplication429 && res.statusCode == 429) {
          return <String, Object?>{...?errorBody, 'ok': false};
        }
        final bool backedOffStatus =
            budgeted &&
            ((res.statusCode == 429 && !allowApplication429) ||
                res.statusCode >= 500);
        final Duration? retryDelay = backedOffStatus
            ? _requestBackoff.remaining()
            : retryAfter == null
            ? null
            : _retryAfterDuration(retryAfter, DateTime.now());
        throw _HttpStatusException(
          res.statusCode,
          message,
          errorBody,
          retryDelay,
        );
      }
      final Object? decoded = raw.isEmpty ? null : jsonDecode(raw);
      final Map<String, Object?> result = decoded is Map<String, Object?>
          ? decoded
          : <String, Object?>{};
      if (auth && !requestIsCurrent()) {
        throw StateError('cloud_account_changed');
      }
      if (budgeted &&
          ((res.statusCode >= 200 && res.statusCode < 300) ||
              (allowApplication429 && res.statusCode == 429))) {
        _requestBackoff.succeeded(requestGeneration);
      }
      return result;
    } finally {
      client.close(force: true);
    }
  }

  /// Reserves one daily save allowance shared across Mac and Windows.
  /// The server applies the account scope and KST day boundary.
  Future<Map<String, Object?>> consumeSaveUnlockQuota() async {
    final String deviceId = await MacSyncService.instance.deviceId;
    return _post('/api/pomodoro-save-unlock/consume', <String, Object?>{
      'deviceId': deviceId,
      'commandId': _uuid.v4(),
    }, allowApplication429: true);
  }

  Future<Map<String, Object?>> getSaveUnlockQuota() async {
    final Map<String, Object?> quota = await _post(
      '/api/pomodoro-save-unlock/status',
      null,
      method: 'GET',
    );
    return <String, Object?>{...quota, 'ok': true};
  }

  Future<Map<String, Object?>> fetchFeedbackQuota(String deviceId) async {
    return _post(
      '/api/feedback/quota?deviceId=${Uri.encodeQueryComponent(deviceId)}',
      null,
      method: 'GET',
      auth: isLoggedIn && _token != null,
    );
  }

  Future<Map<String, Object?>> submitFeedback(
    Map<String, Object?> payload,
  ) async {
    return _post(
      '/api/feedback/submit',
      payload,
      auth: isLoggedIn && _token != null,
    );
  }

  String _describeError(Object e) {
    if (e is _HttpStatusException) return e.message;
    if (e is StateError) return e.message;
    if (e is TimeoutException) return 'ì„œë²„ ì‘ë‹µ ì—†ìŒ (íƒ€ìž„ì•„ì›ƒ)';
    if (e is SocketException) return 'ì„œë²„ì— ì—°ê²°í•  ìˆ˜ ì—†ìŒ';
    return e.toString();
  }

  Duration? _retryAfterDuration(String raw, DateTime now) {
    final double? seconds = double.tryParse(raw.trim());
    if (seconds != null && seconds.isFinite && seconds > 0) {
      final Duration delay = Duration(
        milliseconds: seconds >= 300 ? 300000 : (seconds * 1000).round(),
      );
      return delay > const Duration(minutes: 5)
          ? const Duration(minutes: 5)
          : delay;
    }
    try {
      final Duration delay = HttpDate.parse(
        raw,
      ).toUtc().difference(now.toUtc());
      if (delay.isNegative) return Duration.zero;
      return delay > const Duration(minutes: 5)
          ? const Duration(minutes: 5)
          : delay;
    } on HttpException {
      return null;
    }
  }
}

class _HttpStatusException implements Exception {
  const _HttpStatusException(
    this.statusCode,
    this.message, [
    this.body,
    this.retryAfter,
    this.locallyDeferred = false,
  ]);
  final int statusCode;
  final String message;
  final Map<String, Object?>? body;
  final Duration? retryAfter;
  final bool locallyDeferred;

  @override
  String toString() => 'HTTP $statusCode';
}
