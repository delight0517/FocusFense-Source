import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/duration_override_rule.dart';
import '../models/no_lock_slot.dart';
import '../models/scheduled_break_rule.dart';
import 'app_logger.dart';
import 'activity_focus_starter.dart';
import 'app_settings_controller.dart';
import 'human_input_presence_service.dart';
import 'shared_presence_policy.dart';
import 'duration_override_service.dart';
import 'session_duration_controller.dart';
import 'session_repository.dart';
import 'no_lock_schedule_service.dart';
import 'scheduled_break_service.dart';
import 'settings_service.dart';
import 'schedule_audit_service.dart';
import 'mac_lock_window_service.dart';
import 'sync_channel_drift_logger.dart';
import 'time_override_service.dart';
import 'time_sync_health_service.dart';
import 'timer_engine.dart';
import 'timer_logical_clock.dart';
import 'lock_exception_service.dart';
import 'class_lock_preparation_service.dart';
import 'wifi_sync_service.dart';
import 'world_clock_service.dart';

const Uuid _uuid = Uuid();

/// Real push/pull sync against the Mac app's local API server — schema
/// confirmed directly from the Mac project's actual source
/// (`pomodoro/server/pomodoro-api.js` + `pomodoro/main/main.js`), not
/// guessed. See MAC_SYNC_HANDOFF.md for the full writeup.
///
/// Push: `POST /event` with `{type:'snapshot', source:'windows', snapshot}`
/// — this is exactly what the Mac app itself sends, so the server's
/// `mergeSnapshot` ingests it correctly.
///
/// Pull: `GET /state` returns the server's OWN internal state object,
/// which is FLAT (mode/running/startsAt/endsAt/updatedAt/updatedBy at the
/// top level) — a different shape than the nested "snapshot" both apps
/// push. (This mismatch was actually a live bug in the Mac app's own pull
/// path — isRemoteNewer/applySnapshot expected a nested `remote.timer`
/// that the flat /state response never had, so a pushed snapshot never
/// actually got pulled back on the Mac side either. Fixed there too, see
/// `normalizeApiState` added to main.js.) [normalizeState] here does the
/// same normalization for the Windows side.
///
/// Applying a pulled remote state to the LOCAL timer (starting/stopping
/// sessions to mirror another device) is gated behind
/// [SettingsService.kSyncMirrorRemoteEnabled], on by default after the user's
/// explicit request to keep Mac and Windows timers synchronized — this
/// couldn't be end-to-end tested against a live Mac server in this
/// environment, so auto-driving the local timer (which can also trigger
/// lock-computer mode) from unverified remote data is opt-in only until
/// confirmed working. Push, and the pulled-state visibility/logging,
/// work unconditionally.
class MacSyncService {
  MacSyncService._();
  static final MacSyncService instance = MacSyncService._();

  /// Bump this (and the Mac side's `version` field, and
  /// MAC_SYNC_HANDOFF.md) together whenever the snapshot/state shape
  /// changes — see the drift guard in [pullOnce].
  static const int kSchemaVersion = 1;

  static const Duration kPollInterval = Duration(
    seconds: 45,
  ); // matches Mac's SYNC_POLL_MS
  static const Duration kPushDebounce = Duration(
    milliseconds: 700,
  ); // matches Mac's SYNC_WRITE_DEBOUNCE_MS
  // @incident 2026-08-03: how old a remote `updatedAt` can be (either
  // direction — clock skew or a stale cache replay after a long disconnect)
  // before this device refuses to mirror it into a real local session start.
  // See `_handleRemoteState`'s doc for the incident this guards against.
  static const Duration kMaxRemoteStalenessForMirror = Duration(minutes: 5);

  /// Whether a snapshot that FAILED the [kMaxRemoteStalenessForMirror] age
  /// check is nonetheless a genuinely live session that should still be
  /// mirrored.
  ///
  /// @incident 2026-08-31 ("맥과 윈도우가 약 5분 정도 차이가 나"): the age check
  /// alone cannot tell "replayed stale data" from "a session that has simply
  /// been running for a while", because a peer does not rewrite `updatedAt`
  /// while a session runs — the Mac's snapshot had `startsAt == updatedAt ==
  /// 11:14:38` and never moved. So once a peer's session passed the 5-minute
  /// threshold it was permanently classified as "stuck/dead", Windows started
  /// its own session instead of mirroring, and the two clocks ended up exactly
  /// the threshold apart. Measured: Mac 11:14:38-12:04:38 vs Windows
  /// 11:20:24-12:10:24, a 345s gap, with the log stating the reason outright
  /// ("remote reports running (focus) but its updatedAt is 5.8min stale —
  /// treating as a stuck/dead remote session").
  ///
  /// The discriminator is the session's OWN window rather than its age: a
  /// replayed day-old snapshot has an `endsAt` in the past, while a live
  /// session's `endsAt` is still ahead. This therefore keeps the original
  /// protection (2026-08-03/08-10 incidents — never start a session or engage
  /// a lock on replayed or clock-skewed data) and only stops rejecting peers
  /// that are demonstrably still mid-session.
  static bool isLiveRunningRemoteSession({
    required bool running,
    required int? startsAtMs,
    required int? endsAtMs,
    required int nowMs,
  }) {
    if (!running || startsAtMs == null || endsAtMs == null) return false;
    if (endsAtMs <= startsAtMs) return false; // 앞뒤가 안 맞는 구간은 신뢰하지 않는다
    // 아직 끝나지 않았고, 미래에 시작한다고 우기지도 않는 구간만 살아있다고 본다.
    const int skewToleranceMs = 2 * 60 * 1000;
    if (endsAtMs <= nowMs) return false;
    if (startsAtMs > nowMs + skewToleranceMs) return false;
    return true;
  }

  /// Local activity must not create a competing timer when the peer's last
  /// phase is ambiguous. A fresh logical transition is authoritative; an old
  /// running phase is authoritative only while its concrete session window
  /// still has time left. Heartbeat revisions never refresh this decision.
  static bool isPeerTimerAuthoritativeBeforeLocalStart({
    required int updatedAtMs,
    required bool running,
    required int? startsAtMs,
    required int? endsAtMs,
    required int nowMs,
  }) {
    const int skewToleranceMs = 2 * 60 * 1000;
    if (!running) {
      // An idle peer is authoritative as long as its timestamp is not in the far future.
      // An idle phase that began minutes or hours ago means the peer is definitely inactive,
      // and must never veto local activity auto-start.
      return updatedAtMs <= nowMs + skewToleranceMs;
    }
    if (startsAtMs == null || updatedAtMs <= 0) return false;
    final bool logicalClockMatchesSession =
        updatedAtMs >= startsAtMs - skewToleranceMs &&
        updatedAtMs <= nowMs + skewToleranceMs;
    return logicalClockMatchesSession &&
        isLiveRunningRemoteSession(
          running: true,
          startsAtMs: startsAtMs,
          endsAtMs: endsAtMs,
          nowMs: nowMs,
        );
  }

  /// Some peers leave `endsAt` behind while their local countdown keeps
  /// running. Accept an explicit running focus phase while its start remains
  /// inside the maximum focus window; old cache replays are still rejected.
  static bool isPlausibleRunningRemoteFocus({
    required String mode,
    required bool running,
    required int? startsAtMs,
    required int nowMs,
  }) {
    if (!running || mode != 'focus' || startsAtMs == null) return false;
    const int skewToleranceMs = 2 * 60 * 1000;
    const int maxFocusAgeMs = 3 * 60 * 60 * 1000;
    if (startsAtMs > nowMs + skewToleranceMs ||
        startsAtMs < nowMs - maxFocusAgeMs) {
      return false;
    }
    // Deliberately don't validate endsAt here: this fallback exists for a
    // peer that still says it is running while its cached deadline is stale
    // or malformed. applyRemoteFlatState drops that deadline and uses the
    // local configured focus length instead.
    return true;
  }

  static bool shouldSkipOwnTimerEcho({
    required bool isOwnEcho,
    required bool localIsIdle,
    required String remoteMode,
    required bool remoteRunning,
    required int? startsAtMs,
    required int nowMs,
  }) {
    if (!isOwnEcho) return false;
    // A remote copy of our own still-running focus phase must repair local
    // state if this device lost the session (e.g. idle reset/restart).
    if (localIsIdle &&
        isPlausibleRunningRemoteFocus(
          mode: remoteMode,
          running: remoteRunning,
          startsAtMs: startsAtMs,
          nowMs: nowMs,
        )) {
      return false;
    }
    return true;
  }

  /// A duplicate event may still need to repair a local state that has
  /// diverged since its first delivery. Include a recent, explicitly paused
  /// focus/break session here; it is not "live-running", but its pause state
  /// is authoritative for this device while the event is fresh.
  static bool isRecoverableRemoteSession({
    required String mode,
    required bool running,
    required int? startsAtMs,
    required int? endsAtMs,
    required int? updatedAtMs,
    required int nowMs,
  }) {
    if (running) {
      return isLiveRunningRemoteSession(
            running: true,
            startsAtMs: startsAtMs,
            endsAtMs: endsAtMs,
            nowMs: nowMs,
          ) ||
          isPlausibleRunningRemoteFocus(
            mode: mode,
            running: true,
            startsAtMs: startsAtMs,
            nowMs: nowMs,
          );
    }
    if ((mode != 'focus' && mode != 'break' && mode != 'longBreak') ||
        startsAtMs == null ||
        updatedAtMs == null) {
      return false;
    }
    if ((nowMs - updatedAtMs).abs() >
        kMaxRemoteStalenessForMirror.inMilliseconds) {
      return false;
    }
    const int skewToleranceMs = 2 * 60 * 1000;
    if (startsAtMs > nowMs + skewToleranceMs ||
        startsAtMs < nowMs - const Duration(hours: 6).inMilliseconds) {
      return false;
    }
    if (endsAtMs != null &&
        (endsAtMs <= startsAtMs ||
            endsAtMs - startsAtMs > const Duration(hours: 6).inMilliseconds)) {
      return false;
    }
    return true;
  }

  static bool hasSameSessionStart(DateTime? localStart, int? remoteStartMs) =>
      localStart != null &&
      remoteStartMs != null &&
      (localStart.millisecondsSinceEpoch - remoteStartMs).abs() <= 2000;

  /// RiseSync wake protection is a local safety deadline, not an ordinary
  /// Pomodoro break. A peer's shorter break or later idle/focus snapshot must
  /// not shorten or cancel it while that labeled local break is still active.
  static bool shouldPreserveLocalWakeProtection({
    required TimerPhase localPhase,
    required String? localBlockReasonLabel,
    required int localRemainingSec,
  }) =>
      localPhase == TimerPhase.breakRunning &&
      localBlockReasonLabel == '기상 이후 컴퓨터 차단' &&
      localRemainingSec > 0;

  final SettingsService _settings = SettingsService.instance;
  Timer? _pollTimer;
  Timer? _pushDebounceTimer;
  TimerEngineRef? _timerEngineRef;
  ProviderContainer? _container;
  bool _pushInFlight = false;
  int _streamGeneration = 0;
  // 2026-08-06 (mirrors Mac's `startApiStream()` optimization, per
  // `2026-08-06_windows-not-following-mac-plus-stream-based-sync.md`):
  // true while the /stream connection is actually live. [pullOnce]'s 45s
  // timer skips its GET while this is true — the stream already delivers
  // every state change in real time, so polling on top of it is redundant
  // API traffic. Reset false the moment the stream drops so the 45s poll
  // immediately resumes as the safety net it's documented to be.
  bool _streamConnected = false;
  // Serializes every applyRemoteMode() call (Wi-Fi pull, Wi-Fi stream,
  // iCloud poll all funnel through it) — see applyRemoteMode's 2026-07-31
  // incident doc for why concurrent calls could otherwise both read a
  // stale currentPhase() and double-start the same session.
  Future<void> _applyRemoteModeQueue = Future<void>.value();
  int? _peerLastHumanInputAtMs;
  String? _peerPresenceDeviceId;
  DateTime? _lastPresenceRejectionLogAt;

  Map<String, Object?> get presenceDiagnostics => <String, Object?>{
    'peerDeviceId': _peerPresenceDeviceId,
    'peerInputAgeMs': peerActivityAgeMs(),
    'peerEvidence': _peerLastHumanInputAtMs == null
        ? 'unavailable'
        : 'verified-input',
    'runningTimerCountsAsPresence': false,
  };

  /// True while a push/pull HTTP round-trip to the Mac sync server is in
  /// progress — [AppUpdateService] checks this before self-restarting into
  /// a newer local build, so an in-flight sync is never cut off mid-request.
  bool get isSyncInFlight => _pushInFlight;

  Future<String> get _deviceId async => deviceId;

  /// Age of the paired device's latest genuine input. The stored wall-clock
  /// sample naturally expires, so an offline peer cannot keep focus alive.
  int? peerActivityAgeMs({int? nowEpochMs}) {
    final int? lastInputAtMs = _peerLastHumanInputAtMs;
    if (lastInputAtMs == null || _peerPresenceDeviceId == null) return null;
    final int now =
        nowEpochMs ?? WorldClockService.instance.now().millisecondsSinceEpoch;
    if (lastInputAtMs > now + SharedPresencePolicy.maxFutureSkewMs) return null;
    return (now - lastInputAtMs).clamp(0, 1 << 62);
  }

  void recordPeerPresence(Map<String, Object?> flat, String localDeviceId) {
    final String peerId = (flat['deviceId'] as String?) ?? '';
    if (peerId.isEmpty || peerId == localDeviceId) return;
    final int now = WorldClockService.instance.now().millisecondsSinceEpoch;
    final int? age = SharedPresencePolicy.peerIdleMs(
      rawPresence: flat['computerPresence'],
      nowEpochMs: now,
      localDeviceId: localDeviceId,
      peerDeviceId: peerId,
    );
    // A timer/heartbeat can run unattended. Only input evidence may advance
    // the presence clock; receiving the same running timer must not renew it.
    _peerPresenceDeviceId = peerId;
    _peerLastHumanInputAtMs = age == null ? null : now - age;
  }

  /// Shared across every sync channel (Wi-Fi HTTP, iCloud Drive files, …) —
  /// see [IcloudSyncService], which reuses this same device identity so a
  /// Mac app sees one consistent Windows device across both.
  Future<String> get deviceId async {
    final String? existing = await _settings.getString(
      SettingsService.kSyncDeviceId,
    );
    if (existing != null && existing.isNotEmpty) return existing;
    final String id = _uuid.v4();
    await _settings.setString(SettingsService.kSyncDeviceId, id);
    return id;
  }

  /// Call once at startup, passing a way to read/drive the timer engine
  /// without this service depending on Riverpod directly.
  /// True while the local-network (Wi-Fi) transport is in use. Retired
  /// 2026-09-03 on the user's explicit instruction ("와이파이를 쓰는 구조와
  /// 아이클라우드 쓰는 방법은 버리고 ... 동기화를 블루클라우드 방식으로") — the
  /// Cloudflare worker channel ([CloudAccountService]) is now the ONLY
  /// transport, so the two devices no longer have to be on the same subnet.
  ///
  /// This class stays very much alive: it still owns the snapshot builder,
  /// the device identity, and the entire receive/apply pipeline that the
  /// cloud channel funnels through. Only the HTTP polling/streaming to the
  /// Mac's LAN server is switched off.
  bool wifiChannelEnabled = false;

  void start(TimerEngineRef ref, ProviderContainer container) {
    _timerEngineRef = ref;
    _container = container;
    _pollTimer?.cancel();
    if (!wifiChannelEnabled) {
      AppLogger.instance.info(
        'mac_sync: Wi-Fi(LAN) channel disabled — cloud account is the sync transport',
      );
      return;
    }
    _pollTimer = Timer.periodic(kPollInterval, (_) => pullOnce());
    unawaited(pullOnce());
    unawaited(_runStreamLoop());
    unawaited(_runAutoConnectLoop());
  }

  void stop() {
    _streamGeneration++;
    _streamConnected = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = null;
  }

  /// "현재 와이파이 사용하기" 버튼 없이도 자동으로: 저장된 서버가 죽었거나
  /// (Mac IP가 바뀌었거나) 애초에 한 번도 연결 안 해봤으면, 백그라운드에서
  /// 주기적으로 서브넷을 다시 스캔해서 찾아지면 바로 저장. 이미 연결돼 있으면
  /// (health check 통과) 아무것도 안 하고 다음 라운드까지 대기 — 매번 254개
  /// 호스트를 다시 스캔하지 않도록.
  ///
  /// @incident 2026-08-21: 사용자가 "왜 15분 넘게 맥이랑 따로따로 가냐"고
  /// 신고. `scripts/diagnose_sync.ps1`로 실측한 원인 — 이 루프가 5분에 한 번만
  /// 돌아서, 저장된 Mac 주소가 이 서브넷에서 사라진 순간(예: 다른 네트워크로
  /// 이동, 앱 재시작으로 IP 변경) 최악의 경우 재탐지까지 거의 5분을 그냥
  /// 흘려보냈다(그 사이 스트림/풀 루프는 죽은 캐시 주소로 계속 실패만 반복).
  /// 연결이 안 됐을 때만 주기를 60초로 좁힌다 — `WifiSyncService.discoverAndSave`의
  /// `AnomalyGuardService.checkRate('wifi_subnet_scan', maxCalls:5, window:5분)`가
  /// 원래 "5분에 5번까지는 정상"으로 잡아둔 상한과 정확히 맞아떨어지는 값이라,
  /// 이상 탐지 알림 스팸 없이 재탐지 속도만 5배 빨라진다. 일단 연결되면 원래
  /// 대로 5분 주기로 돌아가 불필요한 스캔을 반복하지 않는다.
  Future<void> _runAutoConnectLoop() async {
    final int generation = _streamGeneration;
    while (generation == _streamGeneration) {
      Duration nextDelay = const Duration(minutes: 5);
      try {
        final String? base = await WifiSyncService.instance.ensureConnected();
        if (base != null) {
          AppLogger.instance.info('mac_sync: auto-connect OK ($base)');
        } else {
          AppLogger.instance.info(
            'mac_sync: auto-connect — no server on this subnet, retrying in 60s',
          );
          nextDelay = const Duration(seconds: 60);
        }
      } catch (e) {
        AppLogger.instance.warn('mac_sync: auto-connect attempt failed: $e');
        nextDelay = const Duration(seconds: 60);
      }
      await Future<void>.delayed(nextDelay);
    }
  }

  /// Debounced push — call this from anywhere local state changes (timer
  /// phase transitions, duration setting changes). Matches the Mac app's
  /// own SYNC_WRITE_DEBOUNCE_MS pattern so rapid local changes coalesce
  /// into one push instead of one per keystroke/tick.
  void schedulePush() {
    _pushDebounceTimer?.cancel();
    _pushDebounceTimer = Timer(kPushDebounce, () => unawaited(pushOnce()));
  }

  Future<void> pushOnce() async {
    if (!wifiChannelEnabled) {
      return; // retired transport — see [wifiChannelEnabled]
    }
    final String? base = await WifiSyncService.instance.savedApiBaseUrl;
    if (base == null) return;
    final TimerEngineRef? ref = _timerEngineRef;
    if (ref == null) return;

    final Map<String, Object?> snapshot = await buildSnapshot(ref);
    _pushInFlight = true;
    try {
      final HttpClient client = HttpClient();
      try {
        final HttpClientRequest req = await client
            .postUrl(Uri.parse('$base/event'))
            .timeout(const Duration(seconds: 3));
        await _applyAuthHeaders(req);
        req.headers.contentType = ContentType.json;
        req.write(
          jsonEncode(<String, Object?>{
            'type': 'snapshot',
            'source': 'windows',
            'snapshot': snapshot,
          }),
        );
        final HttpClientResponse resp = await req.close().timeout(
          const Duration(seconds: 3),
        );
        await resp.drain<void>();
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          // NOTE: was `snapshot['timer'].runtimeType == Map`, which is never
          // true (the runtime type is a concrete Map implementation, not
          // literally `Map`) -- silently logged "mode=?" on every single
          // push. Read the field directly instead of type-checking it.
          final Object? timerField = snapshot['timer'];
          final String mode = timerField is Map ? '${timerField['mode']}' : '?';
          final bool running =
              timerField is Map && timerField['running'] == true;
          if (timerField is Map) {
            SyncChannelDriftLogger.instance.recordPush(
              channel: 'api',
              mode: mode,
              running: running,
            );
          }
          AppLogger.instance.info('mac_sync: pushed snapshot (mode=$mode)');
        } else {
          AppLogger.instance.warn('mac_sync: push got HTTP ${resp.statusCode}');
        }
      } finally {
        client.close(force: true);
        _pushInFlight = false;
      }
    } catch (e) {
      AppLogger.instance.warn('mac_sync: push failed: $e');
    }
  }

  /// The 45s safety-net poll — [_runStreamLoop]'s `/stream` subscription is
  /// the primary path now, but this stays as a fallback in case the stream
  /// is down, unsupported by an older Mac build, or silently stalled.
  Future<void> pullOnce() async {
    if (_streamConnected) return; // stream already delivering real-time updates
    final String? base = await WifiSyncService.instance.savedApiBaseUrl;
    if (base == null) return;
    final Map<String, Object?>? flat = await _fetchFlatState(
      base,
      path: '/state',
      label: 'pull',
    );
    if (flat == null) return;
    await _handleRemoteState(flat, source: 'pull');
  }

  /// Read-only fetch for diagnostics ("동기화 상태를 실제로 확인" — 2026-08-06
  /// user request) — unlike [pullOnce], never calls [_handleRemoteState], so
  /// it can never mirror/apply anything locally. Just answers "what does the
  /// Mac's server say its own state is, right now" for
  /// [SelfCheckService] to compare against the local session.
  Future<Map<String, Object?>?> fetchRemoteStateSnapshot() async {
    final String? base = await WifiSyncService.instance.savedApiBaseUrl;
    if (base == null) return null;
    return _fetchFlatState(base, path: '/state', label: 'diagnostic');
  }

  Future<void> _runStreamLoop() async {
    final int generation = ++_streamGeneration;
    Duration backoff = const Duration(seconds: 1);
    while (generation == _streamGeneration) {
      final String? base = await WifiSyncService.instance.savedApiBaseUrl;
      if (base == null) {
        await Future<void>.delayed(const Duration(seconds: 10));
        continue;
      }

      try {
        final bool connected = await _consumeStateStream(base, generation);
        if (connected) {
          backoff = const Duration(seconds: 1);
        }
      } catch (e) {
        AppLogger.instance.warn('mac_sync: stream failed: $e');
      }

      if (generation != _streamGeneration) break;
      await Future<void>.delayed(backoff);
      final int nextSeconds = (backoff.inSeconds * 2).clamp(1, 5);
      backoff = Duration(seconds: nextSeconds);
    }
  }

  Future<bool> _consumeStateStream(String base, int generation) async {
    final HttpClient client = HttpClient();
    try {
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('$base/stream'))
          .timeout(const Duration(seconds: 5));
      await _applyAuthHeaders(req);
      final HttpClientResponse resp = await req.close().timeout(
        const Duration(seconds: 5),
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        AppLogger.instance.warn('mac_sync: stream got HTTP ${resp.statusCode}');
        return false;
      }

      AppLogger.instance.info('mac_sync: connected to /stream');
      _streamConnected = true;
      final Stream<String> lines = resp
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      final List<String> dataLines = <String>[];
      await for (final String line in lines) {
        if (generation != _streamGeneration) break;
        if (line.startsWith(':')) continue;
        if (line.isEmpty) {
          await _flushStreamEvent(dataLines);
          dataLines.clear();
          continue;
        }
        if (line.startsWith('data:')) {
          final String chunk = line.substring(5);
          dataLines.add(chunk.startsWith(' ') ? chunk.substring(1) : chunk);
        }
      }
      await _flushStreamEvent(dataLines);
      return true;
    } finally {
      _streamConnected = false;
      client.close(force: true);
    }
  }

  Future<void> _flushStreamEvent(List<String> dataLines) async {
    if (dataLines.isEmpty) return;
    final String payload = dataLines.join('\n');
    try {
      final Object? decoded = jsonDecode(payload);
      if (decoded is! Map<String, Object?>) {
        AppLogger.instance.warn('mac_sync: stream event was not a JSON object');
        return;
      }
      await _handleRemoteState(decoded, source: 'stream');
    } catch (e) {
      AppLogger.instance.warn('mac_sync: failed to parse stream event: $e');
    }
  }

  Future<void> _handleRemoteState(
    Map<String, Object?> flat, {
    required String source,
    bool ignoreTimerState = false,
  }) async {
    final int remoteVersion = (flat['version'] as num?)?.toInt() ?? 1;
    if (remoteVersion != kSchemaVersion) {
      AppLogger.instance.warn(
        'mac_sync: remote schema version $remoteVersion != ours $kSchemaVersion — '
        'the two apps may have drifted out of sync with MAC_SYNC_HANDOFF.md. Proceeding cautiously.',
      );
    }

    final remoteClock = TimerLogicalClock.fromSnapshot(flat);
    final int remoteUpdatedAt = remoteClock.updatedAtMs;
    final String remoteUpdatedBy = remoteClock.updatedBy;
    final String myDeviceId = await _deviceId;
    final int? remoteStartsAtMs = (flat['startsAt'] as num?)?.toInt();

    // @incident 2026-08-23 ("포모도로 타이머가 맥과 일치하지 않아"): ReportHubApp
    // (iOS, added 2026-08-22 via CloudAccountService) is documented as a
    // *read-only* stats viewer — it's expected to read this app's cloud-account
    // slot to show Windows pomodoro stats on the phone, never to control the
    // actual session. But diagnose_sync.ps1 logs showed this exact LAN
    // mac_sync channel receiving repeated `mode=break, running=false` writes
    // with `updatedBy=reporthub-ios-<id>`, which this app then mirrored as if
    // it came from the legitimate Mac peer — flipping a real Windows focus
    // session to break/stopped because an unrelated phone app touched the
    // same server. Before this fix, the only origin check was "not literally
    // my own deviceId" (below), which accepts state-control writes from any
    // device, including ones that were only ever supposed to read. Reject
    // anything from a non-peer identity before it can affect the real
    // session state (still lets it through the identity log above for
    // diagnosis, just skips every apply* call below).
    if (remoteUpdatedBy.toLowerCase().startsWith('reporthub')) {
      AppLogger.instance.warn(
        'mac_sync: ignoring session-state write from non-peer device '
        '(updatedBy=$remoteUpdatedBy, mode=${flat['mode']}, running=${flat['running']}) — '
        'ReportHubApp is read-only and must not control the timer',
      );
      return;
    }

    // Presence changes independently of the logical timer phase timestamp.
    recordPeerPresence(flat, myDeviceId);

    // "지금 동기화 안된다" 신고의 첫 체크 포인트 — 이 한 줄만 grep하면 지연이 네트워크 왕복
    // 때문인지(값이 작음) 두 기기 시계가 안 맞아서인지(값이 초 단위로 크고 일정함)를 바로
    // 구분할 수 있음. scripts/diagnose_sync.ps1이 이 태그를 읽음.
    if (remoteUpdatedAt > 0) {
      // World-clock-corrected as of 2026-08-03 — deltaMs now reflects mostly
      // network/queue lag, not device clock skew (WorldClockService already
      // squeezes most of that out). See its doc for the ~15s skew this fixed.
      final int deltaMs =
          WorldClockService.instance.now().millisecondsSinceEpoch -
          remoteUpdatedAt;
      AppLogger.instance.info(
        'sync_delay: mac_sync/$source remoteUpdatedAt=$remoteUpdatedAt deltaMs=$deltaMs',
      );
      // See MAC_SYNC_HANDOFF.md §17-5/§18 — automatic clock/timezone
      // mismatch detection, replaces manually decoding epoch millis from
      // this exact log line by hand.
      final int? remoteGeneratedAt = generatedAtForTimeHealth(flat);
      if (remoteGeneratedAt != null) {
        _container
            ?.read(timeSyncHealthProvider.notifier)
            .recordCheck(
              source: source,
              remoteGeneratedAtMs: remoteGeneratedAt,
              remoteTzOffsetMinutes: (flat['tzOffsetMinutes'] as num?)?.toInt(),
              remoteLocalTimeLabel: flat['localTimeLabel'] as String?,
            );
      }
    }

    // Settings/schedule/rule sync runs even when the timer state below is our
    // own echo: each of these is independently updatedAt-gated, so re-seeing a
    // value we sent is a cheap no-op, while a setting the PEER changed in the
    // same push (v2 field-merge can deliver that alongside our own timer
    // state) must not be missed just because we originated the timer.
    await _applyRemoteTemporaryLockExceptions(flat);
    await applyRemoteSharedSettings(flat);
    await _applyRemoteNoLockSchedule(flat);
    await applyRemoteScheduleSets(flat);
    await applyRemoteCompletedFocusCount(flat);
    await applyRemoteStrictLock(flat);
    await applyRemoteLockSchedule(flat);

    // A shared account can include a Mac whose timer intentionally runs
    // independently. Keep syncing shared settings from that snapshot while
    // refusing to let its phase/start/end timestamps control Windows/iOS.
    if (ignoreTimerState) {
      AppLogger.instance.info(
        'mac_sync/$source: applied shared settings; ignored independent peer timer state',
      );
      return;
    }

    // Same-account BlueCloud timers form one shared session by default.
    // The legacy LAN-following switch only controls direct, unauthenticated
    // peers; it must not silently disable an authenticated account session.
    final bool accountTimer =
        source == 'cloud' && flat['authenticatedCloud'] == true;
    final bool mirror =
        accountTimer ||
        await _settings.getBool(SettingsService.kSyncMirrorRemoteEnabled, true);
    if (!mirror) {
      AppLogger.instance.info(
        'mac_sync/$source: applied shared settings; remote timer mirroring is disabled — ignored timer state',
      );
      return;
    }

    // A manual Stop is a newer logical phase change than the active session
    // it ended. Cloud revision numbers can still advance while another device
    // republishes that old session (for example, its heartbeat/settings keep
    // changing), so revision alone must not resurrect the stopped timer.
    // Only a genuinely newer remote timer transition may start again.
    if (flat['running'] == true && remoteUpdatedAt > 0) {
      final int localManualStopAt = await _settings.getInt(
        SettingsService.kTimerLastManualStopUpdatedAtMs,
        0,
      );
      if (localManualStopAt > 0 && remoteUpdatedAt <= localManualStopAt) {
        AppLogger.instance.info(
          'mac_sync/$source: ignored an older running snapshot after an explicit Stop '
          '(remoteUpdatedAt=$remoteUpdatedAt, localManualStopAt=$localManualStopAt)',
        );
        return;
      }
    }

    // `updatedBy` is the timer's logical origin and is preserved through
    // mirroring. Usually this is our own echo and must be ignored; however, if
    // this device lost a still-running focus session, the peer's copy is the
    // only state capable of restoring it. A bounded, plausible focus start
    // can therefore repair a locally idle timer even when its logical author
    // is this device.
    final TimerState? echoLocalState = _timerEngineRef?.currentState();
    if (shouldSkipOwnTimerEcho(
      // A paired account device can retain our logical origin while carrying
      // the shared session restored after restart. Let normal same-session
      // dedupe mark it shared instead of losing its peer ownership here.
      isOwnEcho: remoteUpdatedBy == myDeviceId && !accountTimer,
      localIsIdle: echoLocalState?.phase == TimerPhase.idle,
      remoteMode: (flat['mode'] as String?) ?? 'idle',
      remoteRunning: flat['running'] == true,
      startsAtMs: remoteStartsAtMs,
      nowMs: WorldClockService.instance.now().millisecondsSinceEpoch,
    )) {
      return;
    }

    // Shared cross-channel gate (see [claimRemoteUpdate]'s doc) — replaces
    // this channel's own private lastApplied tracking so a slower iCloud
    // delivery of the SAME remote event can't independently conclude "new"
    // and double-mirror it.
    // @incident 2026-08-31 (같은 날 두 번째): 중복 방지는 updatedAt만 비교하고
    // "로컬이 실제로 그 상태인지"는 보지 않는다. 그래서 한 번 적용한 뒤 로컬이
    // 그 세션을 잃으면(이날의 유휴 폐기 버그가 그랬다) 상대가 여전히 돌고 있어도
    // 영영 "이미 적용함"으로 무시돼, 두 기기가 어긋난 채 스스로 복구하지 못했다.
    // 상대의 신선한 focus/break 실행 또는 pause 상태와 로컬이 다르면
    // 그건 중복이 아니라 '분기'이므로 다시 적용한다. 오래된 pause와 끝난
    // 세션은 재생하지 않는다.
    final TimerEngineRef? localRef = _timerEngineRef;
    final int nowMs = WorldClockService.instance.now().millisecondsSinceEpoch;
    final bool recoverablePeerSession = isRecoverableRemoteSession(
      mode: (flat['mode'] as String?) ?? 'idle',
      running: flat['running'] == true,
      startsAtMs: remoteStartsAtMs,
      endsAtMs: (flat['endsAt'] as num?)?.toInt(),
      updatedAtMs: remoteUpdatedAt > 0 ? remoteUpdatedAt : null,
      nowMs: nowMs,
    );

    bool divergedFromLivePeer = false;
    if (recoverablePeerSession && localRef != null) {
      final TimerState localState = localRef.currentState();
      final String remoteMode = (flat['mode'] as String?) ?? 'idle';
      final bool remoteRunning = flat['running'] == true;
      final int? remoteEndsAt = (flat['endsAt'] as num?)?.toInt();

      if (localState.phase == TimerPhase.idle) {
        divergedFromLivePeer = true;
      } else {
        final String localModeStr = switch (localState.phase) {
          TimerPhase.idle => 'idle',
          TimerPhase.focusRunning => 'focus',
          TimerPhase.breakRunning => 'break',
        };
        final String normalizedRemoteMode = (remoteMode == 'longBreak')
            ? 'break'
            : remoteMode;
        final DateTime? localStartedAt = localState.currentSessionStartedAt;
        final bool sameSession =
            hasSameSessionStart(localStartedAt, remoteStartsAtMs) &&
            localModeStr == normalizedRemoteMode;
        if (sameSession) localRef.markSessionAsShared();
        if (localModeStr != normalizedRemoteMode) {
          divergedFromLivePeer = true;
        } else if (localState.isPaused != (!remoteRunning)) {
          divergedFromLivePeer = true;
        } else if (localState.currentSessionStartedAt != null &&
            remoteStartsAtMs != null) {
          final int localStartsAtMs =
              localState.currentSessionStartedAt!.millisecondsSinceEpoch;
          final int localEndsAtMs =
              localStartsAtMs +
              (localState.totalSec + localState.pausedAccumSec) * 1000;
          final int startDiff = (localStartsAtMs - remoteStartsAtMs).abs();
          final int endsDiff = remoteEndsAt != null
              ? (localEndsAtMs - remoteEndsAt).abs()
              : 0;
          if (startDiff > 2000 || endsDiff > 2000) {
            divergedFromLivePeer = true;
          }
        }
      }
    }

    final bool claimed = await claimRemoteUpdate(
      remoteUpdatedAt,
      source: 'mac_sync/$source',
    );
    if (!claimed) {
      if (!divergedFromLivePeer) {
        if (source == 'cloud') {
          final TimerState? local = localRef?.currentState();
          AppLogger.instance.info(
            'mac_sync/cloud: duplicate timer skipped; '
            'remote=${flat['mode']}/${flat['running']} '
            'start=$remoteStartsAtMs end=${flat['endsAt']} '
            'updated=$remoteUpdatedAt recoverable=$recoverablePeerSession; '
            'local=${local?.phase}/${local?.isPaused} '
            'start=${local?.currentSessionStartedAt?.millisecondsSinceEpoch} '
            'shared=${local?.remoteMirrored}',
          );
        }
        return;
      }
      AppLogger.instance.info(
        'mac_sync/$source: updatedAt=$remoteUpdatedAt was already applied, but the fresh peer session (including pause state) diverges from local state — re-applying to recover divergence',
      );
    }

    AppLogger.instance.info(
      'mac_sync: remote state changed via $source (mode=${flat['mode']}, running=${flat['running']}, by=$remoteUpdatedBy) — '
      '${await _settings.getBool(SettingsService.kSyncMirrorRemoteEnabled, false) ? "mirroring" : "logged only, mirroring is off"}',
    );

    if (mirror) {
      // @incident 2026-08-03 ("컴터 켜자마자 강제로 휴식 잠금이 걸림"): `remoteUpdatedAt <=
      // lastApplied` only rejects a REPEAT of something already processed —
      // it says nothing about how OLD the message itself is in absolute wall
      // time. After this device was off for days, reconnecting to Mac's
      // `/stream` replayed its last cached state (a `mode=break,running=true`
      // broadcast from 3 days earlier) as the "current" value. Since nothing
      // had ever been applied past that point locally, it sailed through as
      // "newer than lastApplied" and this device dutifully started a REAL
      // break with strict lock from 3-day-stale data the instant it booted.
      // `deltaMs` (computed above, already the basis for the time-skew
      // warning) doubles as a staleness gate here: a message whose own
      // `updatedAt` is more than a few minutes removed from "now" — whether
      // from genuine clock skew or a stale cache replay — is not reliable
      // enough to justify actually starting/stopping a session on its say-so.
      // Schedule/no-lock syncing above is unaffected (already updatedAt-gated
      // per-field, and none of it can lock the keyboard).
      final int deltaMs = remoteUpdatedAt > 0
          ? WorldClockService.instance.now().millisecondsSinceEpoch -
                remoteUpdatedAt
          : 0;
      final int nowMs = WorldClockService.instance.now().millisecondsSinceEpoch;
      final bool liveSession =
          isLiveRunningRemoteSession(
            running: flat['running'] == true,
            startsAtMs: remoteStartsAtMs,
            endsAtMs: (flat['endsAt'] as num?)?.toInt(),
            nowMs: nowMs,
          ) ||
          isPlausibleRunningRemoteFocus(
            mode: (flat['mode'] as String?) ?? 'idle',
            running: flat['running'] == true,
            startsAtMs: remoteStartsAtMs,
            nowMs: nowMs,
          );
      if (deltaMs.abs() > kMaxRemoteStalenessForMirror.inMilliseconds &&
          !liveSession) {
        AppLogger.instance.warn(
          'mac_sync: remote state via $source is ${(deltaMs.abs() / 60000).toStringAsFixed(1)}min stale '
          '(updatedAt=$remoteUpdatedAt) — skipping mirror to avoid acting on replayed/skewed data',
        );
      } else {
        if (deltaMs.abs() > kMaxRemoteStalenessForMirror.inMilliseconds) {
          AppLogger.instance.info(
            'mac_sync: remote via $source is ${(deltaMs.abs() / 60000).toStringAsFixed(1)}min old but still '
            'mid-session (endsAt is ahead) — mirroring instead of treating it as stale (2026-08-31 인시던트)',
          );
        }
        await applyRemoteFlatState(
          flat,
          remoteStartsAtMs: remoteStartsAtMs,
          authenticatedAccount: accountTimer,
        );
        await _adoptRemoteTimerOriginIfConverged(
          flat,
          remoteUpdatedAt,
          remoteUpdatedBy,
        );
      }
    }
  }

  Future<void> _applyRemoteTemporaryLockExceptions(
    Map<String, Object?> flat,
  ) async {
    final Object? rawSettings = flat['settings'];
    if (rawSettings is! Map) return;
    final Object? rawLockMode = rawSettings['lockMode'];
    if (rawLockMode is! Map) return;
    final Map<String, Object?> lockMode = rawLockMode.cast<String, Object?>();
    Object? rawExceptions = lockMode['temporaryExceptions'];
    // Older Mac peers may publish only the legacy absolute deadline. Treat
    // that explicit account-level field as a shared bounded release.
    final Object? legacyUntil = lockMode['temporaryUnlockUntil'];
    final int untilMs = legacyUntil is num ? legacyUntil.toInt() : 0;
    if ((rawExceptions is! List || rawExceptions.isEmpty) &&
        untilMs > DateTime.now().millisecondsSinceEpoch) {
      rawExceptions = <Object?>[
        <String, Object?>{
          'id': 'legacy-unlock-until-$untilMs',
          'scope': 'allDevices',
          'startAtMs': 0,
          'endAtMs': untilMs,
          'updatedAtMs': untilMs - 1,
          'reasonLabel': 'legacy peer temporary unlock',
          'confidence': 1.0,
        },
      ];
    }
    final bool changed = await LockExceptionService.instance.mergeRemoteShared(
      rawExceptions,
    );
    if (changed) {
      AppLogger.instance.info(
        'mac_sync: merged explicitly shared temporary lock exception(s)',
      );
    }
  }

  /// Applies shared preferences only after the user enables settings sync on
  /// this device. On the first authenticated snapshot after login, the user
  /// requested the account values be restored even when local field clocks
  /// tie or are newer; later snapshots use the ordinary field-clock merge.
  Future<void> applyRemoteSharedSettings(
    Map<String, Object?> flat, {
    bool preferAccountRestore = false,
  }) async {
    final bool optedIn = await _settings.getBool(
      SettingsService.kSyncSettingsSyncEnabled,
      true,
    );
    if (!optedIn) {
      if (flat['authenticatedCloud'] == true) {
        AppLogger.instance.info(
          'settings_sync: authenticated cloud snapshot ignored; device opt-in is off',
        );
      }
      return;
    }
    if (await _settings.applySharedSettings(
      flat['settings'],
      preferIncomingOnAccountRestore: preferAccountRestore,
    )) {
      _container?.invalidate(appSettingsProvider);
      _container?.invalidate(sessionDurationsProvider);
    }
  }

  /// v2 blue-cloud field-merge (SYNC_V2_BLUECLOUD.md): once we've actually
  /// converged to the peer's timer phase, adopt its *logical* `updatedAt` and
  /// author too — so [buildSnapshot]'s next push carries the identical
  /// `timer.updatedAt` the peer used, not a fresh serialize-time clock. That
  /// is what lets the worker collapse "same session, re-pushed by the other
  /// device" into a no-op instead of an ever-climbing timestamp, and lets a
  /// genuine later change from either side out-timestamp it cleanly. If a
  /// LOCAL session won a conflict instead (local phase != what the peer sent),
  /// we keep our own stamp — we didn't adopt their state.
  Future<void> _adoptRemoteTimerOriginIfConverged(
    Map<String, Object?> flat,
    int remoteUpdatedAt,
    String remoteUpdatedBy,
  ) async {
    if (remoteUpdatedAt <= 0 || remoteUpdatedBy.isEmpty) return;
    final TimerEngineRef? ref = _timerEngineRef;
    final String localMode = ref == null
        ? 'idle'
        : switch (ref.currentState().phase) {
            TimerPhase.idle => 'idle',
            TimerPhase.focusRunning => 'focus',
            TimerPhase.breakRunning => 'break',
          };
    final String remoteMode = (flat['mode'] == 'longBreak')
        ? 'break'
        : ((flat['mode'] as String?) ?? 'idle');
    if (localMode != remoteMode) return;
    await _settings.setInt(
      SettingsService.kTimerLogicalUpdatedAtMs,
      remoteUpdatedAt,
    );
    await _settings.setString(
      SettingsService.kTimerLogicalUpdatedBy,
      remoteUpdatedBy,
    );
  }

  /// Public entry point into the SAME receive pipeline the Wi-Fi `/state`
  /// and `/stream` channels use — added 2026-09-03 so the Cloudflare cloud
  /// channel ([CloudAccountService]) funnels through it too.
  ///
  /// @incident 2026-09-03: the cloud channel originally called
  /// [applyRemoteFlatState] directly, which is only the "drive the local
  /// timer" half. That skipped every protection living in
  /// [_handleRemoteState] — the `updatedBy == myDeviceId` echo check, the
  /// staleness gate (2026-08-03), [claimRemoteUpdate]'s cross-channel dedup,
  /// and the whole settings-apply block (strict lock / lock schedule /
  /// no-lock slots / rule sets). Because BOTH devices write the same
  /// `appId: timer1` slot on the worker, a device polling every 10s read
  /// back its OWN last push and applied it to itself: measured live, a
  /// freshly enabled `break_strict_lock_enabled=1` was reverted to 0 within
  /// two minutes by the device's own echo. Routing through here fixes the
  /// echo and gives the cloud channel the settings sync it never had.
  Future<void> handleRemoteFlatState(
    Map<String, Object?> flat, {
    required String source,
    bool ignoreTimerState = false,
  }) => _handleRemoteState(
    flat,
    source: source,
    ignoreTimerState: ignoreTimerState,
  );

  Future<Map<String, Object?>?> _fetchFlatState(
    String base, {
    required String path,
    required String label,
  }) async {
    try {
      final HttpClient client = HttpClient();
      try {
        final HttpClientRequest req = await client
            .getUrl(Uri.parse('$base$path'))
            .timeout(const Duration(seconds: 3));
        await _applyAuthHeaders(req);
        final HttpClientResponse resp = await req.close().timeout(
          const Duration(seconds: 3),
        );
        final String body = await resp.transform(utf8.decoder).join();
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          AppLogger.instance.warn(
            'mac_sync: $label got HTTP ${resp.statusCode}',
          );
          return null;
        }
        final Object? decoded = jsonDecode(body);
        if (decoded is! Map<String, Object?>) {
          AppLogger.instance.warn('mac_sync: $label returned non-object JSON');
          return null;
        }
        return decoded;
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      AppLogger.instance.warn('mac_sync: $label failed: $e');
      return null;
    }
  }

  Future<void> _applyAuthHeaders(HttpClientRequest req) async {
    final String? token = await _settings.getString(
      SettingsService.kSyncApiToken,
    );
    if (token == null || token.trim().isEmpty) return;
    req.headers.set('x-pomodoro-token', token.trim());
  }

  /// Converges the shared "완료한 집중 세션 누적 횟수" counter — max-wins, never
  /// decreases locally from a remote read. Deliberately NOT gated behind
  /// `kSyncMirrorRemoteEnabled` (unlike session start/stop mirroring): this
  /// is just a counter reconciliation, not an action that can lock the
  /// keyboard or interrupt anything, so it's safe to always apply. See
  /// SettingsService.kCompletedFocusCount's doc — Mac uses this value mod
  /// its long-break interval to decide long vs short break timing, and a
  /// stale/missing count on either side caused it to disagree with the
  /// other device on which break should be long.
  Future<void> applyRemoteCompletedFocusCount(Map<String, Object?> flat) async {
    final int? remoteCount = (flat['completedFocusCount'] as num?)?.toInt();
    if (remoteCount == null) return;
    final int localCount = await _settings.getInt(
      SettingsService.kCompletedFocusCount,
      0,
    );
    if (remoteCount > localCount) {
      await _settings.setInt(SettingsService.kCompletedFocusCount, remoteCount);
      AppLogger.instance.info(
        'mac_sync: adopted remote completedFocusCount=$remoteCount (was $localCount)',
      );
    }
  }

  Future<void> _applyRemoteNoLockSchedule(Map<String, Object?> flat) async {
    final Object? rawSettings = flat['settings'];
    if (rawSettings is! Map) return;
    final Map<String, Object?> settings = rawSettings.cast<String, Object?>();
    final Object? rawNoLock = settings['noLockSchedule'];
    if (rawNoLock is! Map) return;
    final Map<String, Object?> noLock = rawNoLock.cast<String, Object?>();

    final int remoteUpdatedAt = (noLock['updatedAt'] as num?)?.toInt() ?? 0;
    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kNoLockScheduleUpdatedAt,
      0,
    );
    if (remoteUpdatedAt <= localUpdatedAt) return;

    final Object? rawSlots = noLock['slots'];
    if (rawSlots is! List) {
      AppLogger.instance.warn(
        'mac_sync: noLockSchedule slots missing or invalid',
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
        'mac_sync: no provider container available for no-lock schedule sync',
      );
      return;
    }
    await container
        .read(noLockScheduleProvider.notifier)
        .applyFromSync(slots, updatedAtMs: remoteUpdatedAt);
    AppLogger.instance.info(
      'mac_sync: applied remote no-lock schedule (${slots.length} slots, updatedAt=$remoteUpdatedAt)',
    );
  }

  /// Mirrors the "실제 잠금" (strict lock / keyboard-block) ON-OFF setting
  /// between devices, the same updatedAt-gated pattern as
  /// [_applyRemoteNoLockSchedule] — public so [IcloudSyncService] can call
  /// it too, same as [applyRemoteScheduleSets].
  ///
  /// @incident 2026-08-04 ("윈도우 쪽에 강제 lock 모드를 해도 맥 쪽에는 자동으로
  /// 적용이 안돼"): this field used to be PUSH-ONLY — sent out every
  /// snapshot but never read back in on receipt (see the doc comment that
  /// used to sit on `strictLockEnabled` in [buildSnapshot], which explicitly
  /// warned not to auto-apply it without a dedicated updatedAt-gated path
  /// exactly like this one). Deliberately NOT gated behind
  /// `kSyncMirrorRemoteEnabled`, unlike [applyRemoteMode]: this only changes
  /// a CONFIGURATION toggle that [TimerEngine._shouldStrictLockNow] reads
  /// the next time THIS device naturally starts its own break — it can
  /// never itself lock a keyboard the instant it's applied, unlike mirroring
  /// `mode`/`running` which can. That makes it safe to always sync, the same
  /// reasoning that already applies to the no-lock schedule and the
  /// scheduled-break/duration-override rule sets above.
  ///
  /// Gated behind [SettingsService.kSyncSettingsSyncEnabled] (2026-08-12 —
  /// the "Mac/Windows 설정 동기화" master switch). Missing preference state
  /// defaults to on so account-backed settings hydrate on existing installs;
  /// an explicit user opt-out remains authoritative. Per-field timestamps and
  /// conflict recovery protect newer local settings from stale writes.
  Future<void> applyRemoteStrictLock(Map<String, Object?> flat) async {
    if (!await _settings.getBool(
      SettingsService.kSyncSettingsSyncEnabled,
      true,
    )) {
      return;
    }
    final Object? rawSettings = flat['settings'];
    if (rawSettings is! Map) return;
    final Map<String, Object?> settings = rawSettings.cast<String, Object?>();
    final Object? rawLockMode = settings['lockMode'];
    if (rawLockMode is! Map) return;
    final Map<String, Object?> lockMode = rawLockMode.cast<String, Object?>();

    final Object? rawEnabled = lockMode['strictLockEnabled'];
    if (rawEnabled is! bool) return;
    final int remoteUpdatedAt =
        (lockMode['strictLockUpdatedAt'] as num?)?.toInt() ?? 0;
    if (remoteUpdatedAt <= 0) {
      return; // peer hasn't upgraded to send this field yet
    }

    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kBreakStrictLockUpdatedAt,
      0,
    );
    if (remoteUpdatedAt <= localUpdatedAt) return;

    final bool localValue = await _settings.getBool(
      SettingsService.kBreakStrictLockEnabled,
      false,
    );
    if (rawEnabled == localValue) {
      // Still worth recording the newer timestamp so a future genuine
      // change from either side compares against the right baseline.
      await _settings.setInt(
        SettingsService.kBreakStrictLockUpdatedAt,
        remoteUpdatedAt,
      );
      return;
    }

    await _settings.setBool(
      SettingsService.kBreakStrictLockEnabled,
      rawEnabled,
    );
    await _settings.setInt(
      SettingsService.kBreakStrictLockUpdatedAt,
      remoteUpdatedAt,
    );
    AppLogger.instance.info(
      'mac_sync: applied remote strict-lock setting -> $rawEnabled (was $localValue, updatedAt=$remoteUpdatedAt)',
    );
  }

  /// Mirrors "스케줄로 인한 컴터 잠금" (§7 — the "only lock during this time
  /// window" whitelist) between devices — same updatedAt-gated pattern as
  /// [applyRemoteStrictLock], added 2026-08-12 alongside it (previously this
  /// field was push-only too, see SYNC_BLUEPRINT.md §7's old note). Public so
  /// [IcloudSyncService] can call it, same as the strict-lock/schedule-set
  /// functions above. Gated behind [SettingsService.kSyncSettingsSyncEnabled]
  /// exactly like [applyRemoteStrictLock] — both are covered by the same
  /// master "Mac/Windows 설정 동기화" toggle.
  Future<void> applyRemoteLockSchedule(Map<String, Object?> flat) async {
    if (!await _settings.getBool(
      SettingsService.kSyncSettingsSyncEnabled,
      true,
    )) {
      return;
    }
    final Object? rawSettings = flat['settings'];
    if (rawSettings is! Map) return;
    final Map<String, Object?> settings = rawSettings.cast<String, Object?>();
    final Object? rawLockMode = settings['lockMode'];
    if (rawLockMode is! Map) return;
    final Map<String, Object?> lockMode = rawLockMode.cast<String, Object?>();
    final Object? rawSchedule = lockMode['schedule'];
    if (rawSchedule is! Map) return;
    final Map<String, Object?> schedule = rawSchedule.cast<String, Object?>();

    final int remoteUpdatedAt =
        (schedule['scheduleUpdatedAt'] as num?)?.toInt() ?? 0;
    if (remoteUpdatedAt <= 0) {
      return; // peer hasn't upgraded to send this field yet
    }

    final int localUpdatedAt = await _settings.getInt(
      SettingsService.kBreakLockScheduleUpdatedAt,
      0,
    );
    if (remoteUpdatedAt <= localUpdatedAt) return;

    final Object? rawEnabled = schedule['enabled'];
    final Object? rawStart = schedule['startMinute'];
    final Object? rawEnd = schedule['endMinute'];
    final Object? rawDays = schedule['days'];
    if (rawEnabled is! bool ||
        rawStart is! num ||
        rawEnd is! num ||
        rawDays is! List) {
      AppLogger.instance.warn(
        'mac_sync: remote lock schedule missing/invalid fields, skipping',
      );
      return;
    }
    final String daysCsv = rawDays
        .map((Object? d) => (d as num?)?.toInt() ?? -1)
        .where((int d) => d >= 1 && d <= 7)
        .join(',');

    await _settings.setBool(
      SettingsService.kBreakLockScheduleEnabled,
      rawEnabled,
    );
    await _settings.setInt(
      SettingsService.kBreakLockScheduleStartMin,
      rawStart.toInt(),
    );
    await _settings.setInt(
      SettingsService.kBreakLockScheduleEndMin,
      rawEnd.toInt(),
    );
    await _settings.setString(SettingsService.kBreakLockScheduleDays, daysCsv);
    await _settings.setInt(
      SettingsService.kBreakLockScheduleUpdatedAt,
      remoteUpdatedAt,
    );
    AppLogger.instance.info(
      'mac_sync: applied remote lock schedule -> enabled=$rawEnabled $rawStart~$rawEnd days=$daysCsv (updatedAt=$remoteUpdatedAt)',
    );
  }

  /// Applies BOTH cross-device-synced schedule types (정기 쉬는 시간 +
  /// 시간대별 커스텀) from an incoming flat/nested remote state — public and
  /// shared so [IcloudSyncService] can call it too, same as
  /// [applyRemoteMode]. Each rule is re-tagged `source: 'remote'` here
  /// (never trusting whatever `source` value happened to be in the wire
  /// data) before being handed to the service's `applyFromSync`, which
  /// replaces only that subset — see ScheduledBreakRuleService/
  /// DurationOverrideService.applyFromSync's docs.
  Future<void> applyRemoteScheduleSets(Map<String, Object?> flat) async {
    final ProviderContainer? container = _container;
    if (container == null) return;

    final Object? rawSb = flat['scheduledBreakRules'];
    if (rawSb is Map) {
      final Map<String, Object?> sb = rawSb.cast<String, Object?>();
      final int remoteUpdatedAt = (sb['updatedAt'] as num?)?.toInt() ?? 0;
      final Object? rawRules = sb['rules'];
      if (remoteUpdatedAt > 0 && rawRules is List) {
        final List<ScheduledBreakRule> rules = rawRules
            .map(ScheduledBreakRule.fromJson)
            .whereType<ScheduledBreakRule>()
            .map((ScheduledBreakRule r) => r.copyWith(source: 'remote'))
            .toList();
        await container
            .read(scheduledBreakRulesProvider.notifier)
            .applyFromSync(rules, updatedAtMs: remoteUpdatedAt);
      }
    } else if (rawSb is List) {
      final List<ScheduledBreakRule> rules = rawSb
          .map(ScheduledBreakRule.fromJson)
          .whereType<ScheduledBreakRule>()
          .map((ScheduledBreakRule r) => r.copyWith(source: 'remote'))
          .toList();
      final int remoteUpdatedAt = (flat['updatedAt'] as num?)?.toInt() ?? 0;
      await container
          .read(scheduledBreakRulesProvider.notifier)
          .applyFromSync(rules, updatedAtMs: remoteUpdatedAt);
    }

    final Object? rawDor = flat['durationOverrideRules'];
    if (rawDor is Map) {
      final Map<String, Object?> dor = rawDor.cast<String, Object?>();
      final int remoteUpdatedAt = (dor['updatedAt'] as num?)?.toInt() ?? 0;
      final Object? rawRules = dor['rules'];
      if (remoteUpdatedAt > 0 && rawRules is List) {
        final List<DurationOverrideRule> rules = rawRules
            .map(DurationOverrideRule.fromJson)
            .whereType<DurationOverrideRule>()
            .map(
              (DurationOverrideRule r) => DurationOverrideRule(
                id: r.id,
                day: r.day,
                startMinute: r.startMinute,
                endMinute: r.endMinute,
                focusMin: r.focusMin,
                breakMin: r.breakMin,
                autoStart: r.autoStart,
                source: 'remote',
              ),
            )
            .toList();
        await container
            .read(durationOverrideRulesProvider.notifier)
            .applyFromSync(rules, updatedAtMs: remoteUpdatedAt);
      }
    } else if (rawDor is List) {
      final List<DurationOverrideRule> rules = rawDor
          .map(DurationOverrideRule.fromJson)
          .whereType<DurationOverrideRule>()
          .map(
            (DurationOverrideRule r) => DurationOverrideRule(
              id: r.id,
              day: r.day,
              startMinute: r.startMinute,
              endMinute: r.endMinute,
              focusMin: r.focusMin,
              breakMin: r.breakMin,
              autoStart: r.autoStart,
              source: 'remote',
            ),
          )
          .toList();
      final int remoteUpdatedAt = (flat['updatedAt'] as num?)?.toInt() ?? 0;
      await container
          .read(durationOverrideRulesProvider.notifier)
          .applyFromSync(rules, updatedAtMs: remoteUpdatedAt);
    }

    final Object? rawSettings = flat['settings'];
    if (rawSettings is Map) {
      final Map<String, Object?> settings = rawSettings.cast<String, Object?>();
      final Object? rawTimeOverrides = settings['timeOverrides'];
      if (rawTimeOverrides is Map) {
        await TimeOverrideService.instance.applyIncoming(
          rawTimeOverrides.cast<String, Object?>(),
        );
      }
      final Object? rawLockMode = settings['lockMode'];
      if (rawLockMode is Map) {
        final Map<String, Object?> lockModeIn = rawLockMode
            .cast<String, Object?>();
        await MacLockWindowService.instance.applyIncoming(
          lockModeIn['activeWindows'],
        );
      }
    }
  }

  Future<void> applyRemoteFlatState(
    Map<String, Object?> flat, {
    int? remoteStartsAtMs,
    bool authenticatedAccount = false,
  }) async {
    final TimerEngineRef? ref = _timerEngineRef;
    if (ref == null) return;
    final String mode = (flat['mode'] as String?) ?? 'idle';
    final bool running = flat['running'] == true;
    final int? remoteEndsAtMs = (flat['endsAt'] as num?)?.toInt();
    final int? remoteDurationSec =
        mode == 'focus' &&
            remoteEndsAtMs != null &&
            remoteEndsAtMs <=
                WorldClockService.instance.now().millisecondsSinceEpoch
        ? null
        : remoteSessionDurationSec(remoteStartsAtMs, remoteEndsAtMs);
    await applyRemoteMode(
      mode: mode,
      running: running,
      startedAtMs: remoteStartsAtMs,
      remoteDurationSec: remoteDurationSec,
      // Use the same logical-clock resolver as _handleRemoteState. Falling
      // back to only the legacy flat updatedAt field can turn a present
      // timerLogicalUpdatedAtMs alias into null here, bypassing the stale-idle
      // guard and later stamping a peer Stop as if Windows had stopped it.
      remoteUpdatedAtMs: TimerLogicalClock.fromSnapshot(flat).updatedAtMs,
      remoteStopReason: flat['stopReason'] as String?,
      remotePauseReason: flat['pauseReason'] as String?,
      authenticatedAccount: authenticatedAccount,
      ref: ref,
      source: 'mac_sync',
    );
  }

  /// Shared mirroring policy for BOTH sync channels (this class's flat
  /// `/state`+`/stream` shape and [IcloudSyncService]'s nested
  /// `state_mac.json.timer` shape both funnel through here after extracting
  /// mode/running) — one place so the two channels can't quietly drift
  /// apart on what "mirroring" means. See SYNC_BLUEPRINT.md §8.
  ///
  /// FOCUS stays deliberately conservative: only mirrors a remote start
  /// when we're currently idle, so a remote signal never yanks an active
  /// local session out from under the user. Stopping to match a genuine
  /// remote "idle" is symmetric with that — it only ever ends a session
  /// THIS remote itself started mirroring (see [TimerState.remoteMirrored]),
  /// never a session the local user started independently.
  ///
  /// BREAK is different on purpose (2026-07-28 user request: "한쪽만 일하고
  /// 있다고 해서 다른 PC 세션은 휴식시간이 안되는 것이 안되길 원해" — a rest period
  /// should lock BOTH devices at once, not just whichever one happened to
  /// start it) — a remote break interrupts an active local focus session
  /// instead of waiting for idle, via [TimerEngineRef.startBreakRemote]
  /// ([TimerEngine.startBreakFromRemote], which itself still respects the
  /// local `lock_feature_disabled` emergency kill switch).
  /// Windows exception (2026-10-20): a fresh physical-input signal on this PC
  /// means the user is actively working here. A Mac break must not turn off
  /// Windows' idle auto-start watcher or interrupt a Windows focus session;
  /// the local focus start is then pushed as the newer shared timer state.
  ///
  /// @incident 2026-07-29 ("mac과 시간이 지금 동기화가 안돼"): `mode == 'idle' ||
  /// !running` used to be treated as one case. But `running:false` with a
  /// non-idle `mode` means the OTHER device auto-paused (e.g. stepped away
  /// — the same thing [TimerEngine.pauseForIdle] does locally), not that
  /// the session was abandoned. Folding pause into idle made this side
  /// `stopToIdle()` its own mirrored session the instant the remote device
  /// stepped away, discard real progress, then push that bogus idle state
  /// back out — round-tripping into a permanently desynced pair of devices
  /// (confirmed via logs: remote `pausedReason: "auto-away"` triggered
  /// `"remote went idle -> stopping local timer"` here). Pause is now
  /// mirrored as a pause (see [TimerEngineRef.pauseRemote]/[resumeRemote]),
  /// never as a stop.
  ///
  /// @incident 2026-07-31 ("두 개의 BREAK_RUNNING이 85ms 간격으로 찍힘, DB is
  /// locked"): the Wi-Fi channel's 45s safety-net `pull` and its `/stream`
  /// SSE listener can both receive the SAME remote event within
  /// milliseconds of each other (confirmed live: both logged the identical
  /// `remoteUpdatedAt` at the same wall-clock instant). Each call used to
  /// read `ref.currentPhase()` BEFORE the other had finished updating it —
  /// a classic check-then-act race — so both independently concluded
  /// "not in break yet" and both called `startBreakRemote()`, creating two
  /// competing DB sessions and two ticker timers, which is exactly what
  /// produced the concurrent SQLite writes and the `database is locked`
  /// error. [applyRemoteMode] is the one choke point every channel
  /// (Wi-Fi pull, Wi-Fi stream, iCloud poll) funnels through, so
  /// serializing calls here — the second waits for the first to fully
  /// apply before reading `currentPhase()` — fixes it for all three at
  /// once instead of patching each channel separately.
  /// Single shared "have I already mirrored this specific remote update"
  /// gate for BOTH sync channels (this class's Wi-Fi `/state`+`/stream` and
  /// [IcloudSyncService]'s cloud-folder file polling) — see @incident
  /// 2026-08-12 in SYNC_BLUEPRINT.md: a single Mac-side break event
  /// delivered via both transports 12s apart used to be independently
  /// judged "new" by each channel (each tracked its OWN
  /// lastAppliedRemoteUpdatedAt settings key), producing two competing
  /// break sessions in the DB for one real Mac event. There is now exactly
  /// ONE key ([SettingsService.kSyncLastAppliedRemoteUpdatedAt]) and the
  /// check-then-set below is queued through the SAME [_applyRemoteModeQueue]
  /// that already serializes [applyRemoteMode] itself (the 2026-07-31 fix)
  /// — so a slower second channel arriving seconds (not milliseconds) later
  /// with the same or older `remoteUpdatedAt` always observes the first
  /// channel's write and cleanly no-ops instead of racing it.
  ///
  /// Returns true ("claimed") if the caller should proceed to log/mirror
  /// this update — the shared key has already been advanced to
  /// [remoteUpdatedAt] as part of this same call. Returns false if another
  /// channel already claimed this same or a newer update; that is an
  /// EXPECTED, unremarkable case now (two transports delivering the same
  /// Mac event), so it logs at INFO, not WARN.
  Future<bool> claimRemoteUpdate(
    int remoteUpdatedAt, {
    required String source,
  }) {
    final Future<bool> result = _applyRemoteModeQueue.then(
      (_) => _claimRemoteUpdateLocked(remoteUpdatedAt, source),
    );
    // Keep the shared queue alive for the NEXT applyRemoteMode/claim call
    // even if this one throws — mirrors applyRemoteMode's own safeguard.
    _applyRemoteModeQueue = result.then((_) {}).catchError((_) {});
    return result;
  }

  Future<bool> _claimRemoteUpdateLocked(
    int remoteUpdatedAt,
    String source,
  ) async {
    final int lastApplied = await _settings.getInt(
      SettingsService.kSyncLastAppliedRemoteUpdatedAt,
      0,
    );
    if (remoteUpdatedAt <= lastApplied) {
      AppLogger.instance.info(
        '$source: timer updatedAt=$remoteUpdatedAt already processed '
        '(lastApplied=$lastApplied); checking local timer for divergence',
      );
      return false;
    }
    await _settings.setInt(
      SettingsService.kSyncLastAppliedRemoteUpdatedAt,
      remoteUpdatedAt,
    );
    return true;
  }

  Future<void> applyRemoteMode({
    required String mode,
    required bool running,
    bool authenticatedAccount = false,
    int? startedAtMs,
    // Length of the remote session in seconds, derived by the CALLER from
    // the peer's own `endsAt - startsAt`. Mirrors adopt it verbatim so both
    // devices run the identical session length — see @incident 2026-08-27
    // in TimerEngine.startFocus. Null (an older peer that doesn't send
    // endsAt, or a malformed pair) falls back to the local calculation,
    // exactly as before.
    int? remoteDurationSec,
    // World-clock ms the remote phase change was stamped at (v2 logical time).
    // Used only to reject a stale/replayed `mode:idle` before it can stop a
    // locally-started session — see [_applyRemoteModeLocked]'s idle branch.
    int? remoteUpdatedAtMs,
    String? remoteStopReason,
    String? remotePauseReason,
    required TimerEngineRef ref,
    required String source,
  }) {
    final Future<void> result = _applyRemoteModeQueue.then(
      (_) => _applyRemoteModeLocked(
        mode: mode,
        running: running,
        authenticatedAccount: authenticatedAccount,
        startedAtMs: startedAtMs,
        remoteDurationSec: remoteDurationSec,
        remoteUpdatedAtMs: remoteUpdatedAtMs,
        remoteStopReason: remoteStopReason,
        remotePauseReason: remotePauseReason,
        ref: ref,
        source: source,
      ),
    );
    // Keep the chain alive even if this call throws — a stuck queue would
    // silently block every future remote update forever.
    _applyRemoteModeQueue = result.catchError((_) {});
    return result;
  }

  Future<void> _applyRemoteModeLocked({
    required String mode,
    required bool running,
    bool authenticatedAccount = false,
    int? startedAtMs,
    int? remoteDurationSec,
    int? remoteUpdatedAtMs,
    String? remoteStopReason,
    String? remotePauseReason,
    required TimerEngineRef ref,
    required String source,
  }) async {
    final TimerPhase localPhase = ref.currentPhase();
    final TimerState currentState = ref.currentState();
    if (shouldPreserveLocalWakeProtection(
      localPhase: localPhase,
      localBlockReasonLabel: currentState.blockReasonLabel,
      localRemainingSec: currentState.remainingSec,
    )) {
      AppLogger.instance.info(
        '$source: ignored remote $mode/$running while local RiseSync wake '
        'protection is active (remaining=${currentState.remainingSec}s)',
      );
      return;
    }
    final DateTime? startedAt = startedAtMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(startedAtMs);

    // Restoring an authenticated account session is synchronization, not an
    // activity-triggered local start. Missing peer telemetry remains unknown.
    if (mode == 'focus' && running && !authenticatedAccount) {
      final input = HumanInputPresenceService.instance;
      final bool verifiedLocal = activityInputIsVerified(
        hooksInstalled: input.isInstalled,
        hasObservedGenuineInput: input.hasObservedGenuineInput,
        inputSource: input.lastGenuineInputSource,
      );
      final int localIdle = verifiedLocal
          ? input.msSinceLastGenuineInput()
          : 1 << 40;
      final int? peerIdle = peerActivityAgeMs();
      final int pauseMin = await _settings.getInt(
        SettingsService.kFocusAutoPauseThresholdMin,
        2,
      );
      if (!SharedPresencePolicy.anyDeviceActive(
        localIdleMs: localIdle,
        peerIdleMs: peerIdle,
        thresholdMs: pauseMin.clamp(1, 60) * 60000,
      )) {
        final now = DateTime.now();
        if (_lastPresenceRejectionLogAt == null ||
            now.difference(_lastPresenceRejectionLogAt!) >=
                const Duration(minutes: 1)) {
          _lastPresenceRejectionLogAt = now;
          AppLogger.instance.info(
            '$source: focus start/resume withheld: no recent verified user input (localIdleMs=$localIdle, peerIdleMs=$peerIdle)',
          );
          await ScheduleAuditService.instance.record(
            action: 'timer_focus_signal',
            source: source,
            before: <String, Object?>{'phase': localPhase.name},
            requested: <String, Object?>{
              'mode': mode,
              'running': running,
              'startedAtMs': startedAtMs,
            },
            outcome: 'withheld_no_verified_user_activity',
            detail: 'localIdleMs=$localIdle;peerIdleMs=$peerIdle',
          );
        }
        return;
      }
    }

    // Re-check within the serialized receiver immediately before acting.
    // A delayed break/idle packet must not erase a newer committed local focus.
    if (localPhase == TimerPhase.focusRunning &&
        mode != 'focus' &&
        remoteUpdatedAtMs != null &&
        remoteUpdatedAtMs > 0) {
      final int localChangeAt = await _settings.getInt(
        SettingsService.kTimerLogicalUpdatedAtMs,
        0,
      );
      if (localFocusTransitionIsNewer(
        localChangedAtMs: localChangeAt,
        remoteChangedAtMs: remoteUpdatedAtMs,
      )) {
        AppLogger.instance.info(
          '$source: kept newer local focus transition '
          '(local=$localChangeAt, remote=$remoteUpdatedAtMs, mode=$mode)',
        );
        return;
      }
    }

    // A paired Mac may still report a break while the user has resumed work
    // at this Windows PC (for example, the Mac is asleep or the user switched
    // devices). Do not mirror that break over recent local work: doing so
    // changes Windows away from idle, stops AutoTimerService, and prevents
    // Windows from starting focus from its own physical input. Five minutes
    // matches AutoTimerService's intermittent-input grace window. Once local
    // input is older than that, the normal cross-device break mirroring policy
    // below applies.
    if (Platform.isWindows &&
        running &&
        (mode == 'break' || mode == 'longBreak') &&
        localPhase != TimerPhase.breakRunning) {
      final int localIdleMs = HumanInputPresenceService.instance
          .msSinceLastGenuineInput();
      if (localIdleMs <= const Duration(minutes: 5).inMilliseconds) {
        AppLogger.instance.info(
          '$source: ignoring remote $mode while Windows has recent physical input '
          '(idleMs=$localIdleMs); keeping local auto-start available',
        );
        return;
      }
    }

    // Remote reports NO session (`mode:idle`). That is only ever produced by a
    // deliberate stop — `stopToIdle()` on either app — never by an auto-pause
    // (which keeps mode=focus/break with running:false, handled below) and
    // never by a session ending naturally (which transitions straight to the
    // next phase). So a FRESH remote idle is "the other machine was stopped",
    // and per the user's 2026-09-04 request it stops this machine too even
    // when the local session was started locally — "stop on one, stop on both".
    //
    // The guard the old code used (`remoteMirrored`) was really a proxy for
    // "is this signal trustworthy" — it existed for @incident 2026-07-29,
    // where a peer's clock-skew-driven state flapped focus/idle every 15-40s
    // and every stale "idle" killed a real local session. v2 defends that
    // directly instead: (a) [_handleRemoteState] already drops any remote
    // state whose `updatedAt` is >5min old before we ever get here, and
    // (b) the explicit re-check below rejects a stale/replayed idle even if a
    // future caller skips that gate. `timer.updatedAt` is now the logical
    // phase-change time (never the serialize clock), so it can't drift/flap
    // on its own — a fresh idle is a real, just-happened stop.
    if (mode == 'idle') {
      final int localIdleMs = HumanInputPresenceService.instance
          .msSinceLastGenuineInput();
      final int? peerIdleMs = peerActivityAgeMs();
      final int autoIdleThresholdMin = await _settings.getInt(
        SettingsService.kFocusAutoResetThresholdMin,
        15,
      );
      if (!SharedPresencePolicy.shouldApplyRemoteIdle(
        stopReason: remoteStopReason,
        localIdleMs: localIdleMs,
        peerIdleMs: peerIdleMs,
        autoIdleThresholdMs: autoIdleThresholdMin * 60 * 1000,
      )) {
        AppLogger.instance.info(
          '$source: ignoring idle without an explicit Stop or a both-devices-idle reason '
          '(stopReason=$remoteStopReason, localIdle=${localIdleMs}ms, peerIdle=${peerIdleMs}ms)',
        );
        return;
      }
      if (localPhase != TimerPhase.idle) {
        final bool mirrored = ref.currentState().remoteMirrored;
        final int nowMs = WorldClockService.instance
            .now()
            .millisecondsSinceEpoch;
        final int ageMs = (remoteUpdatedAtMs == null || remoteUpdatedAtMs <= 0)
            ? 0
            : (nowMs - remoteUpdatedAtMs).abs();
        // Reject only a genuinely stale/replayed idle (>5min). With v2 this is
        // already near-impossible — the worker's field-merge means a lingering
        // idle in the slot really is "the peer is stopped", and any newer
        // session the peer started would out-timestamp it — but keep the gate
        // as defence-in-depth for a future transport that skips
        // _handleRemoteState's own staleness check.
        if (ageMs > kMaxRemoteStalenessForMirror.inMilliseconds) {
          AppLogger.instance.warn(
            '$source: remote idle is ${(ageMs / 60000).toStringAsFixed(1)}min stale '
            '(${mirrored ? "mirrored" : "locally-started"} session) '
            '-> NOT stopping local timer (guarding against a replayed/skewed idle)',
          );
          return;
        }
        AppLogger.instance.info(
          '$source: remote was stopped (${mirrored ? "mirrored session" : "explicit stop; local session"}) '
          '-> stopping local timer to match',
        );
        await ref.stopToIdle(
          suppressAutoStart: true,
          stopReason: remoteStopReason ?? 'auto-idle',
          // This is a peer event, not a manual stop performed on Windows.
          // Do not poison the local manual-stop barrier before the peer's next
          // phase arrives (older clients/server field merges can retain the
          // previous logical timestamp across that phase transition).
          recordAsManualStop: false,
        );
      } else {
        // The peer's explicit stop must also cancel an already-running local
        // idle auto-start watcher; otherwise a fresh idle event can be
        // received without a phase transition and still restart this device.
        ref.suppressAutoStartUntilExplicitStart();
      }
      return;
    }

    // Remote reports an active session (focus/break) but running:false —
    // that's a pause, not an idle/stop. Mirror the pause; never destroy the
    // local session over it. Same [TimerState.remoteMirrored] gate as the
    // idle branch above — a remote that never started this local session
    // has no standing to pause it either (2026-07-29, same incident: a
    // flapping remote could otherwise auto-pause a session the local user
    // started themselves, freezing their real progress for no reason).
    if (!running) {
      if (remotePauseReason != 'user') {
        final int localIdleMs = HumanInputPresenceService.instance
            .msSinceLastGenuineInput();
        final int? peerIdleMs = peerActivityAgeMs();
        final int pauseThresholdMin = await _settings.getInt(
          SettingsService.kFocusAutoPauseThresholdMin,
          2,
        );
        if (SharedPresencePolicy.anyDeviceActive(
          localIdleMs: localIdleMs,
          peerIdleMs: peerIdleMs,
          thresholdMs: pauseThresholdMin * 60 * 1000,
        )) {
          AppLogger.instance.info(
            '$source: ignoring automatic pause because one paired device has recent activity',
          );
          return;
        }
      }
      final bool sameSession = hasSameSessionStart(
        ref.currentState().currentSessionStartedAt,
        startedAtMs,
      );
      if (mode == 'focus' &&
          localPhase == TimerPhase.focusRunning &&
          (ref.currentState().remoteMirrored || sameSession)) {
        if (sameSession) ref.markSessionAsShared();
        AppLogger.instance.info(
          '$source: remote paused the same focus session -> pausing local to match',
        );
        await ref.pauseRemote();
      }
      // Local break has no pause concept — leave it running; it resolves
      // naturally when it ends or the next remote signal (resume/idle) lands.
      return;
    }

    // From here, running == true.
    if (mode == 'break' || mode == 'longBreak') {
      if (localPhase != TimerPhase.breakRunning) {
        if (await ClassLockPreparationService.isSuspendedNow() ||
            await ClassLockPreparationService.shouldExemptBreakLockNow()) {
          AppLogger.instance.info(
            '$source: remote started break, but class schedule/preparation is active -> suppressing remote break mirroring',
          );
          return;
        }
        AppLogger.instance.info(
          '$source: remote started break -> mirroring locally (was $localPhase)',
        );
        await ref.startBreakRemote(
          startedAt: startedAt,
          durationSecOverride: remoteDurationSec,
        );
      } else if (!ref.currentState().remoteMirrored) {
        // Both devices independently entered a break — "더 먼저 활성화된 타이머를
        // 따라가고" (2026-08-06 user request): resolve by whichever genuinely
        // started first, not silently doing nothing like before.
        await _resolveIndependentSessionConflict(
          mode: 'break',
          remoteStartedAt: startedAt,
          remoteDurationSec: remoteDurationSec,
          ref: ref,
          source: source,
        );
      } else if (startedAt != null && ref.currentState().remoteMirrored) {
        // @incident 2026-08-04 ("재빌드/재실행 때 누적 시간이 리셋되는 것 같다" —
        // actual root cause turned out to be THIS, not the rebuild itself):
        // this used to align regardless of whether the local session was
        // ever mirrored from a remote in the first place. A LOCALLY-started
        // session repeatedly got its `startedAt` yanked forward to whatever
        // the remote happened to report (observed drifting forward every
        // ~30-90s across several minutes, each time discarding real elapsed
        // progress) — the remote never started this session, so it has no
        // standing to re-anchor it, exactly the same principle already
        // applied to the idle/pause branches above via `remoteMirrored`.
        // Only align a session THIS device mirrored in from that same remote.
        await ref.alignRemoteStart(startedAt, durationSec: remoteDurationSec);
      }
      return;
    }

    if (mode == 'focus' && localPhase == TimerPhase.focusRunning) {
      final bool sameSession = hasSameSessionStart(
        ref.currentState().currentSessionStartedAt,
        startedAtMs,
      );
      if (!sameSession) {
        // Both devices independently started a focus session — same
        // earlier-wins resolution as the break branch above (2026-08-06 user
        // request). A mirrored flag only says this device once adopted a
        // peer session; it does not prove that a later packet with a changed
        // startsAt is the same session. In particular, aligning that newer
        // timestamp can rewind elapsed focus time every time the peer
        // republishes a changed start (seen live on 2026-10-24). Treat a
        // changed start as a conflict even for a mirrored session and apply
        // Shorter-Wins so the later peer end cannot extend/reset local work.
        await _resolveIndependentSessionConflict(
          mode: 'focus',
          remoteStartedAt: startedAt,
          remoteDurationSec: remoteDurationSec,
          ref: ref,
          source: source,
        );
        return;
      }
      if (sameSession) ref.markSessionAsShared();
      // A repeated `running: true` heartbeat is not a new user decision to
      // resume. Preserve this device's idle pause until FocusIdleGuardService
      // observes verified local or peer activity; otherwise a stale/automated
      // peer heartbeat can keep reviving an unattended focus countdown.
      if (ref.currentState().isIdlePaused && !authenticatedAccount) {
        AppLogger.instance.info(
          '$source: kept same mirrored focus idle-paused; waiting for verified activity',
        );
        return;
      }
      // Resuming adds this device's local pause time. Do it before aligning
      // to the peer's endsAt, otherwise that local pause is added twice.
      await ref.resumeRemote();
      if (startedAt != null) {
        await ref.alignRemoteStart(startedAt, durationSec: remoteDurationSec);
      }
      return;
    }
    // @incident 2026-09-03 ("방금 윈도우에서 스킵했는데 맥은 여전히 쉬는 시간이야"):
    // the peer left its break (skipped it, or it ended) and is now in focus,
    // but THIS device is still sitting in a break it only entered by
    // mirroring that same peer. The old code fell straight through to the
    // `localPhase != idle -> return` guard below and did nothing, so the two
    // devices stayed split — one working, one still locked on break — until
    // the stale local break timed out on its own. A break is meant to bind
    // both devices together (see this method's BREAK doc), so ending it must
    // be symmetric: if the peer that started our mirrored break has moved on
    // to focus, end our break too and follow into focus. Gated on
    // `remoteMirrored` exactly like the idle/pause branches — a break THIS
    // user started locally is theirs to finish.
    if (mode == 'focus' && running && localPhase == TimerPhase.breakRunning) {
      if (ref.currentState().remoteMirrored) {
        AppLogger.instance.info(
          '$source: peer left its break and is now in focus -> ending this mirrored break and following into focus',
        );
        await ref.stopToIdle(suppressAutoStart: true, stopReason: 'automatic');
        await ref.startFocusRemote(
          startedAt: startedAt,
          durationSecOverride: remoteDurationSec,
        );
      } else {
        AppLogger.instance.info(
          '$source: peer is in focus but this break was started locally -> leaving it to finish on its own',
        );
      }
      return;
    }
    if (localPhase != TimerPhase.idle) {
      return; // never interrupt an active local FOCUS session for a remote start
    }
    if (mode == 'focus' && running) {
      AppLogger.instance.info(
        '$source: remote started focus -> mirroring locally',
      );
      await ref.startFocusRemote(
        startedAt: startedAt,
        durationSecOverride: remoteDurationSec,
      );
    }
  }

  /// Resolves same-phase sessions. Identical startsAt means both devices are
  /// tracking the same session, so the newer peer's endsAt must be adopted
  /// (including time added by a pause/resume). Only genuinely independent
  /// starts use Shorter-Wins.
  ///
  /// Rationale: a skip on one device "uses up" real time. That consumed time
  /// must not be undone for the other device — you can only ever move the end
  /// time EARLIER, never later. This is the inverse of the old "earlier
  /// startedAt wins" rule, which could let a freshly-booted device with a
  /// stale 50-min session override a Mac that had already run down to 25 min.
  ///
  /// Fallback (no remoteDurationSec): reverts to the previous "earlier start
  /// wins" heuristic rather than guessing, because without knowing the remote
  /// end time we cannot compare remaining time safely.
  ///
  /// Deliberately conservative on ties: local/remote endsAt within 2s of each
  /// other → nothing happens (clock-skew noise, not a real divergence).
  Future<void> _resolveIndependentSessionConflict({
    required String mode,
    required DateTime? remoteStartedAt,
    int? remoteDurationSec,
    required TimerEngineRef ref,
    required String source,
  }) async {
    if (remoteStartedAt == null) return;
    final DateTime? localStartedAt = ref.currentState().currentSessionStartedAt;
    if (localStartedAt == null) return;

    final int startDiffMs = localStartedAt
        .difference(remoteStartedAt)
        .inMilliseconds;
    if (startDiffMs.abs() <= 2000) {
      ref.markSessionAsShared();
      if (remoteDurationSec != null && remoteDurationSec > 0) {
        final int localEndsAtMs =
            localStartedAt.millisecondsSinceEpoch +
            (ref.currentState().totalSec + ref.currentState().pausedAccumSec) *
                1000;
        final int remoteEndsAtMs =
            remoteStartedAt.millisecondsSinceEpoch + remoteDurationSec * 1000;
        if ((remoteEndsAtMs - localEndsAtMs).abs() > 2000) {
          AppLogger.instance.info(
            '$source: same session start; aligning endsAt to peer after pause/resume '
            '(delta=${((remoteEndsAtMs - localEndsAtMs) / 1000).toStringAsFixed(1)}s)',
          );
          await ref.alignRemoteStart(
            remoteStartedAt,
            durationSec: remoteDurationSec,
          );
        }
      }
      return;
    }

    // ── Shorter-Wins: compare endsAt (absolute wall-clock finish time) ──
    if (remoteDurationSec != null && remoteDurationSec > 0) {
      final int localTotalSec = ref.currentState().totalSec;
      final int localEndsAtMs =
          localStartedAt.millisecondsSinceEpoch +
          (localTotalSec + ref.currentState().pausedAccumSec) * 1000;
      final int remoteEndsAtMs =
          remoteStartedAt.millisecondsSinceEpoch + remoteDurationSec * 1000;
      final int diffMs = remoteEndsAtMs - localEndsAtMs;

      // Within 2 s → treat as same (clock-skew / rounding noise).
      if (diffMs.abs() <= 2000) return;

      if (diffMs < 0) {
        // Remote ends sooner → remote wins; adopt it so this device
        // catches up to the shorter remaining time.
        // "사용한 시간은 되돌릴 수 없다" — we only ever move endsAt EARLIER.
        final double remoteSec =
            (remoteEndsAtMs - DateTime.now().millisecondsSinceEpoch) / 1000;
        final double localSec =
            (localEndsAtMs - DateTime.now().millisecondsSinceEpoch) / 1000;
        AppLogger.instance.info(
          '$source: shorter-wins — remote $mode ends sooner '
          '(remote≈${remoteSec.toStringAsFixed(0)}s, local≈${localSec.toStringAsFixed(0)}s remaining, '
          'diff=${(-diffMs / 1000).toStringAsFixed(1)}s) → adopting remote session',
        );
        await ref.stopToIdle(suppressAutoStart: true, stopReason: 'automatic');
        if (mode == 'focus') {
          await ref.startFocusRemote(
            startedAt: remoteStartedAt,
            durationSecOverride: remoteDurationSec,
          );
        } else {
          await ref.startBreakRemote(
            startedAt: remoteStartedAt,
            durationSecOverride: remoteDurationSec,
          );
        }
      } else {
        // Local ends sooner → local wins; peer is expected to adopt ours
        // when it next receives this device's push.
        final double localSec =
            (localEndsAtMs - DateTime.now().millisecondsSinceEpoch) / 1000;
        final double remoteSec =
            (remoteEndsAtMs - DateTime.now().millisecondsSinceEpoch) / 1000;
        AppLogger.instance.info(
          '$source: shorter-wins — local $mode ends sooner '
          '(local≈${localSec.toStringAsFixed(0)}s, remote≈${remoteSec.toStringAsFixed(0)}s remaining) '
          '→ keeping local; peer should defer on its side',
        );
      }
      return;
    }

    // ── Fallback (no remoteDurationSec): earlier startedAt wins ──
    // (conservative: cannot compare remaining time without remote duration)
    if (startDiffMs.abs() <= 1000) return;
    if (startDiffMs > 0) {
      AppLogger.instance.info(
        '$source: fallback earlier-start — local $mode (started $localStartedAt) is NEWER than '
        'remote ($remoteStartedAt); no remoteDurationSec → adopting remote',
      );
      await ref.stopToIdle(suppressAutoStart: true, stopReason: 'automatic');
      if (mode == 'focus') {
        await ref.startFocusRemote(
          startedAt: remoteStartedAt,
          durationSecOverride: remoteDurationSec,
        );
      } else {
        await ref.startBreakRemote(
          startedAt: remoteStartedAt,
          durationSecOverride: remoteDurationSec,
        );
      }
    } else {
      AppLogger.instance.info(
        '$source: fallback earlier-start — local $mode (started $localStartedAt) is EARLIER than '
        'remote ($remoteStartedAt); no remoteDurationSec → keeping local',
      );
    }
  }

  /// `endsAt - startsAt`, in whole seconds, or null when either side is
  /// missing or the pair is nonsensical (non-positive, or longer than the
  /// 6h ceiling TimerEngine's own sanitizers use). Shared by both sync
  /// channels so they agree on how a peer's session length is read off the
  /// wire — see @incident 2026-08-27.
  static int? remoteSessionDurationSec(int? startsAtMs, int? endsAtMs) {
    if (startsAtMs == null || endsAtMs == null) return null;
    final int sec = ((endsAtMs - startsAtMs) / 1000).round();
    if (sec <= 0 || sec > 6 * 60 * 60) return null;
    return sec;
  }

  Future<Map<String, Object?>> buildSnapshot(TimerEngineRef ref) async {
    final TimerState state = ref.currentState();
    final SessionDurations durations = ref.currentDurations();
    final String deviceId = await _deviceId;
    // World-clock-corrected — every timestamp this snapshot pushes
    // (updatedAt/startsAt/endsAt) is anchored to true time, not this
    // device's possibly-skewed system clock. See WorldClockService.
    final DateTime nowDt = WorldClockService.instance.now().toLocal();
    final int now = nowDt.millisecondsSinceEpoch;
    final List<NoLockSlot> noLockSlots =
        _container?.read(noLockScheduleProvider) ?? const <NoLockSlot>[];
    final int noLockUpdatedAt = await _settings.getInt(
      SettingsService.kNoLockScheduleUpdatedAt,
      0,
    );

    final String mode = switch (state.phase) {
      TimerPhase.idle => 'idle',
      TimerPhase.focusRunning => 'focus',
      TimerPhase.breakRunning => 'break',
    };
    final int? startsAt = state.currentSessionStartedAt?.millisecondsSinceEpoch;
    final int? endsAt = startsAt != null
        ? startsAt + (state.totalSec + state.pausedAccumSec) * 1000
        : null;

    // v2 blue-cloud field-merge: timer.updatedAt/updatedBy = the LOGICAL
    // phase-change identity (see SettingsService.kTimerLogicalUpdatedAtMs),
    // never `now`. Falls back to now/self only before the first phase change
    // this install has seen.
    final int timerLogicalUpdatedAt = await _settings.getInt(
      SettingsService.kTimerLogicalUpdatedAtMs,
      now,
    );
    final String timerLogicalUpdatedByRaw =
        (await _settings.getString(
          SettingsService.kTimerLogicalUpdatedBy,
          'local',
        )) ??
        'local';
    final String timerLogicalUpdatedBy =
        (timerLogicalUpdatedByRaw.isEmpty ||
            timerLogicalUpdatedByRaw == 'local')
        ? deviceId
        : timerLogicalUpdatedByRaw;

    final bool lockEnabled = await _settings.getBool(
      SettingsService.kBreakLockComputerEnabled,
      false,
    );
    final bool strictLockEnabled = await _settings.getBool(
      SettingsService.kBreakStrictLockEnabled,
      false,
    );
    final bool lockScheduleEnabled = await _settings.getBool(
      SettingsService.kBreakLockScheduleEnabled,
      false,
    );
    final int lockScheduleStartMin = await _settings.getInt(
      SettingsService.kBreakLockScheduleStartMin,
      9 * 60,
    );
    final int lockScheduleEndMin = await _settings.getInt(
      SettingsService.kBreakLockScheduleEndMin,
      18 * 60,
    );
    final String lockScheduleDaysCsv =
        await _settings.getString(
          SettingsService.kBreakLockScheduleDays,
          '1,2,3,4,5',
        ) ??
        '1,2,3,4,5';

    return <String, Object?>{
      'version': kSchemaVersion,
      'generatedAt': now,
      'deviceId': deviceId,
      'timerLogicalUpdatedAtMs': timerLogicalUpdatedAt,
      'timerLogicalUpdatedBy': timerLogicalUpdatedBy,
      // Publish only real keyboard/mouse input observed by the injected-input-filtered hook.
      'computerPresence': buildHumanInputPresenceSnapshot(
        hookInstalled: HumanInputPresenceService.instance.isInstalled,
        hasObservedGenuineInput:
            HumanInputPresenceService.instance.hasObservedGenuineInput,
        nowEpochMs: now,
        idleMs: HumanInputPresenceService.instance.msSinceLastGenuineInput(),
        inputSource: HumanInputPresenceService.instance.lastGenuineInputSource,
      ),
      // Time-sync health check (2026-07-29, see MAC_SYNC_HANDOFF.md §17-5/§18
      // — real incident where Mac displayed UTC instead of local time).
      // `generatedAt` alone is timezone-agnostic (epoch ms), so a receiver
      // can't tell "clock is wrong" apart from "this device just thinks
      // it's in a different timezone" without these two extra fields:
      // `tzOffsetMinutes` lets the receiver directly compare "your UTC
      // offset" vs "mine" (a mismatch there is the smoking gun), and
      // `localTimeLabel` is redundant with `generatedAt` by design — a
      // human glancing at the raw JSON/log can catch "this says 01:29 but
      // it's 11 AM here" instantly, without decoding epoch millis by hand
      // (exactly what took real back-and-forth to diagnose here). See
      // TimeSyncHealthService for how an incoming snapshot's fields are
      // checked automatically.
      'tzOffsetMinutes': nowDt.timeZoneOffset.inMinutes,
      'localTimeLabel': nowDt.toIso8601String(),
      'settings': <String, Object?>{
        ...await _settings.sharedSettingsSnapshot(),
        // @incident 2026-08-27 ("한쪽은 30분/10분, 한쪽은 45분/10분"): these two
        // fields are what the Mac app starts ITS OWN sessions from, so they
        // must carry the durations actually in force here RIGHT NOW —
        // i.e. after any DurationOverrideRule / Mac timeOverrides slot /
        // 공부 모드 extension — not the raw 설정 slider value. Pushing the raw
        // slider was the reason a 45분 시간대 rule on Windows still had Mac
        // starting 30분 sessions: Mac has no time-of-day override concept,
        // so it can only ever be right if the effective number reaches it.
        // The raw slider value is still published (as baseFocusMin/
        // baseBreakMin below) so nothing is lost.
        'focusMin': (await ref.effectiveFocusDurationSec() / 60).round(),
        'breakMin': (await ref.effectiveBreakDurationSec() / 60).round(),
        'baseFocusMin':
            ((await _settings.getInt(
                      SettingsService.kFocusDurationSec,
                      durations.focusSec,
                    )) /
                    60)
                .round(),
        'baseBreakMin':
            ((await _settings.getInt(
                      SettingsService.kBreakDurationSec,
                      durations.breakSec,
                    )) /
                    60)
                .round(),
        // Windows doesn't implement a long-break cycle yet — sent as
        // defaults purely so the shared settings object round-trips
        // without dropping fields the Mac app reads.
        'longBreakMin': 15,
        'sessionsUntilLongBreak': 4,
        'strictLockMode': strictLockEnabled,
        'strictLockUpdatedAt': await _settings.getInt(
          SettingsService.kBreakStrictLockUpdatedAt,
          0,
        ),
        'lockComputerOnBreak': lockEnabled,
        'breakPauseEnabled': await _settings.getBool(
          SettingsService.kBreakPauseEnabled,
          true,
        ),
        'breakShakePauseEnabled': await _settings.getBool(
          SettingsService.kBreakShakePauseEnabled,
          true,
        ),
        'soundEnabled': await _settings.getBool(
          SettingsService.kBreakMusicEnabled,
          true,
        ),
        'themeMode': await _settings.getString(
          SettingsService.kThemeMode,
          'system',
        ),
        'language': await _settings.getString(
          SettingsService.kAppLanguage,
          'ko',
        ),
        'lockMode': <String, Object?>{
          'enabled': lockEnabled,
          // Explicit user-requested all-device releases are temporary state,
          // not a permanent lock preference. Device-only QA entries are
          // filtered by LockExceptionService before they reach this payload.
          'temporaryUnlockUntil': await LockExceptionService.instance
              .sharedUnlockUntil(),
          'temporaryExceptions': await LockExceptionService.instance
              .sharedForSnapshot(),
          // Echoed back VERBATIM (never reconstructed) — see
          // [MacLockWindowService]/kMacLockWindowsJson's doc. Was
          // unconditionally `[]` before 2026-08-10, which silently dropped
          // whatever Mac had sent on every round-trip.
          'activeWindows': await MacLockWindowService.instance.rawForSnapshot(),
          'excludedApps': <String>['Phone', 'YouTube Music'],
          // Windows-only fields added 2026-07-28 (SYNC_BLUEPRINT.md item 5/6/7) —
          // Mac has no equivalent yet, so this is PUSH-ONLY (visible in the
          // server's state/log, additive-merge preserved) until Mac implements
          // matching settings; Windows never reads these back from a remote
          // peer, exactly like `mirrorRemoteEnabled`'s conservative precedent.
          // Do NOT auto-apply an incoming value to local settings without a
          // dedicated updatedAt-gated apply path (see no_lock_schedule_service.dart
          // for that pattern) — a remote device silently flipping hard-lock
          // on/off locally would be a safety regression, not a convenience.
          'strictLockEnabled': strictLockEnabled, // "하드 잠금" (키보드 차단), point 6
          // Own updatedAt so a receiver can tell "this is a genuinely newer
          // toggle" from "this is the same value being echoed back" — see
          // applyRemoteStrictLock below and @incident 2026-08-04.
          'strictLockUpdatedAt': await _settings.getInt(
            SettingsService.kBreakStrictLockUpdatedAt,
            0,
          ),
          'schedule': <String, Object?>{
            // "스케줄로 인한 컴터 잠금" — 몇시~몇시에만 lockMode를 적용할지, point 7
            'enabled': lockScheduleEnabled,
            'startMinute': lockScheduleStartMin,
            'endMinute': lockScheduleEndMin,
            'days': lockScheduleDaysCsv
                .split(',')
                .map((String s) => int.tryParse(s.trim()) ?? -1)
                .toList(),
            // Own updatedAt (2026-08-12), same role as strictLockUpdatedAt
            // above — lets applyRemoteLockSchedule tell a genuinely newer
            // remote change from an echo of what we just sent.
            'scheduleUpdatedAt': await _settings.getInt(
              SettingsService.kBreakLockScheduleUpdatedAt,
              0,
            ),
          },
        },
        'noLockSchedule': <String, Object?>{
          'updatedAt': noLockUpdatedAt,
          'slots': <Object?>[
            for (final NoLockSlot slot in noLockSlots) slot.toJson(),
          ],
        },
        // Echoed back VERBATIM — see [TimeOverrideService]/kMacTimeOverridesJson's
        // doc for why this is never reconstructed from Windows' own model.
        'timeOverrides': await TimeOverrideService.instance.rawForSnapshot(),
      },
      'timer': <String, Object?>{
        'mode': mode,
        'running': state.phase != TimerPhase.idle && !state.isPaused,
        'stopReason': state.phase == TimerPhase.idle ? state.stopReason : null,
        'pauseReason': state.isPaused
            ? (state.isIdlePaused ? 'auto-idle' : 'user')
            : null,
        'startsAt': startsAt,
        'endsAt': endsAt,
        // v2 blue-cloud field-merge (SYNC_V2_BLUECLOUD.md): the LOGICAL time
        // this phase last changed + who changed it — NOT `now`. Re-stating an
        // unchanged phase must send the SAME timestamp every push so the
        // worker can reject a stale peer re-asserting an old state with a
        // fresh clock. 'local' → this device's id; a value set by
        // _adoptRemoteTimerOriginIfConverged is the peer's, kept verbatim so
        // both devices carry one identical timestamp for a shared session.
        'updatedAt': timerLogicalUpdatedAt,
        'updatedBy': timerLogicalUpdatedBy,
        'timerLogicalUpdatedAtMs': timerLogicalUpdatedAt,
        'timerLogicalUpdatedBy': timerLogicalUpdatedBy,
        // Mac's long-break timing (mode%sessionsUntilLongBreak==0) needs this
        // to stay in sync — see kCompletedFocusCount's doc.
        'completedFocusCount': await _settings.getInt(
          SettingsService.kCompletedFocusCount,
          0,
        ),
      },
      'sessions': <Object?>[],
      // Namespaced per MAC_SYNC_HANDOFF.md §6's additive-merge rule: a
      // top-level field the Mac app doesn't recognize is preserved as-is by
      // the server's deepMergeAdditive(), never dropped, even though Mac has
      // no UI for tag goals/composition yet. Only non-default goals/links
      // are included, so this stays empty (and cheap) for most snapshots.
      'windowsTagData': await _buildTagDataForSync(),
      'pomodoroLastUsedAt': now,
      // "스케줄은 둘 다 완전히 동기화가 되어야 돼" (2026-07-29 user request) — only
      // 'local'-sourced rules are pushed (never re-push what THIS device
      // received from the other, which would ping-pong forever). See
      // ScheduledBreakRuleService/DurationOverrideService.applyFromSync for
      // the receiving side.
      'scheduledBreakRules': await _buildScheduledBreakRulesForSync(),
      'durationOverrideRules': await _buildDurationOverrideRulesForSync(),
    };
  }

  Future<Map<String, Object?>> _buildScheduledBreakRulesForSync() async {
    final List<ScheduledBreakRule> rules =
        _container?.read(scheduledBreakRulesProvider) ??
        const <ScheduledBreakRule>[];
    final int updatedAt = await _settings.getInt(
      SettingsService.kScheduledBreakRulesUpdatedAt,
      0,
    );
    return <String, Object?>{
      'updatedAt': updatedAt,
      'rules': <Object?>[
        for (final ScheduledBreakRule r in rules)
          if (r.source == 'local') r.toJson(),
      ],
    };
  }

  Future<Map<String, Object?>> _buildDurationOverrideRulesForSync() async {
    final List<DurationOverrideRule> rules =
        _container?.read(durationOverrideRulesProvider) ??
        const <DurationOverrideRule>[];
    final int updatedAt = await _settings.getInt(
      SettingsService.kDurationOverrideRulesUpdatedAt,
      0,
    );
    return <String, Object?>{
      'updatedAt': updatedAt,
      'rules': <Object?>[
        for (final DurationOverrideRule r in rules)
          if (r.source == 'local') r.toJson(),
      ],
    };
  }

  Future<Map<String, Object?>> _buildTagDataForSync() async {
    final SessionRepository repo = SessionRepository.instance;
    final Map<String, Map<String, Object?>> goals = await repo.allTagGoals();
    final Map<String, Map<String, double>> links = await repo.allTagLinks();
    return <String, Object?>{'tagGoals': goals, 'tagLinks': links};
  }
}

/// Thin seam so MacSyncService doesn't need to import Riverpod/hold a
/// ProviderContainer directly — main.dart supplies a small adapter over
/// the real providers at startup.
abstract class TimerEngineRef {
  TimerState currentState();
  TimerPhase currentPhase() => currentState().phase;
  SessionDurations currentDurations();
  Future<void> startFocus({DateTime? startedAt});

  /// Mirrors a remote device's focus start, tagging the resulting local
  /// session as [TimerState.remoteMirrored] — see
  /// [MacSyncService.applyRemoteMode]'s 2026-07-29 incident note. Never
  /// call this for a locally-initiated start (button press, local
  /// auto-timer); use [startFocus] for that.
  Future<void> startFocusRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  });
  Future<void> stopToIdle({
    bool suppressAutoStart = false,
    String stopReason = 'user',
    bool recordAsManualStop = true,
  });
  void suppressAutoStartUntilExplicitStart();

  /// Mirrors a remote device's break start — see
  /// [MacSyncService.applyRemoteMode] and [TimerEngine.startBreakFromRemote].
  Future<void> startBreakRemote({
    DateTime? startedAt,
    int? durationSecOverride,
  });

  /// The focus/break lengths this device would use for a session started
  /// right now, override rules included — published in [buildSnapshot] so
  /// the peer can match them (@incident 2026-08-27).
  Future<int> effectiveFocusDurationSec();
  Future<int> effectiveBreakDurationSec();

  /// Mirrors a remote device pausing its focus session (e.g. it auto-paused
  /// for being away) — reuses [TimerEngine.pauseForIdle], which already
  /// no-ops safely if the local phase isn't focusRunning. See
  /// [MacSyncService.applyRemoteMode]'s 2026-07-29 incident note.
  Future<void> pauseRemote();

  /// Mirrors a remote device resuming a focus session this side had paused
  /// to match. Only called for a session whose identity matches the peer.
  Future<void> resumeRemote();
  void markSessionAsShared();
  Future<void> alignRemoteStart(DateTime startedAt, {int? durationSec});
}
