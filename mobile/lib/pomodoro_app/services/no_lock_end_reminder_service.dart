import 'dart:async';
import 'dart:convert';

import '../models/no_lock_slot.dart';
import 'app_logger.dart';
import 'notification_service.dart';
import 'no_lock_schedule_service.dart';
import 'settings_service.dart';

/// Reminds the user shortly before a recurring no-lock window ends. Locking
/// does not begin at the boundary itself; the next break can be locked.
class NoLockEndReminderService {
  NoLockEndReminderService._();
  static final NoLockEndReminderService instance = NoLockEndReminderService._();

  static const List<Duration> _leadTimes = <Duration>[
    Duration(minutes: 30),
    Duration(minutes: 10),
  ];
  static const Duration _pollInterval = Duration(seconds: 15);

  Timer? _timer;
  bool _checking = false;
  final Set<String> _sent = <String>{};

  void start() {
    _timer?.cancel();
    unawaited(_check());
    _timer = Timer.periodic(_pollInterval, (_) => unawaited(_check()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      final SettingsService settings = SettingsService.instance;
      if (!await settings.getBool(SettingsService.kBreakStrictLockEnabled, false) ||
          await settings.getBool(SettingsService.kLockFeatureDisabled, false)) {
        return;
      }

      final String? raw = await settings.getString(SettingsService.kNoLockScheduleSlotsJson);
      if (raw == null || raw.isEmpty) return;
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final List<NoLockSlot> slots = decoded
          .map(NoLockSlot.fromJson)
          .whereType<NoLockSlot>()
          .toList(growable: false);
      final DateTime now = DateTime.now();
      final DateTime? end = nextNoLockCoverageEnd(slots, now);
      if (end == null) return;

      for (final Duration lead in _leadTimes) {
        final Duration remaining = end.difference(now);
        // A 60-second window tolerates timer jitter, app startup and brief
        // suspend/resume delays while keeping the toast close to the target.
        if (remaining > lead || remaining <= lead - const Duration(minutes: 1)) continue;
        final String key = '${end.millisecondsSinceEpoch}:${lead.inMinutes}';
        if (!_sent.add(key)) continue;
        final String mins = lead.inMinutes.toString();
        AppLogger.instance.info(
          'no_lock_reminder: notified $mins minutes before exception ends at $end',
        );
        unawaited(NotificationService.instance.show(
          '잠금 예외 시간 종료 $mins분 전',
          '금지 시간이 끝난 뒤 다음 휴식부터 실제 잠금이 적용될 수 있어요. 하던 작업을 저장해 주세요.',
        ));
      }

      final int cutoff = now.subtract(const Duration(days: 8)).millisecondsSinceEpoch;
      _sent.removeWhere((String key) {
        final int? timestamp = int.tryParse(key.split(':').first);
        return timestamp == null || timestamp < cutoff;
      });
    } catch (e) {
      AppLogger.instance.warn('no_lock_reminder: check failed: $e');
    } finally {
      _checking = false;
    }
  }
}

/// Finds the next moment at which the union of all weekly no-lock slots stops
/// covering the clock. Overlapping/touching slots are treated as one window.
DateTime? nextNoLockCoverageEnd(List<NoLockSlot> slots, DateTime now) {
  if (slots.isEmpty) return null;
  final List<DateTime> candidates = <DateTime>[];

  for (int dayOffset = -1; dayOffset <= 8; dayOffset++) {
    final DateTime date = DateTime(now.year, now.month, now.day).add(Duration(days: dayOffset));
    for (final NoLockSlot slot in slots) {
      if (date.weekday - 1 != slot.day) continue;
      final DateTime start = DateTime(date.year, date.month, date.day)
          .add(Duration(minutes: slot.startMinute));
      DateTime end = DateTime(date.year, date.month, date.day)
          .add(Duration(minutes: slot.endMinute));
      if (slot.endMinute < slot.startMinute) {
        end = end.add(const Duration(days: 1));
      }
      if (end.isAfter(now) && !start.isAfter(end)) candidates.add(end);
    }
  }

  candidates.sort();
  for (final DateTime candidate in candidates) {
    final bool coveredBefore = slotsCoverNow(
      slots,
      candidate.subtract(const Duration(minutes: 1)),
    );
    final bool coveredAtEnd = slotsCoverNow(slots, candidate);
    if (coveredBefore && !coveredAtEnd) return candidate;
  }
  return null;
}
