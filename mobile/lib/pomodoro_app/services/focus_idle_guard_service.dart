import 'dart:async';
import 'package:flutter/foundation.dart';
import 'focus_absence_tracker.dart';
import 'human_input_presence_service.dart';
import 'settings_service.dart';
import 'activity_focus_starter.dart'; 

class FocusIdleGuardService {
  static final FocusIdleGuardService instance = FocusIdleGuardService._();
  
  final FocusAbsenceTracker _tracker = FocusAbsenceTracker();
  final DateTime Function() _now;
  final int? Function() _readLocalIdleMs;
  final Future<bool> Function() _enabledCheck;
  final bool _automaticPolling;

  Timer? _timer;
  bool _started = false;
  bool get isRunning => _started;
  bool _inProgress = false;
  int _generation = 0;
  String? _currentSessionId;
  bool _trackedWasBreak = false;

  bool Function()? _isTimerRunning;
  String? Function()? _currentSessionIdProvider;
  bool Function()? _isBreakRunning;
  bool Function()? _isRemoteMirrored;
  Future<void> Function(String sessionId, bool away, Duration? completedAbsence)? _onPresence;
  int? Function()? _peerActivityAgeMs;

  FocusIdleGuardService._({
    DateTime Function()? now,
    int? Function()? readLocalIdleMs,
    Future<bool> Function()? enabledCheck,
    bool automaticPolling = true,
  })  : _now = now ?? DateTime.now,
        _readLocalIdleMs = readLocalIdleMs ?? _verifiedIdle,
        _enabledCheck = enabledCheck ?? (() => Future.value(SettingsService.instance.getBool(SettingsService.kFocusAutoPauseEnabled, true))),
        _automaticPolling = automaticPolling;

  @visibleForTesting
  factory FocusIdleGuardService.forTesting({
    required DateTime Function() now,
    required int? Function() read,
    Future<bool> Function()? enabled,
  }) => FocusIdleGuardService._(now: now, readLocalIdleMs: read, enabledCheck: enabled, automaticPolling: false);

  static int? _verifiedIdle() {
    final input = HumanInputPresenceService.instance;
    return activityInputIsVerified(
      hooksInstalled: input.isInstalled,
      hasObservedGenuineInput: input.hasObservedGenuineInput,
      inputSource: input.lastGenuineInputSource,
    ) ? input.msSinceLastGenuineInput() : null;
  }

  void start({
    required bool Function() isTimerRunning,
    required String? Function() currentSessionId,
    required bool Function() isBreakRunning,
    required bool Function() isRemoteMirrored,
    required Future<void> Function(String sessionId, bool away, Duration? completedAbsence) onPresence,
    int? Function()? peerActivityAgeMs,
  }) {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _tracker.reset();
    _currentSessionId = null;
    _trackedWasBreak = false;
    _isTimerRunning = isTimerRunning;
    _currentSessionIdProvider = currentSessionId;
    _isBreakRunning = isBreakRunning;
    _isRemoteMirrored = isRemoteMirrored;
    _onPresence = onPresence;
    _peerActivityAgeMs = peerActivityAgeMs;
    _started = true;
    if (_automaticPolling) _timer = Timer.periodic(const Duration(seconds: 5), (_) => pollForTesting());
  }

  void stop() {
    _generation++;
    _timer?.cancel();
    _started = false;
    _onPresence = null;
    _tracker.reset();
  }

  Future<void> pollForTesting() async {
    if (!_started || _inProgress) return;
    final gen = _generation;
    final id = _currentSessionIdProvider?.call();
    final isBreak = _isBreakRunning?.call() ?? false;
    if (id == null || !(_isTimerRunning?.call() ?? false)) {
      _tracker.reset();
      _currentSessionId = null;
      return;
    }

    _inProgress = true;
    try {
      final isEnabled = await _enabledCheck();
      if (_generation != gen || _currentSessionIdProvider?.call() != id) return;
      
      if (!isEnabled) {
        _tracker.reset();
        _currentSessionId = null;
        await _onPresence?.call(id, false, null);
        return;
      }

      if (_currentSessionId != null && _currentSessionId != id) {
        if (_trackedWasBreak || !isBreak) _tracker.reset();
      }
      _currentSessionId = id;
      _trackedWasBreak = isBreak;

      final sample = _tracker.observe(
        now: _now(),
        localIdleMs: _readLocalIdleMs(),
        peerIdleMs: _peerActivityAgeMs?.call(),
        remoteMirrored: _isRemoteMirrored?.call() ?? false,
      );

      if (_generation == gen && _currentSessionIdProvider?.call() == id) {
        await _onPresence?.call(id, sample.isAway, sample.completedAbsence);
      }
    } catch (_) {
      if (_generation == gen) _tracker.reset();
    } finally {
      _inProgress = false;
    }
  }
}
