import 'dart:convert';
import 'package:uuid/uuid.dart';
import 'class_lock_preparation_service.dart';

import '../models/lock_exception_intent.dart';
import '../models/scheduled_break_rule.dart';
import 'app_logger.dart';
import 'lock_exception_parser.dart';
import 'settings_service.dart';

/// Chat/API-driven exceptions to the "휴식 시간에 컴퓨터 잠그기" schedule —
/// "오늘 오후 2시부터 4시까지 수업 있어서 잠그지마" style commands.
///
/// This is the scoped-down analog of 6VPN's chat-schedule system (see
/// `chat_schedule_apply_service.dart` there): same idea — a short natural-
/// language command becomes a concrete, time-bounded rule, and every
/// command is logged for later debugging — but without any of 6VPN's
/// domain/keyword/app/category/budget machinery, since a lock exception
/// only ever means one thing: "don't lock during this window."
class LockExceptionService {
  LockExceptionService._();
  static final LockExceptionService instance = LockExceptionService._();

  final SettingsService _settings = SettingsService.instance;
  static const Uuid _uuid = Uuid();

  /// Parses [message], and if recognized, stores it as a new exception.
  /// [source] is just for the audit log ("chat" from the settings UI,
  /// "api" from LockExceptionApiServer).
  Future<LockExceptionIntent?> applyFromMessage(
    String message, {
    String source = 'chat',
    LockExceptionScope scope = LockExceptionScope.allDevices,
  }) async {
    final LockExceptionIntent? parsed = LockExceptionParser.parse(message);
    if (parsed == null) {
      AppLogger.instance.warn(
        'lock_exception: could not parse "$message" (source=$source)',
      );
      return null;
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    final LockExceptionIntent intent = LockExceptionIntent(
      startAtMs: parsed.startAtMs,
      endAtMs: parsed.endAtMs,
      reasonLabel: parsed.reasonLabel,
      confidence: parsed.confidence,
      id: _uuid.v4(),
      scope: scope,
      updatedAtMs: now,
    );
    final List<LockExceptionIntent> all = await _loadAll();
    _pruneExpired(all);
    all.add(intent);
    await _saveAll(all);
    AppLogger.instance.info(
      'lock_exception: added "${intent.reasonLabel}" '
      '${DateTime.fromMillisecondsSinceEpoch(intent.startAtMs)} -> '
      '${DateTime.fromMillisecondsSinceEpoch(intent.endAtMs)} '
      '(source=$source, scope=${scope.name}, message="$message")',
    );
    return intent;
  }

  /// Creates a narrow all-device exception for the built-in overnight rule.
  /// The caller must publish and verify it through the authenticated account
  /// snapshot server before reporting success to an agent.
  Future<LockExceptionIntent> applyNightShiftSkip({
    required int durationMinutes,
    String reasonLabel = 'ChatGPT night-shift exception',
  }) async {
    if (durationMinutes < 1 || durationMinutes > 12 * 60) {
      throw ArgumentError.value(
        durationMinutes,
        'durationMinutes',
        'must be between 1 and 720',
      );
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String requestedReason = reasonLabel.trim();
    final String safeReason = requestedReason.isEmpty
        ? 'ChatGPT night-shift exception'
        : requestedReason.length > 120
        ? requestedReason.substring(0, 120)
        : requestedReason;
    final List<LockExceptionIntent> all = await _loadAll();
    _pruneExpired(all);
    final LockExceptionIntent intent = LockExceptionIntent(
      startAtMs: now,
      endAtMs: now + Duration(minutes: durationMinutes).inMilliseconds,
      reasonLabel: safeReason,
      confidence: 1,
      id: _uuid.v4(),
      scope: LockExceptionScope.allDevices,
      updatedAtMs: now,
      targetRuleId: ScheduledBreakRule.kNightlySafeModeRuleId,
    );
    all.add(intent);
    await _saveAll(all);
    AppLogger.instance.info(
      'lock_exception: created scoped night-shift exception '
      '(rule=${intent.targetRuleId}, until=${DateTime.fromMillisecondsSinceEpoch(intent.endAtMs)})',
    );
    return intent;
  }

  /// Whether ANY stored exception covers right now — checked by
  /// [LockScreenService] before actually locking the workstation.
  Future<bool> isSuspendedNow({DateTime? now, String? ruleId}) async {
    if (await ClassLockPreparationService.isSuspendedNow()) return true;
    final List<LockExceptionIntent> all = await _loadAll();
    final int nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final bool suspended = all.any((LockExceptionIntent e) {
      if (!e.coversAt(nowMs)) return false;
      final String? target = e.targetRuleId;
      return target == null || (ruleId != null && target == ruleId);
    });
    if (suspended) {
      AppLogger.instance.info(
        'lock_exception: an active exception is suppressing the lock right now',
      );
    }
    return suspended;
  }

  /// Active + upcoming (not-yet-expired) exceptions, soonest first — for
  /// the settings UI list.
  Future<List<LockExceptionIntent>> activeAndUpcoming() async {
    final List<LockExceptionIntent> all = await _loadAll();
    _pruneExpired(all);
    all.sort(
      (LockExceptionIntent a, LockExceptionIntent b) =>
          a.startAtMs.compareTo(b.startAtMs),
    );
    await _saveAll(all); // persist pruning and retain active tombstones
    return all
        .where((LockExceptionIntent e) => e.cancelledAtMs == null)
        .toList();
  }

  /// The cross-device wire contract contains only explicitly shared entries.
  /// Device-only test releases are never published.
  Future<List<Map<String, Object?>>> sharedForSnapshot({int? nowMs}) async {
    final List<LockExceptionIntent> all = await _loadAll();
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _pruneExpired(all);
    return all
        .where(
          (LockExceptionIntent e) =>
              e.scope == LockExceptionScope.allDevices &&
              e.id.isNotEmpty &&
              e.endAtMs > now,
        )
        .map((LockExceptionIntent e) => e.toJson())
        .toList(growable: false);
  }

  /// Merge by stable ID and revision. This is independent of general settings
  /// sync because the originating action explicitly selected all devices.
  Future<bool> mergeRemoteShared(Object? raw, {int? nowMs}) async {
    if (raw is! List) return false;
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final List<LockExceptionIntent> local = await _loadAll();
    _pruneExpired(local);
    final Map<String, LockExceptionIntent> shared =
        <String, LockExceptionIntent>{
          for (final LockExceptionIntent item in local)
            if (item.scope == LockExceptionScope.allDevices &&
                item.id.isNotEmpty)
              item.id: item,
        };
    bool changed = false;
    for (final Object? item in raw) {
      final LockExceptionIntent? incoming = LockExceptionIntent.fromJson(item);
      if (incoming == null ||
          incoming.scope != LockExceptionScope.allDevices ||
          incoming.id.isEmpty ||
          incoming.endAtMs <= now ||
          incoming.updatedAtMs <= 0) {
        continue;
      }
      final LockExceptionIntent? previous = shared[incoming.id];
      if (previous == null || incoming.updatedAtMs > previous.updatedAtMs) {
        shared[incoming.id] = incoming;
        changed = true;
      }
    }
    if (changed) {
      await _saveAll(<LockExceptionIntent>[
        ...local.where(
          (LockExceptionIntent e) =>
              e.scope != LockExceptionScope.allDevices || e.id.isEmpty,
        ),
        ...shared.values,
      ]);
    }
    return changed;
  }

  Future<int> sharedUnlockUntil({int? nowMs}) async {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final List<LockExceptionIntent> all = await _loadAll();
    return all
        .where(
          (LockExceptionIntent e) =>
              e.scope == LockExceptionScope.allDevices && e.coversAt(now),
        )
        .fold<int>(
          0,
          (int latest, LockExceptionIntent e) =>
              e.endAtMs > latest ? e.endAtMs : latest,
        );
  }

  Future<void> cancelAt(int index) async {
    final List<LockExceptionIntent> all = await _loadAll();
    _pruneExpired(all);
    final List<LockExceptionIntent> visible =
        all.where((LockExceptionIntent e) => e.cancelledAtMs == null).toList()
          ..sort(
            (LockExceptionIntent a, LockExceptionIntent b) =>
                a.startAtMs.compareTo(b.startAtMs),
          );
    if (index < 0 || index >= visible.length) return;
    final LockExceptionIntent removed = visible[index];
    all.remove(removed);
    if (removed.scope == LockExceptionScope.allDevices &&
        removed.id.isNotEmpty) {
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int revision = now > removed.updatedAtMs
          ? now
          : removed.updatedAtMs + 1;
      all.add(
        LockExceptionIntent(
          startAtMs: removed.startAtMs,
          endAtMs: removed.endAtMs,
          reasonLabel: removed.reasonLabel,
          confidence: removed.confidence,
          id: removed.id,
          scope: removed.scope,
          updatedAtMs: revision,
          cancelledAtMs: now,
          targetRuleId: removed.targetRuleId,
        ),
      );
    }
    await _saveAll(all);
    AppLogger.instance.info(
      'lock_exception: cancelled "${removed.reasonLabel}"',
    );
  }

  Future<bool> cancelById(String id) async {
    if (id.isEmpty) return false;
    final List<LockExceptionIntent> all = await _loadAll();
    _pruneExpired(all);
    final int index = all.indexWhere(
      (LockExceptionIntent item) => item.id == id && item.cancelledAtMs == null,
    );
    if (index < 0) return false;
    final LockExceptionIntent removed = all.removeAt(index);
    final int now = DateTime.now().millisecondsSinceEpoch;
    all.add(
      LockExceptionIntent(
        startAtMs: removed.startAtMs,
        endAtMs: removed.endAtMs,
        reasonLabel: removed.reasonLabel,
        confidence: removed.confidence,
        id: removed.id,
        scope: removed.scope,
        updatedAtMs: now > removed.updatedAtMs ? now : removed.updatedAtMs + 1,
        cancelledAtMs: now,
        targetRuleId: removed.targetRuleId,
      ),
    );
    await _saveAll(all);
    return true;
  }

  void _pruneExpired(List<LockExceptionIntent> list) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    list.removeWhere((LockExceptionIntent e) => e.endAtMs <= now);
  }

  Future<List<LockExceptionIntent>> _loadAll() async {
    final String? raw = await _settings.getString(
      SettingsService.kLockExceptionsJson,
    );
    if (raw == null || raw.isEmpty) return <LockExceptionIntent>[];
    try {
      final List<Object?> decoded = jsonDecode(raw) as List<Object?>;
      return decoded
          .map(LockExceptionIntent.fromJson)
          .whereType<LockExceptionIntent>()
          .toList();
    } catch (e) {
      AppLogger.instance.warn(
        'lock_exception: failed to decode stored exceptions: $e',
      );
      return <LockExceptionIntent>[];
    }
  }

  Future<void> _saveAll(List<LockExceptionIntent> list) async {
    final String encoded = jsonEncode(
      list.map((LockExceptionIntent e) => e.toJson()).toList(),
    );
    await _settings.setString(SettingsService.kLockExceptionsJson, encoded);
  }
}
