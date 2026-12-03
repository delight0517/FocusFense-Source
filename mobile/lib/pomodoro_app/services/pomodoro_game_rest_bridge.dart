import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'app_logger.dart';
import 'six_vpn_bridge_service.dart';
import '../models/focus_rest_schedule.dart';
import '../modules/focus_rest/focus_rest_module_host.dart';
import '../models/rest_activity_clock.dart';
import '../models/activity_rest_cycle.dart';
import '../models/game_rest_forecast.dart';
import 'settings_service.dart';
import 'game_rest_policy_module.dart';
import 'notification_service.dart';

/// Read-only authenticated FocusFense activity. User-classified leisure
/// schedules cover apps/sites; exact fresh limited games count automatically.
class PomodoroGameRestBridge {
  PomodoroGameRestBridge._();
  static final instance = PomodoroGameRestBridge._();

  /// Profile path is shared by packaged Codex and normal desktop apps.
  /// Legacy LocalAppData can be redirected by MSIX, yielding a different token.
  static Future<String> readControlToken({
    Map<String, String>? environment,
  }) async {
    final env = environment ?? Platform.environment;
    final profile = env['USERPROFILE'];
    final local = env['LOCALAPPDATA'];
    final paths = [
      if (profile != null) '$profile/.focusfense/control.token',
      if (local != null) '$local/SixVPNBlocker/focusfense_cli.token',
    ];
    for (final path in paths) {
      try {
        final token = (await File(path).readAsString()).trim();
        if (RegExp(r'^[A-Za-z0-9_=-]{32,256}$').hasMatch(token)) return token;
      } on FileSystemException {
        // Older FocusFense only supplies the legacy credential.
      }
    }
    throw const FormatException('FocusFense local credential unavailable');
  }

  Timer? _timer;
  Future<void>? _pending;
  Future<void> Function(bool active)? _onChanged;
  bool Function()? isStrictScheduledLockActive;
  bool active = false;
  DateTime? _lastPositiveAt;
  bool _transitionPending = false;
  GameRestForecast? gameForecast;
  final ValueNotifier<bool> activeChanges = ValueNotifier(false);
  final ValueNotifier<int> activityChanges = ValueNotifier(0);
  FocusRestMatch? selectedActivity;
  final _restClock = RestActivityClock();
  final _restCycle = ActivityRestCycle();
  Future<int> Function()? readRequiredRestSeconds;
  bool _lastRestInProgress = false;
  bool get _blockedByStrictScheduledLock =>
      isStrictScheduledLockActive?.call() == true;
  int get restRemainingSec => _blockedByStrictScheduledLock
      ? 0
      : _restCycle.remainingSeconds(DateTime.now());
  int? get restStartedAtMs => _restCycle.startedAtMs;
  int get restRequiredSeconds =>
      _restCycle.startedAtMs == null || _restCycle.endsAtMs == null
      ? 0
      : (_restCycle.endsAtMs! - _restCycle.startedAtMs!) ~/ 1000;
  bool get restInProgress =>
      !_blockedByStrictScheduledLock && (active || restRemainingSec > 0);
  bool _clockLoaded = false;
  String readStatus = 'not-read';
  bool configured = false;
  bool selectionEnabled = false;
  int selectedScheduleCount = 0;
  Future<void> Function(String promptKey, String title, String body)?
  notifyClassification;
  // `active` is derived from a selected leisure schedule or an exact fresh
  // limited-game observation, independently of manual classification.
  bool get selectedRestActive => !_blockedByStrictScheduledLock && active;
  String get restLabel =>
      gameForecast?.title ?? selectedActivity?.scheduleName ?? '활동 정보 확인 중';
  int get restElapsedSec => _restClock.elapsedSec;

  static bool shouldAllowGameRest({required bool strictScheduledLockActive}) =>
      !strictScheduledLockActive;

  static bool shouldEndLocalFocus({
    required bool remoteMirrored,
    required bool focusRunning,
    required bool restInProgress,
  }) => !remoteMirrored && focusRunning && restInProgress;

  static bool shouldCountAsRest(
    Object? response,
    FocusRestConfig config,
    DateTime now,
  ) => acceptsActive(response, now) || config.match(response, now) != null;

  static bool _matchesLimitedForegroundGame(Object? raw, DateTime now) {
    if (!hasFreshObservation(raw, now)) return false;
    final data = (raw as Map)['data'] as Map;
    if (data['active'] != true || data['enabled'] != true) return false;
    final activity = data['activity'] as Map;
    final executable = (activity['foregroundExecutable'] as String)
        .trim()
        .toLowerCase();
    final usageLimit = data['usageLimit'];
    if (executable.isEmpty || usageLimit is! Map) return false;
    return usageLimit['configured'] == true &&
        usageLimit['kind'] == 'pooled-daily-game' &&
        usageLimit['target'] is String &&
        (usageLimit['target'] as String).trim().toLowerCase() == executable &&
        usageLimit['maxSeconds'] is int &&
        (usageLimit['maxSeconds'] as int) > 0;
  }

  static bool acceptsActive(Object? raw, DateTime now) {
    if (raw is! Map || raw['ok'] != true || raw['resource'] != 'game-rest') {
      return false;
    }
    final data = raw['data'];
    if (data is! Map ||
        data['schemaVersion'] != 1 ||
        data['source'] != 'FocusFense' ||
        data['active'] != true) {
      return false;
    }
    final at = DateTime.tryParse('${data['observedAt']}');
    if (at == null) return false;
    final activity = data['activity'];
    if (activity is! Map ||
        activity['schemaVersion'] != 1 ||
        activity['processId'] is! int ||
        (activity['processId'] as int) <= 0 ||
        activity['foregroundExecutable'] is! String ||
        !_matchesLimitedForegroundGame(raw, now))
      return false;
    final activityAt = DateTime.tryParse('${activity['observedAt']}');
    if (activityAt == null) return false;
    final activityAge = now
        .toUtc()
        .difference(activityAt.toUtc())
        .inMilliseconds;
    if (activityAge < -2000 ||
        activityAge >
            GameRestPolicyModule.instance.profile.maxObservationAgeSeconds *
                1000)
      return false;
    final age = now.toUtc().difference(at.toUtc()).inMilliseconds;
    return age >= -2000 &&
        age <=
            GameRestPolicyModule.instance.profile.maxObservationAgeSeconds *
                1000;
  }

  /// Unknown transport/identity is distinct from a positively observed exit.
  static bool hasFreshObservation(Object? raw, DateTime now) {
    if (raw is! Map || raw['ok'] != true || raw['resource'] != 'game-rest')
      return false;
    final data = raw['data'];
    if (data is! Map ||
        data['schemaVersion'] != 1 ||
        data['source'] != 'FocusFense' ||
        data['active'] is! bool ||
        data['enabled'] is! bool)
      return false;
    final activity = data['activity'];
    if (activity is! Map ||
        activity['processId'] is! int ||
        (activity['processId'] as int) <= 0 ||
        activity['foregroundExecutable'] is! String ||
        (activity['foregroundExecutable'] as String).isEmpty)
      return false;
    for (final value in [data['observedAt'], activity['observedAt']]) {
      final at = DateTime.tryParse('$value');
      if (at == null) return false;
      final age = now.difference(at).inMilliseconds;
      if (age < -2000 ||
          age >
              GameRestPolicyModule.instance.profile.maxObservationAgeSeconds *
                  1000)
        return false;
    }
    return true;
  }

  Future<void> start(Future<void> Function(bool) onChanged) async {
    await GameRestPolicyModule.instance.restoreWatching(
      () => SettingsService.instance.getBool(
        'game_rest_policy_watch_enabled_v1',
        false,
      ),
    );
    _onChanged = onChanged;
    await refresh();
    _timer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(refresh()),
    );
  }

  Future<void> refresh() =>
      _pending ??= _read().whenComplete(() => _pending = null);

  Future<void> _suppressForStrictScheduledLock({
    String clockOwner = 'legacy-local',
  }) async {
    final bool hadState =
        active ||
        _lastRestInProgress ||
        _restCycle.remainingSeconds(DateTime.now()) > 0;
    _lastPositiveAt = null;
    _transitionPending = false;
    gameForecast = null;
    selectedActivity = null;
    readStatus = 'blocked-by-scheduled-lock';
    _restCycle.clear();
    _restClock.observe(
      active: false,
      account: clockOwner,
      now: DateTime.now(),
    );
    _lastRestInProgress = false;
    try {
      await SettingsService.instance.setString(
        'focus_rest_activity_clock_v1',
        jsonEncode(_restClock.toJson()),
      );
      await SettingsService.instance.setString(
        'activity_rest_cycle_v1',
        jsonEncode(_restCycle.toJson()),
      );
    } catch (_) {}
    if (active) {
      active = false;
      activeChanges.value = false;
    }
    if (hadState) {
      activityChanges.value++;
      AppLogger.instance.info(
        'game_rest: cleared and blocked while strict scheduled lock is active',
      );
    }
  }

  Future<void> _read() async {
    if (_blockedByStrictScheduledLock) {
      await _suppressForStrictScheduledLock();
      return;
    }
    bool next = false;
    bool observationKnown = false;
    GameRestForecast? nextForecast;
    readStatus = 'unavailable';
    FocusRestMatch? match;
    String? gameRestOwner;
    var config = const FocusRestConfig(ownerId: null, configured: true);
    try {
      config = await FocusRestModuleHost.instance.port.load();
    } catch (_) {
      /* Failed storage never leaves an old exemption armed. */
    }
    if (!_clockLoaded) {
      _clockLoaded = true;
      try {
        final raw = await SettingsService.instance.getString(
          'focus_rest_activity_clock_v1',
        );
        if (raw != null)
          _restClock.restore(jsonDecode(raw), config.ownerId, DateTime.now());
        final cycle = await SettingsService.instance.getString(
          'activity_rest_cycle_v1',
        );
        if (cycle != null)
          _restCycle.restore(
            jsonDecode(cycle),
            config.ownerId ?? 'legacy-local',
            DateTime.now(),
          );
      } catch (_) {
        /* An unavailable/corrupt clock never invents rest. */
      }
    }
    final port = SixVpnBridgeService.instance.connectedPort;
    if (Platform.isWindows && port != null) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      try {
        final token = await readControlToken();
        final request = await client
            .getUrl(Uri.parse('http://127.0.0.1:$port/control/state/game-rest'))
            .timeout(const Duration(seconds: 2));
        request.followRedirects = false;
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        final response = await request.close().timeout(
          const Duration(seconds: 2),
        );
        if (response.statusCode == HttpStatus.ok) {
          final body = await response
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 2));
          if (body.length <= 32768) {
            final decoded = jsonDecode(body);
            config = await FocusRestModuleHost.instance.port.load();
            if (_blockedByStrictScheduledLock) {
              await _suppressForStrictScheduledLock(
                clockOwner: config.ownerId ?? 'legacy-local',
              );
              return;
            }
            observationKnown = hasFreshObservation(decoded, DateTime.now());
            match = config.match(decoded, DateTime.now());
            final matchedRest = shouldCountAsRest(
              decoded,
              config,
              DateTime.now(),
            );
            final gameRest = acceptsActive(decoded, DateTime.now());
            next = matchedRest;
            if (next && match == null && decoded is Map) {
              final data = decoded['data'];
              final accountId = data is Map ? data['accountUserId'] : null;
              if (accountId is String && accountId.trim().isNotEmpty) {
                gameRestOwner = accountId.trim();
              }
            }
            if (gameRest) {
              nextForecast = GameRestForecast.fromResponse(
                decoded,
                DateTime.now(),
              );
            }
            if (gameRest && !matchedRest) {
              unawaited(_promptForLimitedGame(decoded));
              readStatus = 'awaiting-choice';
            } else {
              readStatus = next ? 'active' : 'inactive';
            }
          } else {
            readStatus = 'oversized-response';
          }
        } else {
          readStatus = 'http-${response.statusCode}';
        }
      } catch (_) {
        // Missing/offline/older FocusFense never invents a game-rest state.
        readStatus = 'read-failed';
      } finally {
        client.close(force: true);
      }
    }
    if (_blockedByStrictScheduledLock) {
      await _suppressForStrictScheduledLock(
        clockOwner: config.ownerId ?? 'legacy-local',
      );
      return;
    }
    final observedNow = DateTime.now();
    if (observationKnown) {
      _lastPositiveAt = next ? observedNow : null;
    } else {
      // Bound the exemption, but retain the original rest-cycle identity across
      // an outage. A failed read must never manufacture a fresh full rest.
      final last = _lastPositiveAt;
      next =
          active &&
          last != null &&
          observedNow.difference(last).inMilliseconds >= 0 &&
          observedNow.difference(last).inMilliseconds <= 15000;
      if (next) nextForecast = gameForecast;
    }
    final cycleOwner = gameRestOwner?.isNotEmpty == true
        ? 'focusfense:$gameRestOwner'
        : config.ownerId ?? 'legacy-local';
    var requiredRest = 0;
    if (next &&
        (_restCycle.startedAtMs == null ||
            _restCycle.owner != cycleOwner ||
            (!_restCycle.wasActive && restRemainingSec == 0))) {
      requiredRest =
          await (readRequiredRestSeconds?.call() ??
              SettingsService.instance.getInt(
                SettingsService.kBreakDurationSec,
                300,
              ));
    }
    if (observationKnown)
      _restCycle.observe(
        active: next,
        account: cycleOwner,
        requiredSeconds: requiredRest,
        now: DateTime.now(),
      );
    final inProgress = next || restRemainingSec > 0;
    final changed = next != active || inProgress != _lastRestInProgress;
    _lastRestInProgress = inProgress;
    configured = config.configured;
    selectionEnabled = config.enabled;
    selectedScheduleCount = config.selectedIds.length;
    _restClock.observe(
      active: next,
      account: config.ownerId ?? 'legacy-local',
      now: DateTime.now(),
    );
    try {
      await SettingsService.instance.setString(
        'focus_rest_activity_clock_v1',
        jsonEncode(_restClock.toJson()),
      );
      await SettingsService.instance.setString(
        'activity_rest_cycle_v1',
        jsonEncode(_restCycle.toJson()),
      );
    } catch (_) {
      /* Keep live foreground handling available if storage fails. */
    }
    gameForecast = nextForecast;
    selectedActivity = match;
    active = next;
    activeChanges.value = next;
    activityChanges.value++;
    if (changed) {
      AppLogger.instance.info(
        'game_rest: FocusFense activity ${active ? "entered" : "left"}',
      );
    }
    if (changed) _transitionPending = true;
    if (_transitionPending || inProgress) {
      try {
        await _onChanged?.call(active);
        _transitionPending = false;
      } catch (_) {
        _transitionPending = true;
        AppLogger.instance.warn(
          'game_rest: timer transition failed; next poll will retry',
        );
      }
    }
  }

  final Set<String> _promptedGameExecutables = {};

  Future<void> _promptForLimitedGame(Object? response) async {
    if (_blockedByStrictScheduledLock) return;
    final data = response is Map ? response['data'] : null;
    final activity = data is Map ? data['activity'] : null;
    final executable = activity is Map
        ? activity['foregroundExecutable']
        : null;
    final account = data is Map ? data['accountUserId'] : null;
    final title = data is Map ? data['activityTitle'] : null;
    if (executable is! String ||
        executable.trim().isEmpty ||
        account is! String ||
        account.trim().isEmpty)
      return;
    final normalized = executable.trim().toLowerCase();
    final promptKey = '${account.trim()}:$normalized';
    if (!_promptedGameExecutables.add(promptKey)) return;
    final activityTitle = title is String && title.trim().isNotEmpty
        ? title.trim()
        : normalized;
    const body =
        '이 앱에 FocusFense 게임 시간 한도가 있습니다. 처음 확인했어요. '
        '포모도로에서 여가로 분류할까요? 알림을 열어 여가/작업 중 선택해 주세요.';
    final notify = notifyClassification;
    if (notify != null) {
      await notify(promptKey, activityTitle, body);
    } else {
      await NotificationService.instance.show(
        '$activityTitle — 여가/작업을 선택해 주세요',
        body,
      );
    }
  }
}
