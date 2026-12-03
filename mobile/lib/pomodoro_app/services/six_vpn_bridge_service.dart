import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/scheduled_break_rule.dart';
import 'app_logger.dart';
import 'settings_service.dart';
import 'windows_watchdog_service.dart';

/// Read-only, best-effort integration with the sibling 6VPN_Image_Blocker
/// app's loopback `UsageIngestServer` (127.0.0.1:17361..17372). Never
/// throws, never blocks the timer, degrades silently when 6VPN isn't
/// running. See BLUEPRINT.md / build brief section 8.
class SixVpnBridgeService {
  SixVpnBridgeService._();
  static final SixVpnBridgeService instance = SixVpnBridgeService._();

  static const int _kPortStart = 17361;
  static const int _kPortSpan = 12;
  static const Duration _kProbeTimeout = Duration(seconds: 2);
  // Shorter than either poller's own interval (AutoTimerService: 2s,
  // FocusIdleGuardService: 5s) so it never serves a stale answer within one
  // of THEIR ticks, but long enough to absorb the common case of both
  // asking "who's in the foreground" within the same second — see
  // [foregroundAppInfo]'s doc.
  static const Duration _kForegroundCacheTtl = Duration(milliseconds: 1500);

  int? _connectedPort;
  DateTime? _lastProbeAt;
  Timer? _probeTimer;
  ForegroundAppInfo? _foregroundCache;
  DateTime? _foregroundCachedAt;
  bool Function()? isStrictScheduledLockActive;

  int? get connectedPort => _connectedPort;
  bool get isConnected => _connectedPort != null;
  DateTime? get lastProbeAt => _lastProbeAt;

  static bool shouldAllowGameUnblock({required bool strictScheduledLockActive}) =>
      !strictScheduledLockActive;

  bool get _blockedByStrictScheduledLock =>
      isStrictScheduledLockActive?.call() == true;

  void startPeriodicProbing() {
    _probeTimer?.cancel();
    unawaited(probeOnce());
    _probeTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(probeOnce()),
    );
  }

  void stop() {
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  Future<void> probeOnce() async {
    _lastProbeAt = DateTime.now();
    // Piggybacks on this existing 30s tick rather than adding a new
    // Timer.periodic — see WindowsWatchdogService.healStrayPauseIfAny's doc
    // for why a startup-only check isn't enough (@incident 2026-07-29).
    unawaited(WindowsWatchdogService.instance.healStrayPauseIfAny());
    // Prefer the already-known port first (fast path).
    if (_connectedPort != null && await _probePort(_connectedPort!)) {
      return;
    }
    for (int i = 0; i < _kPortSpan; i++) {
      final int port = _kPortStart + i;
      if (await _probePort(port)) {
        if (_connectedPort != port) {
          AppLogger.instance.info('6vpn_bridge: connected on port $port');
        }
        _connectedPort = port;
        return;
      }
    }
    if (_connectedPort != null) {
      AppLogger.instance.info(
        '6vpn_bridge: disconnected (no port answered health check)',
      );
    }
    _connectedPort = null;
  }

  Future<bool> _probePort(int port) async {
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/health'))
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode != HttpStatus.ok) return false;
      final String body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(_kProbeTimeout);
      final Object? decoded = jsonDecode(body);
      return decoded is Map && decoded['ok'] == true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Asks the connected 6VPN app to temporarily allow YouTube/Spotify for
  /// [duration] — called once when a break with music starts, so this app's
  /// own break-music playback doesn't get caught by 6VPN's own block rules.
  /// No-ops silently if 6VPN isn't running/connected; 6VPN auto-restores its
  /// block rules on its own after [duration] regardless of what this app
  /// does next, so there's nothing to "undo" here even if the break ends
  /// early via skip/pause.
  Future<void> requestBreakMusicUnblock(Duration duration) async {
    final int? port = _connectedPort;
    if (port == null) return;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(
            Uri.parse('http://127.0.0.1:$port/pomodoro/break-music-unblock'),
          )
          .timeout(_kProbeTimeout);
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode(<String, Object?>{
          'minutes': duration.inMinutes.clamp(1, 180),
        }),
      );
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode == HttpStatus.ok) {
        AppLogger.instance.info(
          '6vpn_bridge: requested break-music unblock (${duration.inMinutes}min)',
        );
      } else {
        AppLogger.instance.warn(
          '6vpn_bridge: break-music unblock request returned ${resp.statusCode}',
        );
      }
      await resp.drain<void>();
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: break-music unblock request failed: $e',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Asks the connected 6VPN app which process currently owns the
  /// foreground window (see its `/pomodoro/foreground-app` endpoint, added
  /// specifically for this feature — it reuses the same Win32 FFI read
  /// `UsageQuotaEnforcerService` already does for its own app-quota timer,
  /// so this app never needs its own OS-level window-inspection code).
  /// Returns null if 6VPN isn't connected, the platform isn't Windows, or
  /// the lookup failed for any reason (minimized/no foreground window,
  /// access denied, etc.) — callers must treat null as "nothing to sample
  /// this tick", never as a specific app.
  Future<String?> foregroundAppExeName() async =>
      (await foregroundAppInfo())?.exeName;

  /// Same lookup as [foregroundAppExeName] but also returns the full exe
  /// path — needed by [IconExtractionService] to pull the real app icon
  /// (a bare exe name isn't enough for Windows' icon-extraction APIs).
  ///
  /// Cached for [_kForegroundCacheTtl]: [FocusIdleGuardService] (every 5s)
  /// and [AutoTimerService] (every 2s) both need "who's in the foreground
  /// right now" on their own poll cadences, and previously each hit 6VPN's
  /// `/pomodoro/foreground-app` independently — two separate loopback HTTP
  /// round-trips doing the exact same lookup within the same second, purely
  /// because nobody shared the answer (user request: "6vpn블락커 통해서 가져오는걸로
  /// 통일, 스캔을 두번이나 하느라 효율 낮추지 않도록"). A short TTL means whichever
  /// service asks first pays the round-trip and the other one (asking a
  /// moment later, same tick window) gets the same answer for free.
  Future<ForegroundAppInfo?> foregroundAppInfo() async {
    final DateTime? cachedAt = _foregroundCachedAt;
    if (cachedAt != null &&
        DateTime.now().difference(cachedAt) < _kForegroundCacheTtl) {
      return _foregroundCache;
    }
    final int? port = _connectedPort;
    if (port == null) {
      _foregroundCache = null;
      _foregroundCachedAt = DateTime.now();
      return null;
    }
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/pomodoro/foreground-app'))
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode != HttpStatus.ok) return _cacheForeground(null);
      final String body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(_kProbeTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map || decoded['ok'] != true)
        return _cacheForeground(null);
      final Object? exe = decoded['appExe'];
      if (exe is! String || exe.isEmpty) return _cacheForeground(null);
      final Object? path = decoded['path'];
      return _cacheForeground(
        ForegroundAppInfo(
          exeName: exe,
          path: path is String && path.isNotEmpty ? path : null,
        ),
      );
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: /pomodoro/foreground-app failed: $e',
      );
      return _cacheForeground(null);
    } finally {
      client.close(force: true);
    }
  }

  ForegroundAppInfo? _cacheForeground(ForegroundAppInfo? info) {
    _foregroundCache = info;
    _foregroundCachedAt = DateTime.now();
    return info;
  }

  /// Single, shared answer to "is whatever's currently happening at the
  /// keyboard/mouse actually the user, or an automation tool (AI coding
  /// assistant, etc.) driving its own `SendInput`?" — used to decide
  /// whether current OS-wide input activity should count as genuine
  /// presence anywhere in the app.
  ///
  /// Previously [FocusIdleGuardService] carried its own private copy of
  /// this exact exclude-list check, and nothing gated [AutoTimerService]'s
  /// "sustained activity -> auto-start focus" streak at all — so an AI
  /// coding assistant left running unattended (@incident 2026-07-27g:
  /// "AI가 작업중이고 사용자의 개입이 없을 경우") could both (a) auto-start a focus
  /// session the user never asked for, and (b) keep an idle-pause from ever
  /// firing during one already running, since neither read the foreground
  /// app before this. Centralizing here means every caller gets the same
  /// answer, and thanks to [foregroundAppInfo]'s cache, asking twice in the
  /// same tick window costs one 6VPN round-trip, not two.
  ///
  /// Fails open (false = "trust it, this is genuine") whenever there's no
  /// positive signal otherwise: 6VPN not connected, lookup failed, or the
  /// exclude list is empty — so this filter can never make presence
  /// detection worse than before it existed.
  Future<bool> isForegroundExcludedNow() async {
    if (!isConnected) return false;
    final ForegroundAppInfo? info = await foregroundAppInfo();
    final String? exe = info?.exeName;
    if (exe == null || exe.isEmpty) return false;
    final String listCsv =
        await SettingsService.instance.getString(
          SettingsService.kFocusPresenceExcludedApps,
          'claude.exe',
        ) ??
        'claude.exe';
    final Set<String> excluded = listCsv
        .split(',')
        .map((String s) => s.trim().toLowerCase())
        .where((String s) => s.isNotEmpty)
        .toSet();
    return excluded.contains(exe.toLowerCase());
  }

  /// Pushes "컴퓨터 사용 금지 시간" rules (those with `syncToSixVpn: true`) to
  /// 6VPN so it also blocks during those windows — see
  /// ScheduledBreakRuleService._save. Wholesale-replaces 6VPN's stored
  /// pomodoro-origin rule set with exactly this list every call (no diffing
  /// needed; the list is always small). No-ops silently if 6VPN isn't
  /// connected — the rule still fires locally (this app's own strict lock)
  /// even if the 6VPN side never applied.
  Future<void> pushComputerBlockSchedule(List<ScheduledBreakRule> rules) async {
    final int? port = _connectedPort;
    if (port == null) return;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(
            Uri.parse(
              'http://127.0.0.1:$port/pomodoro/computer-block-schedule',
            ),
          )
          .timeout(_kProbeTimeout);
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode(<String, Object?>{
          'rules': rules
              .map(
                (ScheduledBreakRule r) => <String, Object?>{
                  'id': r.id,
                  'label': r.label ?? '컴퓨터 사용 금지 시간',
                  'days': r.days.toList(),
                  'startMinute': r.startMinute,
                  'durationMin': r.durationMin,
                  'repeatEveryMin': r.repeatEveryMin,
                  'enabled': r.enabled,
                  'skipDates': r.skipDates.toList()..sort(),
                },
              )
              .toList(),
        }),
      );
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode == HttpStatus.ok) {
        AppLogger.instance.info(
          '6vpn_bridge: pushed ${rules.length} computer-block rule(s)',
        );
      } else {
        AppLogger.instance.warn(
          '6vpn_bridge: computer-block-schedule push returned ${resp.statusCode}',
        );
      }
      await resp.drain<void>();
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: computer-block-schedule push failed: $e',
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Pulls "컴퓨터 사용 금지 시간" rules created via 6VPN's own chat interface.
  /// Returns null (not empty list) on any failure/disconnection so callers
  /// can distinguish "6VPN has zero chat-created rules" from "couldn't
  /// reach 6VPN, don't overwrite what we already merged in".
  Future<List<ScheduledBreakRule>?> fetchComputerBlockSchedule() async {
    final int? port = _connectedPort;
    if (port == null) return null;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .getUrl(
            Uri.parse(
              'http://127.0.0.1:$port/pomodoro/computer-block-schedule',
            ),
          )
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode != HttpStatus.ok) return null;
      final String body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(_kProbeTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map || decoded['ok'] != true || decoded['rules'] is! List)
        return null;
      final List<ScheduledBreakRule> out = <ScheduledBreakRule>[];
      for (final Object? raw in decoded['rules'] as List) {
        if (raw is! Map) continue;
        // Only chat-created rules are pulled in — pomodoro-origin ones we
        // just pushed would otherwise echo straight back as duplicates.
        if (raw['source'] != 'chat') continue;
        try {
          final Object? daysRaw = raw['days'];
          if (daysRaw is! List) continue;
          out.add(
            ScheduledBreakRule(
              id: 'sixvpn_${raw['id']}',
              days: daysRaw.map((Object? e) => (e as num).toInt()).toSet(),
              startMinute: (raw['startMinute'] as num).toInt(),
              durationMin: (raw['durationMin'] as num).toInt(),
              repeatEveryMin: (raw['repeatEveryMin'] as num?)?.toInt() ?? 0,
              enabled: raw['enabled'] as bool? ?? true,
              label: (raw['label'] as String?) ?? '컴퓨터 사용 금지 시간 (6VPN)',
              strictLock: true,
              syncToSixVpn: false,
              source: 'sixvpn',
            ),
          );
        } catch (_) {
          continue;
        }
      }
      return out;
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: computer-block-schedule fetch failed: $e',
      );
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 게임 보상 모드 (2026-07-28): 지갑 잔액이 있는 동안 6VPN에 [exeNames]를
  /// [minutes]분간 임시 해제해달라고 요청 — 실제 차단/해제 판단은 항상 6VPN이
  /// 소유(`GameRewardBridgeService.exemptExeNow`), 여기서는 요청만 보낸다.
  Future<bool> gameUnblock(
    List<String> exeNames, {
    required int minutes,
  }) async {
    if (_blockedByStrictScheduledLock) {
      AppLogger.instance.warn(
        '6vpn_bridge: game-unblock blocked while strict scheduled lock is active ($exeNames)',
      );
      return false;
    }
    final int? port = _connectedPort;
    if (port == null || exeNames.isEmpty) return false;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(Uri.parse('http://127.0.0.1:$port/pomodoro/game-unblock'))
          .timeout(_kProbeTimeout);
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode(<String, Object?>{
          'exeNames': exeNames,
          'minutes': minutes.clamp(1, 1440),
        }),
      );
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (e) {
      AppLogger.instance.warn('6vpn_bridge: game-unblock request failed: $e');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 지갑 잔액이 소진되는 즉시 [exeNames]를 다시 차단하도록 요청.
  Future<bool> gameReblock(List<String> exeNames) async {
    final int? port = _connectedPort;
    if (port == null || exeNames.isEmpty) return false;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(Uri.parse('http://127.0.0.1:$port/pomodoro/game-reblock'))
          .timeout(_kProbeTimeout);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(<String, Object?>{'exeNames': exeNames}));
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (e) {
      AppLogger.instance.warn('6vpn_bridge: game-reblock request failed: $e');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// "게임 프리셋 전체 일시중지/재개" — 6VPN에 이름이 "게임"/"game"을 포함하는
  /// 스케줄 전체를 [minutes]분간(생략 시 무기한) 풀어달라고 요청.
  Future<bool> gamePresetPause({int? minutes}) async {
    if (_blockedByStrictScheduledLock) {
      AppLogger.instance.warn(
        '6vpn_bridge: game-preset-pause blocked while strict scheduled lock is active',
      );
      return false;
    }
    final int? port = _connectedPort;
    if (port == null) return false;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(
            Uri.parse('http://127.0.0.1:$port/pomodoro/game-preset-pause'),
          )
          .timeout(_kProbeTimeout);
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode(<String, Object?>{
          if (minutes != null) 'minutes': minutes.clamp(1, 1440),
        }),
      );
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: game-preset-pause request failed: $e',
      );
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> gamePresetResume() async {
    final int? port = _connectedPort;
    if (port == null) return false;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .postUrl(
            Uri.parse('http://127.0.0.1:$port/pomodoro/game-preset-resume'),
          )
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (e) {
      AppLogger.instance.warn(
        '6vpn_bridge: game-preset-resume request failed: $e',
      );
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 현재 게임 프리셋 일시중지 여부 + 임시 해제된 exe 목록. 실패 시 null.
  Future<GameStatus?> gameStatus() async {
    final int? port = _connectedPort;
    if (port == null) return null;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/pomodoro/game-status'))
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode != HttpStatus.ok) return null;
      final String body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(_kProbeTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map || decoded['ok'] != true) return null;
      return GameStatus(
        gamePresetPaused: decoded['gamePresetPaused'] == true,
        exemptExeNames: (decoded['exemptExeNames'] is List)
            ? (decoded['exemptExeNames'] as List).whereType<String>().toList()
            : const <String>[],
      );
    } catch (e) {
      AppLogger.instance.warn('6vpn_bridge: game-status fetch failed: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Sums the `seconds` of `/recent` events whose `at` falls within
  /// [since, now]. Returns null on any failure (no-op, caller should keep
  /// the previously-stored value rather than overwrite with 0).
  Future<int?> distractionSecondsSince(DateTime since) async {
    final int? port = _connectedPort;
    if (port == null) return null;
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final HttpClientRequest req = await client
          .getUrl(Uri.parse('http://127.0.0.1:$port/recent'))
          .timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      if (resp.statusCode != HttpStatus.ok) return null;
      final String body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(_kProbeTimeout);
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map || decoded['events'] is! List) return null;
      final List<dynamic> events = decoded['events'] as List<dynamic>;
      int total = 0;
      final DateTime now = DateTime.now();
      for (final dynamic e in events) {
        if (e is! Map) continue;
        final String? atStr = e['at'] as String?;
        final Object? secObj = e['seconds'];
        if (atStr == null || secObj == null) continue;
        final DateTime? at = DateTime.tryParse(atStr);
        if (at == null) continue;
        if (at.isBefore(since) || at.isAfter(now)) continue;
        final int seconds = secObj is int
            ? secObj
            : (secObj is num ? secObj.toInt() : 0);
        total += seconds;
      }
      return total;
    } catch (e) {
      AppLogger.instance.warn('6vpn_bridge: /recent failed: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }
}

class ForegroundAppInfo {
  const ForegroundAppInfo({required this.exeName, this.path});
  final String exeName;
  final String? path;
}

class GameStatus {
  const GameStatus({
    required this.gamePresetPaused,
    required this.exemptExeNames,
  });
  final bool gamePresetPaused;
  final List<String> exemptExeNames;
}
