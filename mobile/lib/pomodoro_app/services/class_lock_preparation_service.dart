import 'dart:async';
import 'dart:convert';

import 'settings_service.dart';
import 'break_lock_policy.dart';

/// Class timestamps stay absolute (epoch milliseconds), including across midnight.
int classPreparationMinutesBefore(Map<String, Object?> data) {
  final Object? value = data['minutesBefore'];
  return value is int && value >= 0 && value <= 180 ? value : 30;
}

bool classPreparationCovers(Map<String, Object?> data, int nowMs) {
  if (data['enabled'] == false) return false;
  final int minutesBefore = classPreparationMinutesBefore(data);
  final Object? classes = data['classes'];
  if (classes is! List) return false;
  return classes.any((Object? item) {
    if (item is! Map) return false;
    final Object? start = item['startAtMs'];
    final Object? end = item['endAtMs'];
    return start is int &&
        end is int &&
        end > start &&
        nowMs >= start - Duration(minutes: minutesBefore).inMilliseconds &&
        nowMs < end;
  });
}

bool classIntervalBlocksPomodoro(Map<String, Object?> data, int nowMs) {
  // New schedule payloads express per-course opt-in intervals. Use them even
  // when empty; only legacy caches without this key use the global fallback.
  final Object? classes = data.containsKey('pomodoroClasses')
      ? data['pomodoroClasses']
      : (data['blockPomodoroDuringIntervals'] == true ? data['classes'] : null);
  if (classes is! List) return false;
  return classes.any((Object? item) {
    if (item is! Map) return false;
    final Object? start = item['startAtMs'];
    final Object? end = item['endAtMs'];
    return start is int &&
        end is int &&
        end > start &&
        nowMs >= start &&
        nowMs < end;
  });
}

bool breakLockExemptionCovers(Map<String, Object?> data, int nowMs) {
  // The new per-course list is authoritative, including when explicitly
  // empty. Only older providers fall back to the legacy global class window.
  final Object? classes = data.containsKey('breakLockExemptionClasses')
      ? data['breakLockExemptionClasses']
      : null;
  if (!data.containsKey('breakLockExemptionClasses')) {
    return classPreparationCovers(data, nowMs);
  }
  if (classes is! List) return false;
  return classes.any((Object? item) {
    if (item is! Map) return false;
    final Object? start = item['startAtMs'];
    final Object? end = item['endAtMs'];
    return start is int &&
        end is int &&
        end > start &&
        nowMs >= start &&
        nowMs < end;
  });
}

/// Local cache of resolved timetable intervals. Schedule data is sourced from
/// the existing calendar account and is never added to the Pomodoro sync wire.
class ClassLockPreparationService {
  static const String key = 'class_lock_preparation_json';
  static Timer? _boundaryTimer;
  static int _timerGeneration = 0;
  static Future<void> Function()? onBoundary;

  static Future<Map<String, Object?>> read() async {
    final String? raw = await SettingsService.instance.getString(key);
    try {
      final Object? data = raw == null ? null : jsonDecode(raw);
      if (data is Map) return data.cast<String, Object?>();
    } catch (_) {
      // Invalid cache behaves as an empty schedule and is replaced on refresh.
    }
    return <String, Object?>{
      'updatedAt': 0,
      'scheduleUpdatedAt': 0,
      'enabled': true,
      'minutesBefore': 0,
      'blockPomodoroDuringIntervals': false,
      'classes': <Object?>[],
    };
  }

  static Future<bool> isSuspendedNow() async => classPreparationCovers(
    await read(),
    DateTime.now().millisecondsSinceEpoch,
  );

  static Future<bool> shouldExemptBreakLockNow({
    bool forcedScheduledLock = false,
    bool forcedWakeLock = false,
  }) async {
    final Map<String, Object?> data = await read();
    final bool hasExplicitIntervals = data.containsKey(
      'breakLockExemptionClasses',
    );
    final bool active = breakLockExemptionCovers(
      data,
      DateTime.now().millisecondsSinceEpoch,
    );
    return shouldApplyExplicitClassBreakLockExemption(
      hasExplicitIntervals: hasExplicitIntervals,
      intervalActive: active,
      forcedScheduledLock: forcedScheduledLock,
      forcedWakeLock: forcedWakeLock,
    );
  }

  static Future<bool> shouldBlockPomodoroNow() async =>
      classIntervalBlocksPomodoro(
        await read(),
        DateTime.now().millisecondsSinceEpoch,
      );

  static Future<void> initialize({
    required Future<void> Function() onBoundary,
  }) async {
    ClassLockPreparationService.onBoundary = onBoundary;
    await _scheduleNextBoundary(await read());
  }

  static int? nextClassPreparationBoundaryMs(
    Object? classes,
    int nowMs, {
    int minutesBefore = 1,
    bool enabled = true,
  }) {
    if (!enabled || classes is! List) return null;
    int? nextMs;
    for (final Object? item in classes) {
      if (item is! Map) continue;
      final Object? start = item['startAtMs'];
      final Object? end = item['endAtMs'];
      if (start is! int || end is! int || end <= start) continue;
      for (final int boundary in <int>[
        start - Duration(minutes: minutesBefore).inMilliseconds,
        start,
        end,
      ]) {
        if (boundary > nowMs && (nextMs == null || boundary < nextMs)) {
          nextMs = boundary;
        }
      }
    }
    return nextMs;
  }

  static Future<void> _scheduleNextBoundary(Map<String, Object?> data) async {
    _boundaryTimer?.cancel();
    final int generation = ++_timerGeneration;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final int? nextMs = nextClassPreparationBoundaryMs(
      data['classes'],
      nowMs,
      minutesBefore: classPreparationMinutesBefore(data),
      enabled: data['enabled'] != false,
    );
    final int? explicitBreakBoundary = nextClassPreparationBoundaryMs(
      data['breakLockExemptionClasses'],
      nowMs,
      minutesBefore: 0,
    );
    final int? nextBoundary = nextMs == null
        ? explicitBreakBoundary
        : explicitBreakBoundary == null
        ? nextMs
        : (nextMs < explicitBreakBoundary ? nextMs : explicitBreakBoundary);
    if (nextBoundary == null) return;
    _boundaryTimer = Timer(
      Duration(milliseconds: nextBoundary - nowMs),
      () async {
        if (generation != _timerGeneration) return;
        await ClassLockPreparationService.onBoundary?.call();
        if (generation == _timerGeneration) {
          await _scheduleNextBoundary(await read());
        }
      },
    );
  }

  static List<Map<String, Object?>> validateClasses(Object? raw) {
    if (raw is! List || raw.length > 1000) {
      throw ArgumentError('classes must be a list of at most 1000 intervals');
    }
    return raw.map((Object? item) {
      if (item is! Map ||
          item['startAtMs'] is! int ||
          item['endAtMs'] is! int ||
          (item['endAtMs'] as int) <= (item['startAtMs'] as int)) {
        throw ArgumentError(
          'class intervals need increasing epoch milliseconds',
        );
      }
      return <String, Object?>{
        'startAtMs': item['startAtMs'],
        'endAtMs': item['endAtMs'],
      };
    }).toList();
  }

  static Future<void> replaceClasses(
    Object? classes, {
    bool? blockPomodoroDuringIntervals,
    Object? pomodoroClasses,
    bool hasPomodoroClasses = false,
    Object? breakLockExemptionClasses,
    bool hasBreakLockExemptionClasses = false,
  }) async {
    final List<Map<String, Object?>> valid = validateClasses(classes);
    final Map<String, Object?> data = await read();
    data
      ..['classes'] = valid
      ..['scheduleUpdatedAt'] = DateTime.now().millisecondsSinceEpoch;
    if (hasPomodoroClasses) {
      data['pomodoroClasses'] = validateClasses(pomodoroClasses);
    }
    if (hasBreakLockExemptionClasses) {
      data['breakLockExemptionClasses'] = validateClasses(
        breakLockExemptionClasses,
      );
    }
    if (blockPomodoroDuringIntervals != null) {
      data['blockPomodoroDuringIntervals'] = blockPomodoroDuringIntervals;
    }
    await SettingsService.instance.setString(key, jsonEncode(data));
    await _scheduleNextBoundary(data);
    await onBoundary?.call();
  }
}
