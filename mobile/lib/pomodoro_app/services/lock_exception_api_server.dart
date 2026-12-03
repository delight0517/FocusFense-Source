import 'dart:convert';
import 'dart:io';
import '../../services/bedtime_slowdown_policy.dart';
import 'class_lock_preparation_service.dart';
import 'wake_lock_service.dart';

import '../models/lock_exception_intent.dart';
import 'app_logger.dart';
import 'lock_exception_service.dart';
import 'notification_service.dart';
import 'keyboard_block_service.dart';

/// "API 방식" — a tiny local HTTP server so lock exceptions can also be
/// triggered from outside the app's own UI (a script, a phone Shortcut, a
/// future integration), not just the chat box in 설정.
///
/// Bound to loopback (127.0.0.1) only, deliberately NOT the LAN — unlike
/// the Mac-sync discovery server, this one can suppress a security-ish
/// feature (screen locking), so it doesn't get exposed to the whole Wi-Fi
/// by default. Extend to 0.0.0.0 only if you specifically want e.g. the
/// phone to reach it directly, with the security tradeoff that implies.
///
/// Endpoints:
///   GET  /health                    -> {ok:true}
///   GET  /lock-exceptions           -> [{startAtMs,endAtMs,reasonLabel,confidence}, ...]
///   POST /lock-exception            -> body {"message": "오늘 오후 2시부터 4시까지 수업"}
///                                      -> 200 {ok:true, exception:{...}} or 422 {ok:false, error:"..."}
///   DELETE /lock-exception/{index}  -> cancels the exception at that index
///                                      in the GET list's order
class LockExceptionApiServer {
  LockExceptionApiServer._();
  static final LockExceptionApiServer instance = LockExceptionApiServer._();

  static const int kPort = 8790;

  HttpServer? _server;
  bool _mediaLockActive = false;
  bool get mediaLockActive => _mediaLockActive;
  Map<String, Object?>? _scheduledLockProjection;
  Map<String, Object?> _timerHeartbeat = <String, Object?>{
    'phase': 'idle',
    'remainingSec': 0,
    'isPaused': false,
    'windowMode': 'widget',
    'updatedAtMs': 0,
  };

  void updateTimerHeartbeat({
    required String phase,
    required int remainingSec,
    required bool isPaused,
    required String windowMode,
  }) {
    _timerHeartbeat = <String, Object?>{
      'phase': phase,
      'remainingSec': remainingSec,
      'isPaused': isPaused,
      'windowMode': windowMode,
      'updatedAtMs': DateTime.now().toUtc().millisecondsSinceEpoch,
    };
  }

  void setMediaLockActive(bool active) {
    if (_mediaLockActive == active) return;
    _mediaLockActive = active;
    AppLogger.instance.info('media_lock_bridge: active=' + active.toString());
  }

  /// Publishes the timer-owned scheduled lock to trusted loopback consumers.
  /// The absolute deadline lets consumers keep enforcing locally without cloud.
  void setScheduledLockProjection({
    required bool active,
    required String? ruleId,
    required String? label,
    required DateTime? startedAt,
    required DateTime? endsAt,
  }) {
    final DateTime now = DateTime.now().toUtc();
    final bool valid =
        active &&
        ruleId != null &&
        startedAt != null &&
        endsAt != null &&
        endsAt.isAfter(now);
    _scheduledLockProjection = <String, Object?>{
      'schemaVersion': 1,
      'source': 'VintagePomodoro',
      'active': valid,
      'ruleId': valid ? ruleId : null,
      'label': valid ? label : null,
      'startedAt': valid ? startedAt!.toUtc().millisecondsSinceEpoch : null,
      'lockUntil': valid ? endsAt!.toUtc().millisecondsSinceEpoch : null,
      'deadlineTimeBasis': 'utc_epoch_ms',
      'observedAt': now.toIso8601String(),
    };
  }

  /// Binding can transiently fail right after a relaunch (the previous
  /// process's socket not fully released yet) — this used to fail silently
  /// with only a log line, meaning the API-based "잠금 예외" escape hatch
  /// could be invisibly unavailable for an entire run with no indication
  /// anywhere in the UI. One retry covers the transient case; a genuine
  /// failure (port permanently taken by something else) now also surfaces
  /// as a toast, since this is one of the app's own lock-safety paths and a
  /// silently-missing safety path is exactly the kind of thing @incident
  /// review asks to catch, not just log.
  Future<void> start({bool isRetry = false}) async {
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, kPort);
      AppLogger.instance.info(
        'lock_exception_api: listening on http://127.0.0.1:$kPort',
      );
      _server!.listen(
        _handle,
        onError: (Object e) {
          AppLogger.instance.warn('lock_exception_api: server error: $e');
        },
      );
    } catch (e) {
      if (!isRetry) {
        AppLogger.instance.warn(
          'lock_exception_api: failed to start, retrying once in 3s: $e',
        );
        await Future<void>.delayed(const Duration(seconds: 3));
        await start(isRetry: true);
        return;
      }
      AppLogger.instance.warn(
        'lock_exception_api: failed to start after retry (port in use?): $e',
      );
      NotificationService.instance.show(
        '잠금 예외 API 사용 불가',
        '설정 탭의 채팅 예외 입력은 여전히 정상 작동합니다',
      );
    }
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _mediaLockActive = false;
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      req.response.headers.contentType = ContentType.json;
      final String path = req.uri.path;

      if (req.method == 'GET' && path == '/media-lock-state') {
        req.response.headers.set('Access-Control-Allow-Origin', '*');
        req.response.headers.set('Cache-Control', 'no-store');
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          'source': 'VintagePomodoro',
          'schemaVersion': 1,
          'locked': _mediaLockActive,
          'inputLocked': KeyboardBlockService.instance.isInstalled,
          'observedAt': DateTime.now().toUtc().toIso8601String(),
        });
        return;
      }

      if (req.method == 'GET' && path == '/wake-lock-state') {
        req.response.headers.set('Cache-Control', 'no-store');
        final Map<String, Object?>? scheduled = _scheduledLockProjection;
        final DateTime? scheduledUntil = scheduled?['lockUntil'] is int
            ? DateTime.fromMillisecondsSinceEpoch(
                scheduled!['lockUntil']! as int,
                isUtc: true,
              )
            : null;
        final bool scheduledActive =
            scheduled?['active'] == true &&
            scheduledUntil != null &&
            scheduledUntil.isAfter(DateTime.now().toUtc());
        final BedtimeSlowdownStatus slowdown =
            BedtimeSlowdownService.instance.currentStatus;
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          'source': 'VintagePomodoro',
          'schemaVersion': 1,
          'wakeLock': await WakeLockService.instance.localWakeLockProjection(),
          'scheduledLock': <String, Object?>{
            'schemaVersion': 1,
            'source': 'VintagePomodoro',
            'deadlineTimeBasis': 'utc_epoch_ms',
            ...?scheduled,
            'active': scheduledActive,
            'observedAt': DateTime.now().toUtc().toIso8601String(),
          },
          'bedtimeSlowdown': slowdown.toJson(),
        });
        return;
      }

      if (req.method == 'GET' && path == '/bedtime-slowdown-state') {
        req.response.headers.set('Cache-Control', 'no-store');
        final BedtimeSlowdownStatus slowdown =
            await BedtimeSlowdownService.instance.evaluateNow();
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          'source': 'FocusFence',
          'schemaVersion': 1,
          ...slowdown.toJson(),
          'observedAt': DateTime.now().toUtc().toIso8601String(),
        });
        return;
      }

      if (path == '/class-schedule' && req.method == 'GET') {
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          'classLockPreparation': await ClassLockPreparationService.read(),
          'suspendedNow': await ClassLockPreparationService.isSuspendedNow(),
        });
        return;
      }
      if (path == '/class-schedule' && req.method == 'POST') {
        try {
          final Object? body = jsonDecode(await utf8.decoder.bind(req).join());
          if (body is! Map) throw ArgumentError('JSON object required');
          await ClassLockPreparationService.replaceClasses(body['classes']);
          _sendJson(req, 200, <String, Object?>{'ok': true});
        } on ArgumentError {
          _sendJson(req, 422, <String, Object?>{
            'ok': false,
            'error': 'invalid class timestamps',
          });
        } on FormatException {
          _sendJson(req, 422, <String, Object?>{
            'ok': false,
            'error': 'invalid JSON',
          });
        }
        return;
      }

      if (req.method == 'GET' && path == '/health') {
        _sendJson(req, 200, <String, Object?>{'ok': true});
        return;
      }

      if (req.method == 'GET' && path == '/timer-heartbeat') {
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          ..._timerHeartbeat,
          'mediaLocked': _mediaLockActive,
          'inputLocked': KeyboardBlockService.instance.isInstalled,
          'observedAtMs': DateTime.now().toUtc().millisecondsSinceEpoch,
        });
        return;
      }

      if (req.method == 'GET' && path == '/lock-exceptions') {
        final List<LockExceptionIntent> all = await LockExceptionService
            .instance
            .activeAndUpcoming();
        _sendJson(req, 200, <String, Object?>{
          'ok': true,
          'exceptions': all.map((LockExceptionIntent e) => e.toJson()).toList(),
        });
        return;
      }

      if (req.method == 'POST' && path == '/lock-exception') {
        final String body = await utf8.decoder.bind(req).join();
        final Map<String, Object?> decoded = body.isEmpty
            ? <String, Object?>{}
            : jsonDecode(body) as Map<String, Object?>;
        final String message = '${decoded['message'] ?? ''}';
        final String rawScope = '${decoded['scope'] ?? 'allDevices'}';
        if (rawScope != 'allDevices' && rawScope != 'deviceOnly') {
          _sendJson(req, 400, <String, Object?>{
            'ok': false,
            'error': 'scope must be allDevices or deviceOnly',
          });
          return;
        }
        final LockExceptionIntent? intent = await LockExceptionService.instance
            .applyFromMessage(
              message,
              source: 'api',
              scope: rawScope == 'deviceOnly'
                  ? LockExceptionScope.deviceOnly
                  : LockExceptionScope.allDevices,
            );
        if (intent == null) {
          _sendJson(req, 422, <String, Object?>{
            'ok': false,
            'error': 'could not parse message',
          });
        } else {
          _sendJson(req, 200, <String, Object?>{
            'ok': true,
            'exception': intent.toJson(),
          });
        }
        return;
      }

      if (req.method == 'DELETE' && path.startsWith('/lock-exception/')) {
        final int? index = int.tryParse(
          path.substring('/lock-exception/'.length),
        );
        if (index == null) {
          _sendJson(req, 400, <String, Object?>{
            'ok': false,
            'error': 'invalid index',
          });
          return;
        }
        await LockExceptionService.instance.cancelAt(index);
        _sendJson(req, 200, <String, Object?>{'ok': true});
        return;
      }

      _sendJson(req, 404, <String, Object?>{'ok': false, 'error': 'not_found'});
    } catch (e) {
      AppLogger.instance.warn('lock_exception_api: request failed: $e');
      try {
        _sendJson(req, 500, <String, Object?>{'ok': false, 'error': '$e'});
      } catch (_) {
        /* response may already be closed */
      }
    }
  }

  void _sendJson(HttpRequest req, int status, Map<String, Object?> payload) {
    req.response.statusCode = status;
    req.response.write(jsonEncode(payload));
    req.response.close();
  }
}
