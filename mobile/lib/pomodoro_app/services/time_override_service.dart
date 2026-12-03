import 'dart:convert';

import 'app_logger.dart';
import 'settings_service.dart';

/// "Mac의 시간대별 기본 타이머" — mirrors Mac's `settings.timeOverrides`
/// (`main/main.js`'s `findActiveTimeOverride`/`resolveFocusMin`/
/// `resolveBreakMin`) so a slot set up on Mac (e.g. "새벽 2시~10시엔 10분
/// 집중/5분 휴식") also takes effect on Windows.
///
/// Windows has NO editor for these slots (Mac's request explicitly said the
/// UI is optional, backend parity is what matters) — this service only
/// reads/stores/applies whatever Mac last pushed. [SettingsService.kMacTimeOverridesJson]
/// holds the raw JSON verbatim; [MacSyncService.buildSnapshot] echoes it
/// back byte-for-byte, and [applyIncoming] only overwrites it when the
/// remote's `updatedAt` is strictly newer — the same "store what you
/// received, echo it back as-is, never invent a value" pattern used for
/// `noLockSchedule`/`durationOverrideRules` sync elsewhere in this file, to
/// avoid repeating the lockMode schema-mismatch incident (2026-07-31) where
/// a naive echo silently erased Mac's own data.
class TimeOverrideService {
  TimeOverrideService._();
  static final TimeOverrideService instance = TimeOverrideService._();

  final SettingsService _settings = SettingsService.instance;

  /// Applies an incoming `settings.timeOverrides` blob from a remote
  /// snapshot — no-op if missing, malformed, or not newer than what's
  /// already stored (per its own `updatedAt`, epoch ms).
  Future<void> applyIncoming(Map<String, Object?>? timeOverrides) async {
    if (timeOverrides == null) return;
    final int remoteUpdatedAt = (timeOverrides['updatedAt'] as num?)?.toInt() ?? 0;
    if (remoteUpdatedAt <= 0) return;
    final Object? rawSlots = timeOverrides['slots'];
    if (rawSlots is! List) return;

    final Map<String, Object?> current = await _readRaw();
    final int localUpdatedAt = (current['updatedAt'] as num?)?.toInt() ?? 0;
    if (remoteUpdatedAt <= localUpdatedAt) return;

    await _settings.setString(SettingsService.kMacTimeOverridesJson, jsonEncode(timeOverrides));
    AppLogger.instance.info(
      'time_override: applied ${rawSlots.length} slot(s) from Mac (updatedAt=$remoteUpdatedAt, was $localUpdatedAt)',
    );
  }

  /// Returns the raw `{updatedAt, slots}` blob for echoing back in the
  /// outgoing snapshot — `{updatedAt: 0, slots: []}` if never received.
  Future<Map<String, Object?>> rawForSnapshot() => _readRaw();

  Future<Map<String, Object?>> _readRaw() async {
    final String? raw = await _settings.getString(SettingsService.kMacTimeOverridesJson, null);
    if (raw == null) return <String, Object?>{'updatedAt': 0, 'slots': <Object?>[]};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) return decoded;
    } catch (_) {}
    return <String, Object?>{'updatedAt': 0, 'slots': <Object?>[]};
  }

  /// Direct port of Mac's `isWithinTimeSlot`/`findActiveTimeOverride`.
  Map<String, Object?>? _activeSlotAt(List<Object?> slots, DateTime at) {
    final int minuteOfDay = at.hour * 60 + at.minute;
    for (final Object? raw in slots) {
      if (raw is! Map) continue;
      if (raw['enabled'] != true) continue;
      final int startHour = (raw['startHour'] as num?)?.toInt() ?? 0;
      final int startMinute = (raw['startMinute'] as num?)?.toInt() ?? 0;
      final int endHour = (raw['endHour'] as num?)?.toInt() ?? 0;
      final int endMinute = (raw['endMinute'] as num?)?.toInt() ?? 0;
      final int start = startHour.clamp(0, 23) * 60 + startMinute.clamp(0, 59);
      final int end = endHour.clamp(0, 23) * 60 + endMinute.clamp(0, 59);
      if (start == end) continue; // zero-length window — ignore, same as Mac
      final bool within =
          start < end ? (minuteOfDay >= start && minuteOfDay < end) : (minuteOfDay >= start || minuteOfDay < end);
      if (within) return raw.cast<String, Object?>();
    }
    return null;
  }

  /// `resolveFocusMin` port — seconds, or null if no active Mac slot right now.
  Future<int?> activeFocusOverrideSec([DateTime? at]) async {
    final Map<String, Object?> raw = await _readRaw();
    final Object? rawSlots = raw['slots'];
    if (rawSlots is! List) return null;
    final Map<String, Object?>? slot = _activeSlotAt(rawSlots, at ?? DateTime.now());
    final int? focusMin = (slot?['focusMin'] as num?)?.toInt();
    if (focusMin == null || focusMin < 1) return null;
    return focusMin.clamp(1, 180) * 60;
  }

  /// `resolveBreakMin` port — seconds, or null if no active Mac slot right now.
  Future<int?> activeBreakOverrideSec([DateTime? at]) async {
    final Map<String, Object?> raw = await _readRaw();
    final Object? rawSlots = raw['slots'];
    if (rawSlots is! List) return null;
    final Map<String, Object?>? slot = _activeSlotAt(rawSlots, at ?? DateTime.now());
    final int? breakMin = (slot?['breakMin'] as num?)?.toInt();
    if (breakMin == null || breakMin < 1) return null;
    return breakMin.clamp(1, 15) * 60; // 15 = Mac's cap (lowered 60->15 2026-08-03), see kMacTimeOverridesJson doc
  }
}
