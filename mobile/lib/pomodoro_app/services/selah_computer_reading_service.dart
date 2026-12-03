import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_logger.dart';
import 'cloud_account_service.dart';
import 'settings_service.dart';
import 'timer_engine.dart';
import 'window_mode_controller.dart';

/// Windows consumer for Selah's same-account computer-reading request/session.
/// It never copies passage text or Selah notes into Pomodoro state.
class SelahComputerReadingService {
  SelahComputerReadingService._();
  static final SelahComputerReadingService instance =
      SelahComputerReadingService._();

  static const Duration pollInterval = Duration(seconds: 5);
  static const Duration requestMaxAge = Duration(minutes: 2);
  static const Duration heartbeatStaleAfter = Duration(seconds: 45);
  static const Duration resumeGrace = Duration(minutes: 7);
  static const String _lastRequestKey = 'selah_windows_last_request_id';
  static const String _holdStateKey = 'selah_windows_hold_state_v1';

  Timer? _pollTimer;
  ProviderContainer? _container;
  bool _polling = false;
  bool _disposed = false;
  DateTime? _nextPollAt;
  String? _heldSessionId;
  String? _heldTimerSessionId;
  TimerPhase? _heldPhase;
  bool _pausedBySelah = false;
  DateTime? _lastActiveSessionSeenAt;
  DateTime? _sessionExpiryAt;

  static Uri readingUri({required String requestId, String? sessionId}) =>
      Uri.https(
        'delight0517.github.io',
        '/selah-bible-meditation/',
        <String, String>{
          'homeAction': 'read',
          'openReading': '1',
          'requestId': requestId,
          if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        },
      );
  static bool isSessionActive(Map<String, Object?>? session, DateTime now) {
    if (session == null || session['id'] is! String) return false;
    final String status = session['status'] as String? ?? '';
    if (status == 'running') {
      final DateTime? lastSeen = _date(session['lastSeenAt']);
      return lastSeen != null && now.isBefore(lastSeen.add(resumeGrace));
    }
    if (status == 'paused') {
      final DateTime? grace = _date(session['resumeGraceUntil']);
      return grace != null && now.isBefore(grace);
    }
    return false;
  }

  static String? requestRejection(
    Map<String, Object?> request, {
    required DateTime now,
  }) {
    final String id = request['id'] as String? ?? '';
    final bool validUuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      caseSensitive: false,
    ).hasMatch(id);
    if (!validUuid ||
        request['action'] != 'open-reading' ||
        request['targetPlatform'] != 'windows') {
      return 'invalid-request';
    }
    final DateTime? created = _date(request['createdAt']);
    if (created == null ||
        created.isAfter(now.add(const Duration(seconds: 30))) ||
        now.difference(created) > requestMaxAge) {
      return 'request-expired';
    }
    return null;
  }

  static DateTime? _date(Object? value) {
    if (value is num) return DateTime.fromMillisecondsSinceEpoch(value.toInt());
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  void start(ProviderContainer container) {
    _container = container;
    _pollTimer?.cancel();
    _disposed = false;
    unawaited(_restoreLocalHold().then((_) => _poll()));
    _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(_poll()));
  }

  Future<void> _poll() async {
    if (_disposed || _polling) return;
    final DateTime now = DateTime.now();
    if (_nextPollAt != null && now.isBefore(_nextPollAt!)) {
      await _recoverExpiredHold();
      return;
    }
    if (!CloudAccountService.instance.isLoggedIn) {
      await _recoverExpiredHold();
      return;
    }
    final cloud = CloudAccountService.instance;
    final Duration cooldown = cloud.requestCooldown;
    if (cooldown > Duration.zero) {
      _nextPollAt = now.add(cooldown);
      await _recoverExpiredHold();
      return;
    }
    _polling = true;
    try {
      final Map<String, Object?> cloudState = await cloud.readCloudAppState(
        'selah',
      );
      _nextPollAt = null;
      await _handleRequest(cloudState['computerReadingRequest'], cloudState);
      final Object? raw = cloudState['computerReadingSession'];
      final Map<String, Object?>? session = raw is Map
          ? raw.cast<String, Object?>()
          : null;
      if (isSessionActive(session, DateTime.now())) {
        final DateTime now = DateTime.now();
        final DateTime? serverLastSeen = _date(session?['lastSeenAt']);
        final DateTime? serverGrace = _date(session?['resumeGraceUntil']);
        _lastActiveSessionSeenAt = serverLastSeen ?? now;
        _sessionExpiryAt = session?['status'] == 'paused'
            ? serverGrace
            : (serverLastSeen ?? now).add(resumeGrace);
        await _holdPomodoro(session!['id'] as String);
        if (_heldSessionId != null) await _persistHold();
      } else {
        _lastActiveSessionSeenAt = null;
        _sessionExpiryAt = null;
        if (_heldSessionId != null) await _releasePomodoro();
      }
    } catch (error) {
      await _recoverExpiredHold();
      final Duration backoff = cloud.requestCooldown;
      final Duration retryDelay = backoff > const Duration(seconds: 30)
          ? backoff
          : const Duration(seconds: 30);
      _nextPollAt = DateTime.now().add(retryDelay);
      AppLogger.instance.warn(
        'selah: Windows cloud poll failed '
        '(${cloud.safeCloudErrorLabel(error)}); retry in '
        '${retryDelay.inSeconds}s',
      );
    } finally {
      _polling = false;
    }
  }

  Future<void> _recoverExpiredHold() async {
    final DateTime? expiry =
        _sessionExpiryAt ?? _lastActiveSessionSeenAt?.add(resumeGrace);
    if (_heldSessionId != null &&
        expiry != null &&
        !DateTime.now().isBefore(expiry)) {
      await _releasePomodoro();
    }
  }

  Future<void> _handleRequest(Object? raw, Map<String, Object?> cloud) async {
    if (raw is! Map || raw['id'] is! String) return;
    final Map<String, Object?> request = raw.cast<String, Object?>();
    if (request['targetPlatform'] != 'windows') return;
    final String id = request['id'] as String;
    final String? rejection = requestRejection(request, now: DateTime.now());
    if (rejection != null) {
      final String requestStatus = rejection == 'request-expired'
          ? 'expired'
          : 'rejected';
      await _writeRequestResult(id, requestStatus, rejection);
      return;
    }
    if (cloud['computerReadingResult'] is Map &&
        (cloud['computerReadingResult'] as Map)['id'] == id) {
      return;
    }
    if (await SettingsService.instance.getString(_lastRequestKey) == id) return;

    final DateTime now = DateTime.now();
    final DateTime? created = _date(request['createdAt']);
    String status = 'rejected';
    String reason = 'invalid-request';
    String? openedWith;
    if (created == null ||
        created.isAfter(now.add(const Duration(seconds: 30))) ||
        now.difference(created) > requestMaxAge) {
      status = 'expired';
      reason = 'request-expired';
    } else {
      final ProviderContainer? container = _container;
      if (container == null) return;
      final TimerState timer = container.read(timerEngineProvider);
      final bool strictBreak =
          timer.phase == TimerPhase.breakRunning &&
          await container
              .read(timerEngineProvider.notifier)
              .shouldStrictLockNow();
      if (strictBreak) {
        reason = 'other-lock-active';
      } else {
        final String sessionId = request['sessionId'] as String? ?? '';
        final Uri uri = readingUri(requestId: id, sessionId: sessionId);
        final bool launched = await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        );
        if (launched) {
          status = 'opened';
          reason = 'opened';
          openedWith = 'browser';
        } else {
          status = 'rejected';
          reason = 'open-failed';
        }
      }
    }
    await _writeRequestResult(id, status, reason, openedWith: openedWith);
  }

  Future<void> _writeRequestResult(
    String id,
    String status,
    String reason, {
    String? openedWith,
  }) async {
    final Map<String, Object?> result = <String, Object?>{
      'id': id,
      'status': status,
      'reason': reason,
      'openedWith': openedWith,
      'completedAt': DateTime.now().millisecondsSinceEpoch,
    };
    await CloudAccountService.instance.updateCloudAppState(
      'selah',
      (Map<String, Object?> latest) =>
          latest['computerReadingRequest'] is Map &&
              (latest['computerReadingRequest'] as Map)['id'] == id
          ? <String, Object?>{'computerReadingResult': result}
          : <String, Object?>{},
    );
    await SettingsService.instance.setString(_lastRequestKey, id);
  }

  Future<void> _restoreLocalHold() async {
    final String? raw = await SettingsService.instance.getString(_holdStateKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final Map<String, Object?> saved = decoded.cast<String, Object?>();
      _heldSessionId = saved['selahSessionId'] as String?;
      _heldTimerSessionId = saved['timerSessionId'] as String?;
      final String? phase = saved['phase'] as String?;
      _heldPhase = phase == 'focusRunning'
          ? TimerPhase.focusRunning
          : phase == 'breakRunning'
          ? TimerPhase.breakRunning
          : null;
      _pausedBySelah = saved['pausedBySelah'] == true;
      _lastActiveSessionSeenAt = _date(saved['lastActiveAt']);
      _sessionExpiryAt = _date(saved['sessionExpiryAt']);
    } catch (error) {
      AppLogger.instance.warn(
        'selah: ignored damaged Windows hold recovery state: $error',
      );
    }
  }

  Future<void> _persistHold() async {
    if (_heldSessionId == null) {
      await SettingsService.instance.setString(_holdStateKey, '');
      return;
    }
    await SettingsService.instance.setString(
      _holdStateKey,
      jsonEncode(<String, Object?>{
        'selahSessionId': _heldSessionId,
        'timerSessionId': _heldTimerSessionId,
        'phase': _heldPhase?.name,
        'pausedBySelah': _pausedBySelah,
        'lastActiveAt': _lastActiveSessionSeenAt?.millisecondsSinceEpoch,
        'sessionExpiryAt': _sessionExpiryAt?.millisecondsSinceEpoch,
      }),
    );
  }

  Future<void> _holdPomodoro(String selahSessionId) async {
    final ProviderContainer? container = _container;
    if (container == null) return;
    final TimerState timer = container.read(timerEngineProvider);
    if (_heldSessionId == selahSessionId &&
        _pausedBySelah &&
        timer.isPaused &&
        timer.currentSessionId == _heldTimerSessionId) {
      return;
    }
    if (timer.phase == TimerPhase.idle || timer.isPaused) {
      _heldSessionId = selahSessionId;
      return;
    }
    if (timer.phase == TimerPhase.breakRunning &&
        await container
            .read(timerEngineProvider.notifier)
            .shouldStrictLockNow()) {
      return;
    }
    _heldSessionId = selahSessionId;
    _heldTimerSessionId = timer.currentSessionId;
    _heldPhase = timer.phase;
    if (timer.phase == TimerPhase.focusRunning) {
      _pausedBySelah = true;
      await _persistHold();
      await container.read(timerEngineProvider.notifier).pauseFromPeer();
    } else if (timer.phase == TimerPhase.breakRunning) {
      _pausedBySelah = true;
      await _persistHold();
      await container.read(timerEngineProvider.notifier).pauseBreak();
      container.read(windowModeProvider.notifier).applyWidgetMode();
    }
    AppLogger.instance.info(
      'selah: Windows Pomodoro held for reading session $selahSessionId',
    );
  }

  Future<void> _releasePomodoro() async {
    final ProviderContainer? container = _container;
    final TimerState? timer = container?.read(timerEngineProvider);
    if (container != null &&
        timer != null &&
        _pausedBySelah &&
        timer.currentSessionId == _heldTimerSessionId &&
        timer.isPaused) {
      if (_heldPhase == TimerPhase.focusRunning) {
        await container.read(timerEngineProvider.notifier).resumeFromPeer();
      } else if (_heldPhase == TimerPhase.breakRunning) {
        await container.read(timerEngineProvider.notifier).resumeBreak();
        container.read(windowModeProvider.notifier).applyBreakMode();
      }
    }
    _heldSessionId = null;
    _heldTimerSessionId = null;
    _heldPhase = null;
    _pausedBySelah = false;
  }

  Future<void> dispose() async {
    _disposed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
  }
}
