import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'app_logger.dart';
import 'cloud_account_service.dart';
import 'class_lock_preparation_service.dart';
import 'no_lock_schedule_service.dart';
import 'lock_exception_service.dart';
import 'call_exemption_service.dart';
import 'database_service.dart';
import 'keyboard_block_service.dart';
import 'settings_service.dart';
import 'wake_lock_policy.dart';
import 'wake_settings_audit_policy.dart';
import 'wake_account_cycle.dart';
import 'mac_sync_service.dart';
import 'human_input_presence_service.dart';
import 'wake_receiver_ack.dart';

/// Serializes refresh work without losing an invalidation that arrives while
/// the active pass is awaiting I/O. Every caller waits through the final pass.
class CoalescedWakeLockRefresh {
  Future<void>? _flight;
  bool _queued = false;

  Future<void> run(Future<void> Function() action) {
    final active = _flight;
    if (active != null) {
      _queued = true;
      return active;
    }
    final flight = _drain(action);
    _flight = flight;
    return flight.whenComplete(() {
      if (identical(_flight, flight)) _flight = null;
    });
  }

  Future<void> _drain(Future<void> Function() action) async {
    do {
      _queued = false;
      await action();
    } while (_queued);
  }
}

class WakeLockService {
  WakeLockService._();
  static final instance = WakeLockService._();
  static const String _firstWakeDayKey = 'wake_lock_first_wake_day';
  static const String _settingsAuditKey = 'wake_settings_audit_v1';
  static const String _pendingMorningResumeKey =
      'wake_lock_pending_physical_resume_at';
  static const MethodChannel _windowsPowerChannel =
      MethodChannel('focus_fense/system_power');
  static const label = '기상 이후 컴퓨터 차단';
  Timer? _timer;
  final _refreshQueue = CoalescedWakeLockRefresh();
  int _nextPoll = 0;
  Future<bool> Function(int)? _start;
  Future<void> Function()? _stop;
  Future<void> Function()? _ensureOwnedLock;
  bool Function()? _ownsBreak;
  bool Function()? _anyBreak;
  bool Function()? _hasActiveFocus;
  bool _bootstrapPending = true;
  int _nextCyclePublishAt = 0;
  bool _sharedJournalBlocked = false;
  bool _hasSuccessfulWakeRead = false;
  bool _observedCloudWakeDocument = false;
  bool _waitingForIdentity = false;
  Object? _observedRiseSettingsUpdatedAt;
  String? _observedWakeEventId;
  int? _windowsBootAtMs;
  int? _serviceStartedAtMs;
  int _lastGenuineInputGeneration = 0;
  int _lastGenuineInputIdleMs = 0;
  int? _pendingMorningResumeAtMs;
  int _lastWindowsPowerSuspendAtMs = 0;
  int _lastWindowsPowerResumeAtMs = 0;
  bool _powerResumeBridgeWarningLogged = false;
  bool _resumeLogRecoveryAttempted = false;
  Future<void> _powerResumeReady = Future<void>.value();
  final _settings = SettingsService.instance;

  /// Build the minimum local projection a sibling Windows client needs to
  /// apply its configured game Quick Block. No account identifier or event
  /// payload leaves Pomodoro; only an account-matched, accepted cycle does.
  @visibleForTesting
  static Map<String, Object?> projectLocalWakeLock({
    required Map<String, Object?> settings,
    required String? authenticatedOwnerId,
    required bool accountLoggedIn,
    required bool classExempt,
    required int nowEpochMs,
    required bool inputLocked,
  }) {
    int value(String key) => int.tryParse('${settings[key] ?? ''}') ?? 0;
    final int wakeAt = value('wake_lock_started_at');
    final int deadline = value('wake_lock_until');
    final int canonicalEnd = value('wake_lock_account_cycle_canonical_end');
    final int revision = value('wake_lock_account_cycle_revision');
    final String cycleId = '${settings['wake_lock_account_cycle_id'] ?? ''}'
        .trim();
    final bool confirmed =
        settings['wake_lock_last_source'] == wakeAccountCycleSource;
    final bool ownerMatches =
        accountLoggedIn &&
        authenticatedOwnerId != null &&
        authenticatedOwnerId.isNotEmpty &&
        settings['wake_lock_owner'] == authenticatedOwnerId;
    final String? accountScope =
        accountLoggedIn &&
            authenticatedOwnerId != null &&
            authenticatedOwnerId.isNotEmpty
        ? sha256.convert(utf8.encode(authenticatedOwnerId)).toString()
        : null;
    final String localSource =
        '${settings['wake_lock_last_source'] ?? ''}'.trim();
    final bool localMorningActive =
        settings['wake_lock_enabled'] == '1' &&
        isTemporaryMorningWakeSource(localSource) &&
        deadline > nowEpochMs &&
        !classExempt;
    final bool validCycle =
        ownerMatches &&
        settings['wake_lock_enabled'] == '1' &&
        confirmed &&
        cycleId.isNotEmpty &&
        revision > 0 &&
        wakeAt > 0 &&
        deadline > wakeAt &&
        canonicalEnd == deadline;
    final bool active = validCycle && deadline > nowEpochMs && !classExempt;
    return <String, Object?>{
      'schemaVersion': 1,
      'source': 'VintagePomodoro',
      'accountScope': accountScope,
      'deadlineTimeBasis': 'utc_epoch_ms',
      'active': active,
      'cycleId': validCycle ? cycleId : null,
      'revision': validCycle ? revision : null,
      'wakeAt': validCycle ? wakeAt : null,
      'lockUntil': validCycle ? deadline : null,
      'classExempt': classExempt,
      'inputLocked': inputLocked,
      // Keep cross-device active tied to account-confirmed cycles; expose the
      // device-local morning fallback separately so status consumers can show
      // the lock that is already enforced on this PC without syncing it.
      'localWakeLock': <String, Object?>{
        'active': localMorningActive,
        'source': isTemporaryMorningWakeSource(localSource)
            ? localSource
            : null,
        'wakeAt': isTemporaryMorningWakeSource(localSource) && wakeAt > 0
            ? wakeAt
            : null,
        'lockUntil': isTemporaryMorningWakeSource(localSource) && deadline > 0
            ? deadline
            : null,
        'classExempt': classExempt,
      },
      'observedAt': DateTime.fromMillisecondsSinceEpoch(
        nowEpochMs,
        isUtc: true,
      ).toIso8601String(),
    };
  }

  Future<Map<String, Object?>> localWakeLockProjection({DateTime? now}) async {
    final DateTime observedAt = (now ?? DateTime.now()).toUtc();
    final CloudAccountService account = CloudAccountService.instance;
    final List<Map<String, Object?>> rows = await DatabaseService.instance.db
        .query('settings');
    final Map<String, Object?> values = <String, Object?>{
      for (final Map<String, Object?> row in rows)
        '${row['key']}': row['value'],
    };
    final bool classExempt =
        await ClassLockPreparationService.shouldExemptBreakLockNow(
          forcedWakeLock: true,
        );
    return projectLocalWakeLock(
      settings: values,
      authenticatedOwnerId: account.cloudUserId,
      accountLoggedIn: account.isLoggedIn,
      classExempt: classExempt,
      nowEpochMs: observedAt.millisecondsSinceEpoch,
      inputLocked: KeyboardBlockService.instance.isInstalled,
    );
  }

  int? _cutoffMinuteFromSettings(Map values) {
    if (values[SettingsService.kWakeLockCutoffEnabled] != '1') return null;
    final parsed = int.tryParse(
      values[SettingsService.kWakeLockCutoffMinute]?.toString() ?? '',
    );
    return (parsed ?? 12 * 60).clamp(0, 1439).toInt();
  }

  Future<int?> _latestWakeLockEndMinute() async {
    if (!await _settings.getBool(
      SettingsService.kWakeLockCutoffEnabled,
      true,
    )) {
      return null;
    }
    return (await _settings.getInt(
      SettingsService.kWakeLockCutoffMinute,
      12 * 60,
    )).clamp(0, 1439).toInt();
  }

  void start({
    required Future<bool> Function(int) begin,
    required Future<void> Function() stop,
    required Future<void> Function() ensureOwnedLock,
    required bool Function() ownsBreak,
    required bool Function() anyBreak,
    bool Function()? hasActiveFocus,
  }) {
    _start = begin;
    _stop = stop;
    _ensureOwnedLock = ensureOwnedLock;
    _ownsBreak = ownsBreak;
    _anyBreak = anyBreak;
    _hasActiveFocus = hasActiveFocus;
    _windowsBootAtMs = _readWindowsBootAtMs();
    _serviceStartedAtMs = DateTime.now().millisecondsSinceEpoch;
    final humanInput = HumanInputPresenceService.instance;
    _lastGenuineInputGeneration = humanInput.genuineInputGeneration;
    _lastGenuineInputIdleMs = humanInput.msSinceLastGenuineInput();
    _powerResumeReady = _initializeWindowsPowerResumeBridge();
    _timer?.cancel();
    _timer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(refresh()),
    );
    unawaited(_initializeDailyCutoff().then((_) => refresh()));
  }

  Future<void> _initializeWindowsPowerResumeBridge() async {
    if (!Platform.isWindows) return;
    await _pollWindowsPowerResume(DateTime.now().millisecondsSinceEpoch);
  }

  Future<void> _pollWindowsPowerResume(int now) async {
    if (!Platform.isWindows) return;
    try {
      final int? suspendAt = await _windowsPowerChannel.invokeMethod<int>(
        'lastSuspendAtMs',
      );
      if (suspendAt != null && suspendAt > _lastWindowsPowerSuspendAtMs) {
        _lastWindowsPowerSuspendAtMs = suspendAt;
        await _rememberWindowsSleepBoundary(suspendAt);
      }
      final int? resumeAt = await _windowsPowerChannel.invokeMethod<int>(
        'lastResumeAtMs',
      );
      _powerResumeBridgeWarningLogged = false;
      if (resumeAt == null || resumeAt <= _lastWindowsPowerResumeAtMs) return;
      _lastWindowsPowerResumeAtMs = resumeAt;
      if (!qualifiesTemporaryMorningResume(resumeAtMs: resumeAt, nowMs: now)) {
        return;
      }
      _pendingMorningResumeAtMs = resumeAt;
      AppLogger.instance.info(
        'wake_lock: Windows power resume observed as a morning candidate; '
        'at=$resumeAt',
      );
    } catch (error) {
      if (!_powerResumeBridgeWarningLogged) {
        _powerResumeBridgeWarningLogged = true;
        AppLogger.instance.warn(
          'wake_lock: Windows power resume bridge unavailable; '
          'using existing input/startup fallback: $error',
        );
      }
    }
  }

  Future<void> _rememberWindowsSleepBoundary(int sleepAtMs) async {
    if (sleepAtMs <= 0) return;
    final int recordedAt = await _settings.getInt(
      'wake_lock_local_last_sleep_at',
      0,
    );
    if (sleepAtMs <= recordedAt) return;
    final int lastWakeAt = await _settings.getInt('wake_lock_last_at', 0);
    if (lastWakeAt > 0 && sleepAtMs <= lastWakeAt) return;
    await _settings.setInt('wake_lock_local_last_sleep_at', sleepAtMs);
    AppLogger.instance.info(
      'wake_lock: confirmed local Windows sleep boundary; '
      'sleepAt=$sleepAtMs lastWakeAt=$lastWakeAt',
    );
  }

  int? _readWindowsBootAtMs() {
    if (!Platform.isWindows) return null;
    try {
      final getTickCount64 = DynamicLibrary.open(
        'kernel32.dll',
      ).lookupFunction<Uint64 Function(), int Function()>('GetTickCount64');
      final uptimeMs = getTickCount64();
      final now = DateTime.now().millisecondsSinceEpoch;
      if (uptimeMs <= 0 || uptimeMs > now) return null;
      return now - uptimeMs;
    } catch (error) {
      AppLogger.instance.warn(
        'wake_lock: Windows boot-time probe unavailable '
        '(${error.runtimeType}); RiseSync confirmation remains available',
      );
      return null;
    }
  }

  Future<void> _initializeDailyCutoff() async {
    final enabled = await _settings.getString(
      SettingsService.kWakeLockCutoffEnabled,
    );
    if (enabled == null) {
      await _settings.setBool(SettingsService.kWakeLockCutoffEnabled, true);
      AppLogger.instance.info(
        'wake_lock: enabled default daily cutoff at 12:00 for existing profile',
      );
    }
    final minute = await _settings.getString(
      SettingsService.kWakeLockCutoffMinute,
    );
    if (minute == null) {
      await _settings.setInt(SettingsService.kWakeLockCutoffMinute, 12 * 60);
    }
  }

  /// Re-evaluate the idle auto-start after wake discovery. Existing breaks
  /// remain owned by their current timer; this never creates a focus session.
  Future<bool> prepareForActivityStart() async {
    await refresh();
    if (!_bootstrapPending || await _exempt()) return true;

    // A failed shared-cloud read must not prevent the local Pomodoro from
    // starting forever. Preserve any already-persisted wake deadline; when
    // there is no local deadline, allow local focus and keep polling so a
    // later confirmed RiseSync event can still apply its lock.
    final now = DateTime.now().millisecondsSinceEpoch;
    final until = await _settings.getInt('wake_lock_until', 0);
    if (until > now) {
      AppLogger.instance.info(
        'wake_lock: activity start waits for locally persisted wake lock '
        'deadline=$until while shared bootstrap is pending',
      );
      return false;
    }
    AppLogger.instance.warn(
      'wake_lock: shared bootstrap is pending; allowing local timer start '
      'because no active local wake deadline exists',
    );
    return true;
  }

  Future<void> cancel() async {
    await _settings.setInt('wake_lock_until', 0);
    if (_ownsBreak?.call() == true) await _stop?.call();
  }

  Future<bool> _exempt() async =>
      await _settings.getBool(SettingsService.kLockFeatureDisabled, false) ||
      await NoLockScheduleService.isNoLockNow() ||
      await LockExceptionService.instance.isSuspendedNow() ||
      await CallExemptionService.instance.isInCallNow();

  Future<void> refresh() => _refreshQueue.run(_refreshOnce);

  Future<void> _refreshOnce() async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      await _powerResumeReady;
      await _pollWindowsPowerResume(now);
      await _observeTemporaryMorningResumeInput(now);
      await _firstUsePolicyAcknowledgedAt(now);
      final account = CloudAccountService.instance;
      final readUsername = account.username;
      final readUserId = account.cloudUserId;
      // Old builds could persist a lock from a device activity projection.
      // Keep its day acknowledgement (including explicit cancellations), but
      // never restore or continue an unconfirmed inferred lock after upgrade.
      final savedSource = await _settings.getString('wake_lock_last_source');
      if (await _settings.getInt('wake_lock_until', 0) > 0 &&
          savedSource != 'user-confirmed' &&
          savedSource != 'risesync-nap-awake' &&
          savedSource != wakeAccountCycleSource &&
          !isTemporaryMorningWakeSource(savedSource)) {
        await cancel();
        AppLogger.instance.info(
          'wake_lock: released legacy unconfirmed wake deadline',
        );
      }
      // RiseSync publishes policy separately from wakeEvent. Poll and apply
      // that policy even while local wake locking is off, so the source app
      // can enable or disable this Windows client remotely.
      Map<String, Object?>? wakeDoc;
      if (account.isLoggedIn && account.username != null && now >= _nextPoll) {
        _nextPoll = now + 30000;
        try {
          wakeDoc = await account.readCloudAppState('pomodoroWake');
          _hasSuccessfulWakeRead = true;
          _sharedJournalBlocked = false;
          _logObservedCloudWakeDocument(wakeDoc);
          await _applyRiseSyncSettings(wakeDoc, now);
        } catch (error) {
          final cooldown = account.requestCooldown;
          final retryDelay = cooldown > const Duration(seconds: 30)
              ? cooldown
              : const Duration(seconds: 30);
          _nextPoll =
              DateTime.now().millisecondsSinceEpoch + retryDelay.inMilliseconds;
          AppLogger.instance.warn(
            'wake_lock: cloud read unavailable '
            '(${account.safeCloudErrorLabel(error)}); retry in '
            '${retryDelay.inSeconds}s',
          );
        }
      }
      final wakeEnabled = await _settings.getBool('wake_lock_enabled', false);
      if (!wakeEnabled) {
        _bootstrapPending = false;
        await cancel();
        return;
      }
      // Release immediately even while cloud identity is still restoring.
      final exempt = await _exempt();
      if (exempt && _ownsBreak?.call() == true) await _stop?.call();
      // Auth restores before /auth/me resolves the canonical ID. Never treat
      // that startup interval as an account switch and erase a live deadline.
      final bool identityPending = wakeLockIdentityPending(
        loggedIn: account.isLoggedIn,
        cloudUserId: account.cloudUserId,
        savedUsername: await _settings.getString(
          SettingsService.kCloudAccountUsername,
        ),
      );
      if (identityPending) {
        if (!_waitingForIdentity) {
          AppLogger.instance.info(
            'wake_lock: awaiting canonical account identity; preserving saved wake protection',
          );
        }
        _waitingForIdentity = true;
        _bootstrapPending = true;
      } else {
        _waitingForIdentity = false;
        if (!account.isLoggedIn ||
            (_hasSuccessfulWakeRead && !_sharedJournalBlocked)) {
          _bootstrapPending = false;
        }
        final owner = wakeLockOwnerKey(
          loggedIn: account.isLoggedIn,
          username: account.username,
          cloudUserId: account.cloudUserId,
        );
        final savedOwner = await _settings.getString('wake_lock_owner');
        if (savedOwner != owner) {
          if (wakeLockOwnerChangeNeedsReset(
            previousOwner: savedOwner,
            nextOwner: owner,
            username: account.username,
            cloudUserId: account.cloudUserId,
          )) {
            await cancel();
            await _settings.setInt('wake_lock_last_at', 0);
            await _settings.setString('wake_lock_last_source', '');
            await _settings.setString('wake_lock_last_id', '');
            await _settings.setString(_firstWakeDayKey, '');
            await _settings.setString('wake_lock_first_use_skip_day', '');
            await _settings.setInt('wake_lock_first_use_skip_at', 0);
            await _settings.setInt('wake_lock_started_at', 0);
            await _settings.setInt('wake_lock_last_confirmed_sleep_at', 0);
            _nextPoll = 0;
          }
          await _settings.setString('wake_lock_owner', owner);
        }
        if (wakeDoc != null &&
            readUsername == account.username &&
            readUserId == account.cloudUserId &&
            wakeLockEventMatchesOwner(
              owner,
              account.cloudUserId,
              authenticatedCloudDocument: account.isLoggedIn,
            )) {
          await applyAuthenticatedCloudDocument(
            wakeDoc,
            now: now,
            username: account.username ?? '',
          );
        }
        await _flushCycleOutbox(owner);
      }
      await _applyTemporaryMorningBootFallback(now);
      // Temporary exemptions pause enforcement, not the confirmed wake record.
      // Keep ingesting shared corrections while suspended. On expiry the same
      // absolute deadline resumes only if it still lies in the future.
      if (exempt) return;
      // Explicit confirmation/shared RiseSync is preferred. The separately
      // requested temporary local fallback may also establish a first-boot or
      // first-resume lock when no same-day wake has already been recorded.
      var until = await _settings.getInt('wake_lock_until', 0);
      final cutoffMinute = await _latestWakeLockEndMinute();
      final wakeStarted = await _settings.getInt('wake_lock_started_at', 0);
      if (cutoffMinute != null && wakeStarted > 0 && until > 0) {
        final cutoffAt = wakeLockDailyCutoffAt(wakeStarted, cutoffMinute);
        if (wakeStarted >= cutoffAt) {
          await _settings.setInt('wake_lock_until', 0);
          until = 0;
          if (_ownsBreak?.call() == true) {
            AppLogger.instance.info(
              'wake_lock: daily cutoff reached; ending wake-owned protection',
            );
            await _stop?.call();
          }
          return;
        }
      }
      if (until <= now) {
        if (_ownsBreak?.call() == true) {
          AppLogger.instance.info(
            'wake_lock: absolute deadline reached; ending only the wake-owned break',
          );
          await _stop?.call();
        }
        return;
      }
      final context = await ClassLockPreparationService.read();
      // Unknown/stale timetable data cannot erase a confirmed wake or leave
      // an expired temporary release suppressing restoration forever.
      final classes = _classContextFresh(context, now)
          ? context['classes']
          : null;
      if (classes is List &&
          classes.any(
            (c) =>
                c is Map &&
                c['startAtMs'] is int &&
                c['endAtMs'] is int &&
                now >= (c['startAtMs'] as int) - 1800000 &&
                now < (c['endAtMs'] as int),
          )) {
        if (_ownsBreak?.call() == true) await _stop?.call();
        return;
      }
      if (_ownsBreak?.call() == true) {
        await _ensureOwnedLock?.call();
        return;
      }
      if (_anyBreak?.call() != true) {
        final remaining =
            ((until - DateTime.now().millisecondsSinceEpoch) / 1000).ceil();
        if (remaining > 0) await _start?.call(remaining);
      }
    } catch (error) {
      AppLogger.instance.warn('wake_lock: tick failed (${error.runtimeType})');
    }
  }

  /// Deprecated compatibility surface for old test fixtures. No production
  /// service path calls this activity-based decision; wake authority now comes
  /// only from explicit confirmation or validated RiseSync events.
  @Deprecated('Activity-only events cannot authorize a production wake lock.')
  Future<bool> applyReconciledFirstUse({
    required String owner,
    required int firstInputAt,
    required int now,
    String? accountUsername,
    String? deviceId,
    String? eventId,
    bool localOfflineFallback = false,
    bool Function()? accountIsCurrent,
  }) async {
    if (owner.isEmpty ||
        owner == 'identity-pending' ||
        firstInputAt <= 0 ||
        firstInputAt > now ||
        wakeLockDay(firstInputAt) != wakeLockDay(now) ||
        accountIsCurrent?.call() == false)
      return false;
    final journalEvent = accountUsername != null && deviceId != null
        ? wakeAccountActivityEvent(
            id: eventId ?? const Uuid().v4(),
            owner: accountUsername,
            deviceId: deviceId,
            at: firstInputAt,
            recordedAt: now,
          )
        : null;
    // This legacy helper has no producer-authenticated wake event. Raw local
    // activity (or an omitted account/device identity) is not wake authority.
    if (journalEvent == null) return false;
    if (wakeAccountJournal(
          {},
          owner: accountUsername!,
          now: now,
          minutes: 60,
          enabled: true,
          additions: [journalEvent],
        ).cycle ==
        null)
      return false;
    final context = await ClassLockPreparationService.read();
    int until = 0;
    var cycleMinutes = 0;
    var cycleEnabled = true;
    final applied = await DatabaseService.instance.db.transaction((txn) async {
      final rows = await txn.query('settings');
      final values = {for (final row in rows) row['key']: row['value']};
      int integer(String key, [int fallback = 0]) =>
          int.tryParse(values[key]?.toString() ?? '') ?? fallback;
      final lastAt = integer('wake_lock_last_at');
      final afterSleep =
          values['wake_lock_last_source'] == 'risesync-sleep-confirmed' &&
          firstInputAt > lastAt;
      if (accountIsCurrent?.call() == false ||
          values['wake_lock_owner'] != owner ||
          values['wake_lock_enabled'] != '1' ||
          values[_firstWakeDayKey] == wakeLockDay(now) ||
          values['wake_lock_first_use_skip_day'] == wakeLockDay(now) ||
          (lastAt > 0 &&
              wakeLockDay(lastAt) == wakeLockDay(now) &&
              !afterSleep))
        return false;
      final outboxKey = _outboxKey(owner);
      final queue = _decodeQueue(values[outboxKey]);
      if (queue.length >= 16) return false;
      until = wakeLockFirstUseDeadline(
        firstInputAt: firstInputAt,
        now: now,
        minutes: integer('wake_lock_minutes', 120),
        existingDeadline: integer('wake_lock_until'),
        classes: _classContextFresh(context, now)
            ? context['classes'] as List? ?? []
            : [],
        latestEndMinuteOfDay: _cutoffMinuteFromSettings(values),
      );
      cycleMinutes = integer('wake_lock_minutes', 120).clamp(1, 1440);
      final cutoffMinute = _cutoffMinuteFromSettings(values);
      if (cutoffMinute != null) {
        final cutoffAt = wakeLockDailyCutoffAt(firstInputAt, cutoffMinute);
        final availableMs = cutoffAt - firstInputAt;
        if (availableMs < 60000) {
          cycleEnabled = false;
        } else {
          cycleMinutes = cycleMinutes < availableMs ~/ 60000
              ? cycleMinutes
              : availableMs ~/ 60000;
        }
      }
      final updates = <String, String>{
        _firstWakeDayKey: wakeLockDay(firstInputAt),
        'wake_lock_last_at': '$firstInputAt',
        'wake_lock_started_at': '$firstInputAt',
        'wake_lock_last_source': wakeLockReconciledFirstUseSource,
        'wake_lock_last_id': 'first-use:$owner:${wakeLockDay(firstInputAt)}',
        'wake_lock_until': '$until',
        outboxKey: jsonEncode([
          ...queue,
          {
            'owner': accountUsername,
            'ownerKey': owner,
            'event': journalEvent,
            'minutes': cycleMinutes,
            'enabled': cycleEnabled,
          },
        ]),
      };
      for (final entry in updates.entries) {
        await txn.rawInsert(
          'INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
          [entry.key, entry.value],
        );
      }
      return true;
    });
    if (applied) {
      AppLogger.instance.info(
        'wake_lock: reconciled first local use after 30s discovery; '
        'localOfflineFallback=$localOfflineFallback '
        'wakeAt=$firstInputAt deadline=$until '
        'existingBreakPreserved=${_anyBreak?.call() == true} '
        'activeFocusPresent=${_hasActiveFocus?.call() == true}',
      );
    }
    return applied;
  }

  static String _outboxKey(String owner) =>
      'wake_lock_cycle_outbox_v1.${Uri.encodeComponent(owner)}';
  static List<Object?> _decodeQueue(Object? raw) {
    if (raw == null || raw == '') return [];
    final decoded = jsonDecode(raw as String);
    if (decoded is! List || decoded.length > 16)
      throw StateError('invalid wake outbox');
    return List<Object?>.from(decoded);
  }

  Future<void> _flushCycleOutbox(String owner) async {
    final account = CloudAccountService.instance;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now < _nextCyclePublishAt ||
        account.requestCooldown > Duration.zero ||
        !account.isLoggedIn ||
        account.cloudUserId != owner ||
        account.username == null)
      return;
    final username = account.username!;
    bool current() =>
        account.isLoggedIn &&
        account.cloudUserId == owner &&
        account.username == username;
    final queue = _decodeQueue(await _settings.getString(_outboxKey(owner)));
    if (!current() || queue.isEmpty) return;
    _nextCyclePublishAt = now + 30000;
    final rawItem = queue.first;
    if (rawItem is! Map) return;
    final item = Map<String, Object?>.from(rawItem);
    if (item['owner'] != username.toLowerCase() || item['ownerKey'] != owner)
      return;
    Map<String, Object?>? readback;
    final delivered = await publishWakeAccountCycle(
      item: item,
      isCurrent: current,
      now: () => DateTime.now().millisecondsSinceEpoch,
      update: (changes) => account.updateCloudAppState('pomodoroWake', changes),
      read: () async {
        final doc = await account.readCloudAppState('pomodoroWake');
        readback = doc;
        return doc;
      },
    );
    if (!current()) return;
    if (readback != null)
      await applyAuthenticatedCloudDocument(
        readback!,
        now: DateTime.now().millisecondsSinceEpoch,
        username: username,
      );
    if (!delivered || !current()) {
      AppLogger.instance.info(
        'wake_cycle: immutable outbox retained for retry',
      );
      return;
    }
    await acknowledgeCycleOutbox(
      owner: owner,
      item: item,
      accountIsCurrent: current,
    );
  }

  /// Exact-item acknowledgement is atomic and scoped to the still-current
  /// account. Called only after the publisher's journal/projection readback.
  Future<bool> acknowledgeCycleOutbox({
    required String owner,
    required Map<String, Object?> item,
    required bool Function() accountIsCurrent,
  }) async {
    return DatabaseService.instance.db.transaction((txn) async {
      if (!accountIsCurrent()) return false;
      final savedOwner = await txn.query(
        'settings',
        where: 'key = ?',
        whereArgs: ['wake_lock_owner'],
      );
      if (!accountIsCurrent() ||
          savedOwner.isEmpty ||
          savedOwner.first['value'] != owner)
        return false;
      final key = _outboxKey(owner);
      final rows = await txn.query(
        'settings',
        where: 'key = ?',
        whereArgs: [key],
      );
      final queue = _decodeQueue(rows.isEmpty ? null : rows.first['value']);
      final exact = wakeAccountCanonical(item);
      final kept = queue
          .where((q) => wakeAccountCanonical(q) != exact)
          .toList();
      if (!accountIsCurrent() || kept.length == queue.length) return false;
      await txn.rawInsert(
        'INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)',
        [key, jsonEncode(kept)],
      );
      return true;
    });
  }

  Future<void> _applyRiseSyncSettings(Map<String, Object?> doc, int now) async {
    if (CloudAccountService.instance.isLoggedIn &&
        CloudAccountService.instance.cloudUserId == null) {
      return;
    }
    final raw = doc['wakeSettings'];
    if (raw is! Map) return;
    final enabled = raw['enabled'];
    final minutes = raw['blockMinutes'];
    final stamp = wakeSettingsTimestamp(raw['updatedAt'], now);
    if (enabled is! bool ||
        minutes is! num ||
        !minutes.isFinite ||
        minutes % 1 != 0 ||
        minutes < 1 ||
        minutes > 1440 ||
        stamp == null) {
      return;
    }
    final savedStamp = await _settings.getInt(
      'rise_sync_wake_settings_updated_at',
      0,
    );
    if (stamp <= savedStamp) {
      // Repair installs that persisted `enabled=false` from the old poll loop,
      // which forcibly disabled wake protection without changing this stamp.
      // An older, authenticated RiseSync document can still restore an
      // enabled policy; never let an older disabled policy overwrite local
      // settings.
      if (enabled && !await _settings.getBool('wake_lock_enabled', false)) {
        await _settings.setBool('wake_lock_enabled', true);
        await _settings.setInt('wake_lock_minutes', minutes.toInt());
        AppLogger.instance.warn(
          'wake_lock: restored enabled RiseSync policy after legacy local disable; '
          'kept settings timestamp=$savedStamp and applied minutes=${minutes.toInt()}',
        );
      }
      if (enabled) {
        await _extendActiveWakeDeadline(now, minutes.toInt());
      }
      return;
    }
    final beforeEnabled = await _settings.getBool('wake_lock_enabled', false);
    final beforeMinutes = await _settings.getInt('wake_lock_minutes', 120);
    final bootAt = _windowsBootAtMs;
    final fallbackStartAt = temporaryMorningStartAt(
      bootAtMs: bootAt,
      resumeAtMs: _pendingMorningResumeAtMs,
      nowMs: now,
    );
    final today = wakeLockDay(now);
    final fallbackPending =
        fallbackStartAt != null &&
        beforeEnabled &&
        now < temporaryMorningBootDeadline(fallbackStartAt) &&
        await _settings.getString(_firstWakeDayKey) != today &&
        await _settings.getString('wake_lock_first_use_skip_day') != today;
    final activeFallback =
        isTemporaryMorningWakeSource(
          await _settings.getString('wake_lock_last_source'),
        ) &&
        await _settings.getInt('wake_lock_until', 0) > now;
    if (shouldDeferRiseSyncWakeDisable(
      remoteEnabled: enabled,
      localWakeEnabled: beforeEnabled,
      qualifyingWakeStart: fallbackStartAt != null && beforeEnabled,
      fallbackPendingOrActive: fallbackPending || activeFallback,
    )) {
      AppLogger.instance.warn(
        'wake_lock: deferred remote OFF for eligible local morning fallback; '
        'startAt=$fallbackStartAt day=$today',
      );
      return;
    }
    await _settings.setBool('wake_lock_enabled', enabled);
    await _settings.setInt('wake_lock_minutes', minutes.toInt());
    await _settings.setInt('rise_sync_wake_settings_updated_at', stamp);
    await recordSettingsAudit(
      source: 'cloud-sync',
      beforeEnabled: beforeEnabled,
      beforeMinutes: beforeMinutes,
      afterEnabled: enabled,
      afterMinutes: minutes.toInt(),
      remoteUpdatedAt: stamp,
      remoteDeviceId: _nonEmptyString(raw['updatedByDeviceId']),
      remoteActor: _nonEmptyString(raw['updatedByActor']),
    );
    AppLogger.instance.info(
      'wake_lock: RiseSync settings applied; enabled=$enabled '
      'minutes=${minutes.toInt()} at=$now',
    );
    if (enabled) {
      await _extendActiveWakeDeadline(now, minutes.toInt());
    }
    if (!enabled) await cancel();
  }

  Future<void> _observeTemporaryMorningResumeInput(int now) async {
    final input = HumanInputPresenceService.instance;
    final generation = input.genuineInputGeneration;
    final idleMs = input.msSinceLastGenuineInput();
    if (input.isInstalled &&
        generation != _lastGenuineInputGeneration &&
        _lastGenuineInputIdleMs >= const Duration(minutes: 30).inMilliseconds &&
        idleMs <= const Duration(seconds: 15).inMilliseconds) {
      final resumeAt = now - idleMs;
      if (qualifiesTemporaryMorningResume(resumeAtMs: resumeAt, nowMs: now)) {
        _pendingMorningResumeAtMs = resumeAt;
        await _settings.setInt(_pendingMorningResumeKey, resumeAt);
        AppLogger.instance.info(
          'wake_lock: physical input after extended idle observed as a '
          'temporary morning resume candidate; at=$resumeAt',
        );
      }
    }
    _lastGenuineInputGeneration = generation;
    _lastGenuineInputIdleMs = idleMs;
  }

  Future<List<int>> _readEarlierFocusFenceMorningSignals(int now) async {
    try {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.isEmpty) {
        return const <int>[];
      }
      final mirrorFile = File(
        '$localAppData${Platform.pathSeparator}FocusFense'
        '${Platform.pathSeparator}ai_usage_sync_mirror.json',
      );
      if (!await mirrorFile.exists()) return const <int>[];
      final decoded = jsonDecode(await mirrorFile.readAsString());
      if (decoded is! Map) return const <int>[];
      final today = wakeLockDay(now);
      if (decoded['date']?.toString() != today) return const <int>[];
      final devices = decoded['devices'];
      if (devices is! Map) return const <int>[];

      final signals = <int>[];
      void collectMs(Object? raw) {
        if (raw is int && raw > 0) {
          signals.add(raw);
        } else if (raw is String && raw.trim().isNotEmpty) {
          final parsedInt = int.tryParse(raw.trim());
          if (parsedInt != null && parsedInt > 0) {
            signals.add(parsedInt);
          } else {
            final parsedDt = DateTime.tryParse(raw.trim());
            if (parsedDt != null) {
              signals.add(parsedDt.toLocal().millisecondsSinceEpoch);
            }
          }
        }
      }

      for (final deviceEntry in devices.entries) {
        if (deviceEntry.value is! Map) continue;
        final dev = deviceEntry.value as Map;
        collectMs(dev['updatedAt']);
        collectMs(dev['v3UpdatedAt']);
        final buckets = dev['windowBuckets'];
        if (buckets is Map) {
          for (final bucketKey in buckets.keys) {
            collectMs(bucketKey);
          }
        }
      }
      return signals
          .where((ts) => qualifiesTemporaryMorningBoot(bootAtMs: ts, nowMs: now))
          .toList();
    } catch (_) {
      return const <int>[];
    }
  }

  Future<int?> _restorePendingMorningResume(int now) async {
    bool isRecentMorningCandidate(int at) =>
        at > 0 &&
        at <= now &&
        now - at <= const Duration(hours: 2).inMilliseconds &&
        wakeLockDay(at) == wakeLockDay(now) &&
        qualifiesTemporaryMorningResume(resumeAtMs: at, nowMs: now);

    final int saved = await _settings.getInt(_pendingMorningResumeKey, 0);
    if (isRecentMorningCandidate(saved)) return saved;
    if (saved > 0) await _settings.setInt(_pendingMorningResumeKey, 0);

    // Migrate a candidate already observed by the previous app process before
    // this setting existed. The log line is emitted only after the genuine
    // hardware-input hook reports input following at least 30 minutes idle.
    if (_resumeLogRecoveryAttempted) return null;
    _resumeLogRecoveryAttempted = true;
    try {
      final String? path = await AppLogger.instance.logFilePath;
      if (path == null) return null;
      final File log = File(path);
      if (!await log.exists()) return null;
      final List<String> lines = await log.readAsLines();
      final RegExp pattern = RegExp(
        r'physical input after extended idle observed as a temporary morning '
        r'resume candidate; at=(\d+)',
      );
      for (final String line in lines.reversed) {
        final Match? match = pattern.firstMatch(line);
        if (match == null) continue;
        final int? at = int.tryParse(match.group(1)!);
        if (at != null && isRecentMorningCandidate(at)) {
          await _settings.setInt(_pendingMorningResumeKey, at);
          AppLogger.instance.info(
            'wake_lock: restored recent physical morning resume candidate '
            'from this device log; at=$at',
          );
          return at;
        }
      }
    } catch (error) {
      AppLogger.instance.warn(
        'wake_lock: recent physical resume recovery unavailable '
        '(${error.runtimeType})',
      );
    }
    return null;
  }

  Future<void> _applyTemporaryMorningBootFallback(int now) async {
    final extraSignals = <int>[
      ...await _readEarlierFocusFenceMorningSignals(now),
      if (_serviceStartedAtMs != null) _serviceStartedAtMs!,
    ];
    final int lastWakeAt = await _settings.getInt('wake_lock_last_at', 0);
    final int previousDeadline = await _settings.getInt('wake_lock_until', 0);
    int? resumeAt = _pendingMorningResumeAtMs;
    final int? restoredResumeAt = await _restorePendingMorningResume(now);
    if (restoredResumeAt != null &&
        (resumeAt == null || restoredResumeAt > resumeAt)) {
      resumeAt = restoredResumeAt;
      _pendingMorningResumeAtMs = restoredResumeAt;
    }
    final bool confirmedSameDayResume =
        resumeAt != null &&
        qualifiesTemporaryMorningResume(resumeAtMs: resumeAt, nowMs: now) &&
        canRearmAfterExpiredWakeLock(
          wakeAtMs: resumeAt,
          previousWakeAtMs: lastWakeAt,
          previousDeadlineMs: previousDeadline,
          nowMs: now,
        );
    final int? candidateStartAt = temporaryMorningStartAt(
      bootAtMs: _windowsBootAtMs,
      resumeAtMs: resumeAt,
      extraSignalAtMs: extraSignals,
      nowMs: now,
    );
    final int? startAt =
        confirmedSameDayResume ? resumeAt : candidateStartAt;
    if (startAt == null ||
        startAt > now ||
        !await _settings.getBool('wake_lock_enabled', false)) {
      return;
    }

    final day = wakeLockDay(startAt);
    if (day != wakeLockDay(now)) return;
    final cutoffMinute = await _latestWakeLockEndMinute();
    final configuredMinutes = await _settings.getInt('wake_lock_minutes', 120);
    var deadline = temporaryMorningBootDeadline(
      startAt,
      minutes: configuredMinutes,
    );
    if (cutoffMinute != null) {
      final cutoffAt = wakeLockDailyCutoffAt(startAt, cutoffMinute);
      if (cutoffAt < deadline) deadline = cutoffAt;
    }
    final source = startAt == _windowsBootAtMs
        ? wakeLockTemporaryMorningBootSource
        : startAt == _pendingMorningResumeAtMs
        ? wakeLockTemporaryMorningResumeSource
        : wakeLockTemporaryMorningCrossDeviceSource;
    final id = source == wakeLockTemporaryMorningBootSource
        ? 'windows-boot:$day'
        : source == wakeLockTemporaryMorningCrossDeviceSource
        ? 'cross-device-wake:$day:$startAt'
        : 'windows-resume:$day:$startAt';

    final applied = await DatabaseService.instance.db.transaction((txn) async {
      final rows = await txn.query('settings');
      final values = {for (final row in rows) row['key']: row['value']};
      final lastAt =
          int.tryParse(values['wake_lock_last_at']?.toString() ?? '') ?? 0;
      final previousDeadline =
          int.tryParse(values['wake_lock_until']?.toString() ?? '') ?? 0;
      final confirmedSameDayResume =
          source == wakeLockTemporaryMorningResumeSource &&
          resumeAt != null &&
          startAt == resumeAt &&
          canRearmAfterExpiredWakeLock(
            wakeAtMs: startAt,
            previousWakeAtMs: lastAt,
            previousDeadlineMs: previousDeadline,
            nowMs: now,
          );
      if (values['wake_lock_enabled'] != '1' ||
          values['wake_lock_first_use_skip_day'] == day ||
          (values[_firstWakeDayKey] == day && !confirmedSameDayResume)) {
        return false;
      }
      if (lastAt > 0 &&
          wakeLockDay(lastAt) == day &&
          !confirmedSameDayResume) {
        return false;
      }

      final updates = <String, String>{
        _firstWakeDayKey: day,
        'wake_lock_last_at': '$startAt',
        'wake_lock_started_at': '$startAt',
        'wake_lock_until': '${deadline > now ? deadline : 0}',
        'wake_lock_last_source': source,
        'wake_lock_last_id': id,
      };
      for (final entry in updates.entries) {
        await txn.rawInsert(
          'INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)',
          [entry.key, entry.value],
        );
      }
      return true;
    });
    if (!applied) return;

    if (deadline <= now) {
      AppLogger.instance.warn(
        'wake_lock: local morning fallback expired before app became ready; '
        'source=$source startAt=$startAt deadline=$deadline '
        'configuredMinutes=$configuredMinutes',
      );
      return;
    }
    AppLogger.instance.warn(
      'wake_lock: local morning fallback accepted; '
      'source=$source startAt=$startAt deadline=$deadline '
      'remainingMinutes=${((deadline - now) / 60000).ceil()} '
      'configuredMinutes=$configuredMinutes; RiseSync wake was not applied first',
    );
  }

  /// Records the local UI transition after its setting has been persisted.
  /// Cloud attribution is copied only when the signed document supplies it;
  /// missing actor metadata is represented explicitly rather than guessed.
  Future<void> recordSettingsAudit({
    required String source,
    required bool beforeEnabled,
    required int beforeMinutes,
    required bool afterEnabled,
    required int afterMinutes,
    int? remoteUpdatedAt,
    String? remoteDeviceId,
    String? remoteActor,
  }) async {
    try {
      final account = CloudAccountService.instance;
      final entry = buildWakeSettingsAuditEntry(
        observedAtMs: DateTime.now().millisecondsSinceEpoch,
        source: source,
        beforeEnabled: beforeEnabled,
        beforeMinutes: beforeMinutes,
        afterEnabled: afterEnabled,
        afterMinutes: afterMinutes,
        localDeviceId: await MacSyncService.instance.deviceId,
        accountName: account.username,
        remoteUpdatedAt: remoteUpdatedAt,
        remoteDeviceId: remoteDeviceId,
        remoteActor: remoteActor,
      );
      final raw = (await _settings.getString(_settingsAuditKey)) ?? '';
      final decoded = raw.isEmpty ? const <Object?>[] : jsonDecode(raw);
      final existing = decoded is List
          ? decoded.whereType<Map>().map(
              (item) => Map<String, Object?>.from(item),
            )
          : const <Map<String, Object?>>[];
      final next = appendWakeSettingsAuditEntry(existing, entry);
      await _settings.setString(_settingsAuditKey, jsonEncode(next));
    } catch (error) {
      AppLogger.instance.warn(
        'wake_lock: settings audit append failed; source=$source '
        'error=${error.runtimeType}',
      );
    }
  }

  String? _nonEmptyString(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  /// The caller has already authenticated and account-scoped this document.
  /// Kept separate from transport so deterministic offline replays exercise
  /// the exact same persisted transition path as the running consumer.
  Future<void> applyAuthenticatedCloudDocument(
    Map document, {
    required int now,
    required String username,
  }) async {
    // A pre-upgrade "next wake only" day marker is a policy decision, not a
    // wake event. Timestamp its first observation before replaying history.
    await _firstUsePolicyAcknowledgedAt(now);
    for (final event in wakeLockConfirmedCloudEvents(
      document,
      now: now,
      username: username,
    )) {
      await _apply(event, now);
    }
    final minutes = await _settings.getInt('wake_lock_minutes', 120);
    final journal = wakeAccountJournal(
      document,
      owner: username.toLowerCase(),
      now: now,
      minutes: minutes,
      enabled: false,
    );
    _sharedJournalBlocked = journal.blocked;
    if (!journal.blocked && journal.sleepAt > 0) {
      await _apply({
        'id': 'journal-sleep:${journal.sleepAt}',
        'source': 'risesync-sleep-confirmed',
        'sleepAt': journal.sleepAt,
      }, now);
    }
    if (journal.blocked) return;
    final cycle = wakeAccountValidatedCycle(
      document,
      owner: username.toLowerCase(),
      now: now,
      minutes: minutes,
    );
    if (cycle != null) {
      final applied = await applySharedAccountCycle(cycle, now: now);
      if (applied) {
        AppLogger.instance.info(
          'wake_cycle: shared morning cycle applied; '
          'cycleId=${cycle.cycleId} wakeAt=${cycle.localWakeAt} '
          'deadline=${cycle.localEndsAt} '
          'anchorSource=${cycle.anchor['source'] ?? 'unknown'} '
          'deviceId=${cycle.anchor['deviceId'] ?? 'unknown'}',
        );
        await _publishReceiverAck(cycle, now: now);
      }
    }
  }

  Future<void> _publishReceiverAck(
    WakeAccountCycle cycle, {
    required int now,
  }) async {
    final account = CloudAccountService.instance;
    final ownerId = account.cloudUserId;
    final username = account.username?.toLowerCase();
    final sourceDeviceId = cycle.anchor['deviceId'];
    final sourceEventId = cycle.anchor['id'];
    if (!account.isLoggedIn ||
        ownerId == null ||
        username != cycle.owner ||
        sourceDeviceId is! String ||
        sourceDeviceId.isEmpty ||
        sourceDeviceId == await MacSyncService.instance.deviceId ||
        sourceEventId is! String ||
        sourceEventId.isEmpty) {
      return;
    }
    final receiverDeviceId = await MacSyncService.instance.deviceId;
    bool current() =>
        account.isLoggedIn &&
        account.cloudUserId == ownerId &&
        account.username?.toLowerCase() == username;
    final rows = await DatabaseService.instance.db.query('settings');
    final values = {for (final row in rows) row['key']: row['value']};
    int number(String key) => int.tryParse(values[key]?.toString() ?? '') ?? 0;
    final expectedDeadline = cycle.enabled && cycle.endsAt > now
        ? cycle.localEndsAt
        : 0;
    if (!current() ||
        values['wake_lock_owner'] != ownerId ||
        values['wake_lock_account_cycle_id'] != cycle.cycleId ||
        number('wake_lock_started_at') != cycle.localWakeAt ||
        number('wake_lock_account_cycle_canonical_end') != cycle.localEndsAt ||
        number('wake_lock_until') != expectedDeadline ||
        values['wake_lock_last_source'] != wakeAccountCycleSource ||
        values['wake_lock_last_id'] != sourceEventId) {
      AppLogger.instance.warn(
        'wake_cycle: receiver ACK skipped; persisted local cycle did not match canonical cycle',
      );
      return;
    }
    final status = !cycle.enabled
        ? 'policy_disabled'
        : expectedDeadline == 0
        ? 'expired'
        : 'deadline_persisted';
    final ack = wakeReceiverAck(
      owner: username!,
      receiverDeviceId: receiverDeviceId,
      sourceDeviceId: sourceDeviceId,
      sourceEventId: sourceEventId,
      cycleId: cycle.cycleId,
      sourceRevision: cycle.revision,
      wakeAt: cycle.localWakeAt,
      canonicalDeadline: cycle.localEndsAt,
      persistedDeadline: expectedDeadline,
      acknowledgedAt: now,
      status: status,
    );
    try {
      await account.updateCloudAppState('pomodoroWake', (currentDocument) {
        return mergeWakeReceiverAck(currentDocument, ack);
      });
      if (!current()) return;
      final readback = await account.readCloudAppState('pomodoroWake');
      if (!current()) return;
      if (!wakeReceiverAckMatches(readback, ack)) {
        AppLogger.instance.warn(
          'wake_cycle: receiver ACK server read-after-write did not match; '
          'cycleId=${cycle.cycleId} revision=${cycle.revision}',
        );
        return;
      }
      AppLogger.instance.info(
        'wake_cycle: Windows receiver ACK confirmed by server read-after-write; '
        'cycleId=${cycle.cycleId} revision=${cycle.revision} '
        'deadline=$expectedDeadline status=$status',
      );
    } catch (error) {
      AppLogger.instance.warn(
        'wake_cycle: receiver ACK publish/readback failed '
        '(${account.safeCloudErrorLabel(error)}); cycleId=${cycle.cycleId}',
      );
    }
  }

  Future<int> _firstUsePolicyAcknowledgedAt(int now) async {
    final today = wakeLockDay(now);
    return DatabaseService.instance.db.transaction((txn) async {
      final rows = await txn.query('settings');
      final v = {for (final row in rows) row['key']: row['value']};
      int number(String key) => int.tryParse(v[key]?.toString() ?? '') ?? 0;
      final marker =
          v['wake_lock_first_use_skip_day'] == today ||
          (v[_firstWakeDayKey] == today &&
              number('wake_lock_last_at') == 0 &&
              number('wake_lock_started_at') == 0);
      if (!marker) return 0;
      final saved = number('wake_lock_first_use_skip_at');
      if (saved > 0 && saved <= now + 60000) return saved;
      await txn.rawInsert(
        'INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)',
        ['wake_lock_first_use_skip_at', '$now'],
      );
      return now;
    });
  }

  /// Ingest only a journal-validated provisional account cycle. Explicit
  /// cancellations/expired acknowledgements cannot be replayed into a lock.
  Future<bool> applySharedAccountCycle(
    WakeAccountCycle cycle, {
    required int now,
  }) async {
    bool release = false;
    final applied = await DatabaseService.instance.db.transaction((txn) async {
      final rows = await txn.query('settings');
      final v = {for (final row in rows) row['key']: row['value']};
      int number(String key) => int.tryParse(v[key]?.toString() ?? '') ?? 0;
      final account = CloudAccountService.instance;
      // Production uses canonical ID for local storage and canonical username
      // on the wire. Transport-free tests use that same username as owner key.
      final owner = v['wake_lock_owner'];
      if ((v['wake_lock_enabled'] != null && v['wake_lock_enabled'] != '1') ||
          owner == null ||
          (account.isLoggedIn
              ? account.username?.toLowerCase() != cycle.owner ||
                    account.cloudUserId != owner
              : owner != cycle.owner))
        return false;
      final oldAt = number('wake_lock_started_at');
      final oldUntil = number('wake_lock_until');
      final lastAt = number('wake_lock_last_at');
      final sleep = number('wake_lock_last_confirmed_sleep_at');
      if (cycle.wakeAt <= sleep ||
          v['wake_lock_first_use_skip_day'] == wakeLockDay(cycle.localWakeAt) ||
          (v[_firstWakeDayKey] == wakeLockDay(cycle.localWakeAt) && oldAt == 0))
        return false;
      final sameEpisode =
          oldAt > 0 &&
          (cycle.wakeAt <= oldAt ||
              wakeLockDay(cycle.localWakeAt) == wakeLockDay(oldAt));
      // A confirmed resleep permits a fresh cycle; ordinary later input does
      // not restart a completed/cancelled episode on the same date.
      final newAfterSleep = sleep > 0 && sleep >= oldAt && cycle.wakeAt > sleep;
      if (sameEpisode && !newAfterSleep && oldUntil == 0 && lastAt > 0)
        return false;
      final source = v['wake_lock_last_source'];
      if ((source == 'user-confirmed' || source == 'risesync-nap-awake') &&
          sameEpisode &&
          !newAfterSleep)
        return false;
      // The Mac/RiseSync cycle owns the absolute deadline. Local duration,
      // class and cutoff policy may pause enforcement, but must not rewrite
      // the shared cycle timestamp or the receiver ACK's applied deadline.
      final until = cycle.enabled && cycle.endsAt > now ? cycle.localEndsAt : 0;
      final updates = <String, String>{
        _firstWakeDayKey: wakeLockDay(cycle.localWakeAt),
        'wake_lock_started_at': '${cycle.localWakeAt}',
        'wake_lock_last_at': '${cycle.localWakeAt}',
        'wake_lock_last_source': wakeAccountCycleSource,
        'wake_lock_last_id': '${cycle.anchor['id']}',
        'wake_lock_account_cycle_id': cycle.cycleId,
        'wake_lock_account_cycle_revision': '${cycle.revision}',
        'wake_lock_account_cycle_canonical_end': '${cycle.localEndsAt}',
        'wake_lock_until': '$until',
      };
      for (final entry in updates.entries)
        await txn.rawInsert(
          'INSERT OR REPLACE INTO settings (key,value) VALUES (?,?)',
          [entry.key, entry.value],
        );
      release = until == 0;
      return true;
    });
    if (applied && release && _ownsBreak?.call() == true) await _stop?.call();
    return applied;
  }

  Future<void> _extendActiveWakeDeadline(int now, int minutes) async {
    final int existing = await _settings.getInt('wake_lock_until', 0);
    final int started = await _settings.getInt('wake_lock_started_at', 0);
    final String source =
        await _settings.getString('wake_lock_last_source') ?? '';
    final String? id = await _settings.getString('wake_lock_last_id');
    if (existing <= now || started <= 0 || id == null || source.isEmpty) {
      return;
    }
    final Map schedule = await ClassLockPreparationService.read();
    final Object? rawClasses = schedule['classes'];
    final int? updated = wakeLockDeadline(
      {
        'id': id,
        'source': source,
        'wakeAt': started,
        'evidenceDurationSeconds': 300,
        'evidenceSampleCount': 2,
      },
      now,
      minutes,
      rawClasses is List ? rawClasses : const <Object?>[],
      latestEndMinuteOfDay: await _latestWakeLockEndMinute(),
    );
    if (updated != null && updated > existing) {
      await _settings.setInt('wake_lock_until', updated);
      AppLogger.instance.info(
        'wake_lock: extended active wake deadline to match updated RiseSync duration; '
        'deadline=$updated minutes=$minutes',
      );
    }
  }

  void _logObservedCloudWakeDocument(Map<String, Object?> doc) {
    final Object? rawSettings = doc['wakeSettings'];
    final Map? settings = rawSettings is Map ? rawSettings : null;
    final Object? settingsStamp = settings?['updatedAt'];
    final Object? rawEvent = doc['wakeEvent'];
    final Map? event = rawEvent is Map ? rawEvent : null;
    final Object? rawEventId = event?['id'];
    final String? eventId = rawEventId is String && rawEventId.isNotEmpty
        ? rawEventId
        : null;

    if (!_observedCloudWakeDocument ||
        settingsStamp != _observedRiseSettingsUpdatedAt) {
      final Object? enabled = settings?['enabled'];
      final Object? minutes = settings?['blockMinutes'];
      final String enabledLabel = enabled is bool ? '$enabled' : 'unknown';
      final String minutesLabel = minutes is num ? '$minutes' : 'unknown';
      final String stampLabel = settingsStamp?.toString() ?? 'missing';
      final String eventIdLabel = eventId ?? 'none';
      final String eventSourceLabel = event?['source'] is String
          ? event!['source'] as String
          : 'none';
      final String wakeAtLabel = event?['wakeAt']?.toString() ?? 'none';
      AppLogger.instance.info(
        'wake_lock: Cloud pomodoroWake document read; '
        'settingsEnabled=$enabledLabel settingsMinutes=$minutesLabel '
        'settingsUpdatedAt=$stampLabel eventId=$eventIdLabel '
        'eventSource=$eventSourceLabel wakeAt=$wakeAtLabel',
      );
      _observedRiseSettingsUpdatedAt = settingsStamp;
    }
    if (eventId != null && eventId != _observedWakeEventId) {
      _observedWakeEventId = eventId;
      final Object? source = event?['source'];
      final Object? wakeAt = event?['wakeAt'];
      final Object? evidenceDuration = event?['evidenceDurationSeconds'];
      final Object? evidenceCount = event?['evidenceSampleCount'];
      AppLogger.instance.info(
        'wake_lock: new Cloud wake event observed; id=$eventId '
        'source=${source ?? 'unknown'} wakeAt=${wakeAt ?? 'unknown'} '
        'confirmationPolicy=shared-confirmed-only '
        'evidenceDurationSeconds=${evidenceDuration ?? 'missing'} '
        'evidenceSampleCount=${evidenceCount ?? 'missing'}',
      );
    }
    _observedCloudWakeDocument = true;
  }

  Future<void> _apply(Map event, int now) async {
    final last = await _settings.getInt('wake_lock_last_at', 0);
    if (event['id'] == await _settings.getString('wake_lock_last_id')) return;
    if (event['source'] == 'risesync-sleep-confirmed') {
      final at = event['sleepAt'];
      if (event['id'] is! String ||
          at is! num ||
          !at.isFinite ||
          at <= 0 ||
          at < last ||
          at > now + 60000) {
        return;
      }
      final seenSleep = await _settings.getInt(
        'wake_lock_last_confirmed_sleep_at',
        0,
      );
      if (at <= seenSleep) return;
      final policyAcknowledgedAt = await _firstUsePolicyAcknowledgedAt(now);
      if (policyAcknowledgedAt > 0 && at <= policyAcknowledgedAt) {
        // Importing old sleep evidence must not erase a later "next wake"
        // preference or manufacture a new wake during this installation.
        await _settings.setInt('wake_lock_last_confirmed_sleep_at', at.toInt());
        return;
      }
      await cancel();
      await _settings.setInt('wake_lock_last_at', at.toInt());
      await _settings.setString('wake_lock_last_id', event['id'] as String);
      await _settings.setString(
        'wake_lock_last_source',
        'risesync-sleep-confirmed',
      );
      await _settings.setInt('wake_lock_started_at', 0);
      await _settings.setInt('wake_lock_last_confirmed_sleep_at', at.toInt());
      await _settings.setString(_firstWakeDayKey, '');
      await _settings.setString('wake_lock_first_use_skip_day', '');
      await _settings.setInt('wake_lock_first_use_skip_at', 0);
      return;
    }
    final wake = event['wakeAt'];
    if (wake is! num || !wake.isFinite) return;
    // Earlier confirmations can shorten this cycle, but a replay of the
    // previous cycle must never cross a confirmed resleep boundary.
    final int lastConfirmedSleepAt = await _settings.getInt(
      'wake_lock_last_confirmed_sleep_at',
      0,
    );
    final int lastLocalSleepAt = await _settings.getInt(
      'wake_lock_local_last_sleep_at',
      0,
    );
    if (wake <= lastConfirmedSleepAt || wake <= lastLocalSleepAt) return;
    final minutes = await _settings.getInt('wake_lock_minutes', 120);
    final cutoffMinute = await _latestWakeLockEndMinute();
    if (wake <= last) {
      final source = await _settings.getString('wake_lock_last_source');
      if (source != 'user-confirmed' &&
          source != 'risesync-nap-awake' &&
          source != wakeAccountCycleSource)
        return;
      final rawCache = await ClassLockPreparationService.read();
      final cache = _classContextFresh(rawCache, now)
          ? rawCache
          : <String, Object?>{'classes': []};
      final corrected = wakeLockEarlierConfirmedDeadline(
        event: event,
        originalWakeAt: await _settings.getInt('wake_lock_started_at', last),
        existingDeadline: await _settings.getInt('wake_lock_until', 0),
        now: now,
        minutes: minutes,
        classes: cache['classes'] as List? ?? [],
        latestEndMinuteOfDay: cutoffMinute,
      );
      if (corrected != null) {
        await _settings.setInt('wake_lock_started_at', wake.toInt());
        await _settings.setInt('wake_lock_until', corrected);
        if (corrected == 0 && _ownsBreak?.call() == true) await _stop?.call();
        AppLogger.instance.info(
          'wake_lock: earlier shared confirmation shortened deadline=$corrected',
        );
      }
      return;
    }
    final wakeDate = DateTime.fromMillisecondsSinceEpoch(wake.toInt());
    final wakeDay =
        '${wakeDate.year.toString().padLeft(4, '0')}-'
        '${wakeDate.month.toString().padLeft(2, '0')}-'
        '${wakeDate.day.toString().padLeft(2, '0')}';
    final firstWakeDay = await _settings.getString(_firstWakeDayKey);
    final original = await _settings.getInt('wake_lock_started_at', last);
    final repair =
        firstWakeDay == wakeDay &&
        wakeLockCanRepairOrphanedDay(
          lastWakeAt: last,
          lastSource: await _settings.getString('wake_lock_last_source') ?? '',
          deadline: await _settings.getInt('wake_lock_until', 0),
          startedAt: original,
          now: now,
          minutes: minutes,
        );
    if (firstWakeDay == wakeDay && !repair) {
      // Same-cycle duplicates cannot open another window. A later
      // confirmed Windows suspend/resume may re-arm only after the prior
      // deadline expires; ordinary input cannot stand in for that boundary.
      if (event['id'] is String) {
        await _settings.setString('wake_lock_last_id', event['id'] as String);
      }
      AppLogger.instance.info(
        'wake_lock: ignored additional wake event for already-recorded day '
        '$wakeDay; id=${event['id']}',
      );
      return;
    }
    final rawCache = await ClassLockPreparationService.read();
    final cache = _classContextFresh(rawCache, now)
        ? rawCache
        : <String, Object?>{'classes': []};
    // Missing timetable data is not a reason to discard confirmed wake data.
    // Stale intervals are not invented as active class exemptions.
    // Validate independently of class/expiry before acknowledging the event.
    final initialDeadline = wakeLockDeadline(
      event,
      wake.toInt(),
      minutes,
      [],
      latestEndMinuteOfDay: cutoffMinute,
    );
    if (initialDeadline == null) {
      final afterCutoff =
          cutoffMinute != null &&
          wake.toInt() >= wakeLockDailyCutoffAt(wake.toInt(), cutoffMinute);
      if (!afterCutoff) return;
      // A late wake is recorded for de-duplication, but cannot trigger a lock
      // that would start after the user's daily cutoff.
      await _settings.setInt('wake_lock_last_at', wake.toInt());
      await _settings.setString(_firstWakeDayKey, wakeDay);
      await _settings.setInt('wake_lock_started_at', wake.toInt());
      await _settings.setInt('wake_lock_until', 0);
      await _settings.setString('wake_lock_last_id', event['id'] as String);
      await _settings.setString(
        'wake_lock_last_source',
        event['source'] as String,
      );
      if (_ownsBreak?.call() == true) await _stop?.call();
      AppLogger.instance.info(
        'wake_lock: accepted wake event after daily cutoff; no lock started',
      );
      return;
    }
    await _settings.setString(_firstWakeDayKey, wakeDay);
    final previousDate = DateTime.fromMillisecondsSinceEpoch(last);
    final date = DateTime.fromMillisecondsSinceEpoch(wake.toInt());
    final sameDay =
        last > 0 &&
        date.year == previousDate.year &&
        date.month == previousDate.month &&
        date.day == previousDate.day &&
        await _settings.getString('wake_lock_last_source') !=
            'risesync-sleep-confirmed';
    final anchored = (repair || sameDay) && original > 0
        ? original
        : wake.toInt();
    if (repair) {
      AppLogger.instance.warn(
        'wake_lock: repairing orphaned first-wake record; original deadline anchor=$anchored',
      );
    }
    final until = wakeLockDeadline(
      {...event, 'wakeAt': anchored},
      now,
      minutes,
      cache['classes'] as List? ?? [],
      latestEndMinuteOfDay: cutoffMinute,
    );
    await _settings.setString('wake_lock_last_id', event['id'] as String);
    await _settings.setInt('wake_lock_last_at', wake.toInt());
    await _settings.setString(
      'wake_lock_last_source',
      event['source'] as String,
    );
    await _settings.setInt('wake_lock_started_at', anchored);
    final old = await _settings.getInt('wake_lock_until', 0);
    final next = wakeLockDeadlineAfterEvent(
      existingDeadlineMs: old,
      candidateDeadlineMs: until,
      nowMs: now,
    );
    await _settings.setInt('wake_lock_until', next);
    if (until == null) {
      AppLogger.instance.info(
        'wake_lock: event recorded but class schedule excluded a new lock; '
        'preservedActiveDeadline=${old > now}',
      );
    } else {
      AppLogger.instance.info(
        'wake_lock: event accepted; id=${event['id']} '
        'source=${event['source']} deadline=$next',
      );
    }
  }

  bool _classContextFresh(Map cache, int now) {
    final stamp = cache['scheduleUpdatedAt'];
    return stamp is int &&
        stamp > 0 &&
        stamp <= now + 60000 &&
        now - stamp <= 86400000;
  }
}
