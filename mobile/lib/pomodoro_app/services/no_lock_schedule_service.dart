import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/no_lock_slot.dart';
import 'cloud_account_service.dart';
import 'settings_service.dart';

const Uuid _uuid = Uuid();

/// Recurring weekly "잠금 예외 스케줄": while a [NoLockSlot] is active, breaks
/// still run exactly as normal (timer, overlay, sound) — only
/// [LockScreenService]'s `LockWorkStation` call is suppressed, per user
/// request: "그 스케줄의 시간에는 포모도로의 쉬는 시간을 쓰지만, lock을 허용하지 않는다".
class NoLockScheduleService extends StateNotifier<List<NoLockSlot>> {
  NoLockScheduleService() : super(const <NoLockSlot>[]) {
    _load();
  }

  final SettingsService _settings = SettingsService.instance;

  Future<void> _load() async {
    state = await _readSlots();
  }

  Future<List<NoLockSlot>> _readSlots() async {
    final String? raw = await _settings.getString(SettingsService.kNoLockScheduleSlotsJson);
    if (raw == null || raw.isEmpty) return const <NoLockSlot>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <NoLockSlot>[];
      return decoded.map(NoLockSlot.fromJson).whereType<NoLockSlot>().toList();
    } catch (_) {
      return const <NoLockSlot>[];
    }
  }

  Future<void> _save(List<NoLockSlot> slots, {required bool notifySync, int? updatedAtMs}) async {
    state = slots;
    await _settings.setString(
      SettingsService.kNoLockScheduleSlotsJson,
      jsonEncode(slots.map((NoLockSlot s) => s.toJson()).toList()),
    );
    await _settings.setInt(
      SettingsService.kNoLockScheduleUpdatedAt,
      updatedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
    if (notifySync) {
      CloudAccountService.instance.schedulePush();
    }
  }

  Future<void> addSlot({required int day, required int startMinute, required int endMinute}) async {
    final NoLockSlot slot = NoLockSlot(id: _uuid.v4(), day: day, startMinute: startMinute, endMinute: endMinute);
    await _save(<NoLockSlot>[...state, slot], notifySync: true);
  }

  /// Adds the same time range across multiple days at once — mirrors
  /// 6VPN's "시간 + 요일 한 번에" bulk dialog. [replaceExisting] clears each
  /// selected day's existing slots first instead of appending.
  Future<void> addBulk({
    required List<int> days,
    required int startMinute,
    required int endMinute,
    bool replaceExisting = false,
  }) async {
    List<NoLockSlot> next = state;
    if (replaceExisting) {
      final Set<int> daySet = days.toSet();
      next = next.where((NoLockSlot s) => !daySet.contains(s.day)).toList();
    }
    next = <NoLockSlot>[
      ...next,
      for (final int d in days) NoLockSlot(id: _uuid.v4(), day: d, startMinute: startMinute, endMinute: endMinute),
    ];
    await _save(next, notifySync: true);
  }

  Future<void> removeSlot(String id) async {
    await _save(state.where((NoLockSlot s) => s.id != id).toList(), notifySync: true);
  }

  Future<void> clearAll() async {
    await _save(const <NoLockSlot>[], notifySync: true);
  }

  /// Replaces the schedule with exact data from a sync source.
  /// This updates local storage and in-memory state, but does not trigger
  /// another sync push back immediately.
  Future<void> applyFromSync(List<NoLockSlot> slots, {required int updatedAtMs}) async {
    await _save(slots, notifySync: false, updatedAtMs: updatedAtMs);
  }

  /// True if [now] (default: current wall-clock time) falls inside any
  /// configured slot. Overnight slots (endMinute < startMinute, e.g.
  /// 22:00-06:00) wrap past midnight onto the following day, same as
  /// [LockScreenService]'s existing single-window schedule check.
  bool isNoLockAt(DateTime now) => slotsCoverNow(state, now);

  /// Static, Riverpod-independent check — used by [LockScreenService], which
  /// (like the rest of this app's non-widget services) reads settings
  /// directly rather than going through a provider. Reads slots fresh from
  /// storage each call; this only runs once per break start, never on a
  /// hot path.
  static Future<bool> isNoLockNow() async {
    final NoLockScheduleService tmp = NoLockScheduleService._raw();
    final List<NoLockSlot> slots = await tmp._readSlots();
    return slotsCoverNow(slots, DateTime.now());
  }

  NoLockScheduleService._raw() : super(const <NoLockSlot>[]);
}

/// True if [now] falls inside any of [slots]. Overnight slots (endMinute <
/// startMinute, e.g. 22:00-06:00) wrap past midnight onto the following
/// day.
bool slotsCoverNow(List<NoLockSlot> slots, DateTime now) {
  final int nowMin = now.hour * 60 + now.minute;
  // DateTime.weekday: 1=Mon..7=Sun -> slot day: 0=Mon..6=Sun
  final int today = now.weekday - 1;
  final int yesterday = (today + 6) % 7;

  for (final NoLockSlot s in slots) {
    if (s.startMinute <= s.endMinute) {
      if (s.day == today && nowMin >= s.startMinute && nowMin < s.endMinute) return true;
    } else {
      // Overnight: active from startMinute today through endMinute the next
      // day. Matches if it's "today" and we're past start, OR "today" is
      // the day after an overnight slot that started yesterday and we're
      // still before its end.
      if (s.day == today && nowMin >= s.startMinute) return true;
      if (s.day == yesterday && nowMin < s.endMinute) return true;
    }
  }
  return false;
}

final StateNotifierProvider<NoLockScheduleService, List<NoLockSlot>> noLockScheduleProvider =
    StateNotifierProvider<NoLockScheduleService, List<NoLockSlot>>((Ref ref) => NoLockScheduleService());
