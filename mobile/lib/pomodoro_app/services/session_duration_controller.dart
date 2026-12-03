import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'cloud_account_service.dart';
import 'icloud_sync_service.dart';
import 'mac_sync_service.dart';
import 'schedule_audit_service.dart';
import 'settings_service.dart';

/// Shared, reactive holder for the focus/break durations so the 설정 tab's
/// sliders and the 타이머 tab's presets/steppers stay in sync live and both
/// write through to the same `settings` table keys that `TimerEngine`
/// reads from at the start of every session. Defaults stay 60min/10min for
/// a brand-new install; whatever the user last set becomes the new
/// default on every subsequent app launch (persisted, not a one-off).
class SessionDurations {
  const SessionDurations({this.focusSec = 60 * 60, this.breakSec = 10 * 60});
  final int focusSec;
  final int breakSec;

  int get focusMin => (focusSec / 60).round();
  int get breakMin => (breakSec / 60).round();

  SessionDurations copyWith({int? focusSec, int? breakSec}) => SessionDurations(
    focusSec: focusSec ?? this.focusSec,
    breakSec: breakSec ?? this.breakSec,
  );
}

class SessionDurationController extends StateNotifier<SessionDurations> {
  SessionDurationController() : super(const SessionDurations()) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    final int focusSec = await _settings.getInt(
      SettingsService.kFocusDurationSec,
      60 * 60,
    );
    final int breakSec = await _settings.getInt(
      SettingsService.kBreakDurationSec,
      10 * 60,
    );
    state = SessionDurations(focusSec: focusSec, breakSec: breakSec);
  }

  Future<void> setFocusMinutes(int minutes) async {
    final int sec = minutes.clamp(5, 180) * 60;
    await _saveDurations(
      state.copyWith(focusSec: sec),
      command: 'setFocusMinutes',
    );
  }

  Future<void> setBreakMinutes(int minutes) async {
    final int sec = minutes.clamp(1, 60) * 60;
    await _saveDurations(
      state.copyWith(breakSec: sec),
      command: 'setBreakMinutes',
    );
  }

  Future<void> setBoth({
    required int focusMinutes,
    required int breakMinutes,
    String source = 'settings_ui',
  }) async {
    final int focusSec = focusMinutes.clamp(5, 180) * 60;
    final int breakSec = breakMinutes.clamp(1, 60) * 60;
    await _saveDurations(
      SessionDurations(focusSec: focusSec, breakSec: breakSec),
      command: 'setBoth',
      source: source,
    );
  }

  Future<void> _saveDurations(
    SessionDurations next, {
    required String command,
    String source = 'settings_ui',
  }) async {
    final SessionDurations before = state;
    final Map<String, int> beforeValue = <String, int>{
      'focusSec': before.focusSec,
      'breakSec': before.breakSec,
    };
    final Map<String, int> requested = <String, int>{
      'focusSec': next.focusSec,
      'breakSec': next.breakSec,
    };
    await ScheduleAuditService.instance.record(
      action: 'session_duration_change_requested',
      source: source,
      before: beforeValue,
      requested: <String, Object?>{'command': command, ...requested},
      outcome: 'pending',
    );
    try {
      await _settings.setInt(SettingsService.kFocusDurationSec, next.focusSec);
      await _settings.setInt(SettingsService.kBreakDurationSec, next.breakSec);
      final bool cloudConnected = CloudAccountService.instance.isLoggedIn;
      if (cloudConnected) CloudAccountService.instance.schedulePush();
      MacSyncService.instance.schedulePush();
      IcloudSyncService.instance.schedulePush();
      state = next;
      await ScheduleAuditService.instance.record(
        action: 'session_duration_change_completed',
        source: 'settings_ui',
        before: beforeValue,
        requested: requested,
        outcome: cloudConnected
            ? 'saved_local_cloud_push_queued'
            : 'saved_local_cloud_not_connected',
      );
    } catch (error) {
      state = before;
      await ScheduleAuditService.instance.record(
        action: 'session_duration_change_failed',
        source: 'settings_ui',
        before: beforeValue,
        requested: requested,
        outcome: 'failed',
        detail: error.toString(),
      );
      rethrow;
    }
  }
}

final StateNotifierProvider<SessionDurationController, SessionDurations>
sessionDurationsProvider =
    StateNotifierProvider<SessionDurationController, SessionDurations>(
      (Ref ref) => SessionDurationController(),
    );
