/// Result of parsing a chat command like "오늘 오후 2시부터 4시까지 잠그지마"
/// (수업/화상통화 등 때문에 특정 시간대는 컴퓨터 잠금을 걸지 말아달라는 요청).
///
/// Deliberately much narrower than 6VPN's `ChatScheduleIntent` — that system
/// parses domain/keyword/app blocking rules with categories, usage budgets,
/// ambiguity resolution, etc. Lock exceptions only ever mean one thing
/// ("don't lock the computer during this time window"), so there's no mode/
/// category/target to disambiguate — just a time window.
final class LockExceptionIntent {
  const LockExceptionIntent({
    required this.startAtMs,
    required this.endAtMs,
    required this.reasonLabel,
    required this.confidence,
    this.id = '',
    this.scope = LockExceptionScope.deviceOnly,
    this.updatedAtMs = 0,
    this.cancelledAtMs,
    this.targetRuleId,
  });

  final int startAtMs;
  final int endAtMs;

  /// Human-readable label for the UI/audit log — either the free-text
  /// reason the user typed ("수업") or a generic fallback.
  final String reasonLabel;

  /// 0.0-1.0 — lower when the parser had to guess (e.g. no explicit date,
  /// assumed "today"). Surfaced in the preview so a low-confidence parse
  /// still gets a chance for the user to double check before it's applied.
  final double confidence;

  /// Explicit scope prevents per-device QA releases from leaking to peers.
  /// Legacy persisted entries default to deviceOnly in [fromJson].
  final LockExceptionScope scope;
  final String id;
  final int updatedAtMs;
  final int? cancelledAtMs;

  /// Optional stable schedule ID that this exception suspends. Null retains
  /// the legacy broad chat/API exception behavior. Night-shift skip commands
  /// always set this to the built-in nightly rule ID.
  final String? targetRuleId;

  bool coversAt(int nowMs) =>
      cancelledAtMs == null && nowMs >= startAtMs && nowMs < endAtMs;

  Duration get duration => Duration(milliseconds: endAtMs - startAtMs);

  Map<String, Object?> toJson() => <String, Object?>{
    'startAtMs': startAtMs,
    'endAtMs': endAtMs,
    'reasonLabel': reasonLabel,
    'confidence': confidence,
    'id': id,
    'scope': scope.name,
    'updatedAtMs': updatedAtMs,
    if (cancelledAtMs != null) 'cancelledAtMs': cancelledAtMs,
    if (targetRuleId != null && targetRuleId!.isNotEmpty)
      'targetRuleId': targetRuleId,
  };

  static LockExceptionIntent? fromJson(Object? value) {
    if (value is! Map) return null;
    final int? start = _intFrom(value['startAtMs']);
    final int? end = _intFrom(value['endAtMs']);
    if (start == null || end == null || end <= start) return null;
    return LockExceptionIntent(
      startAtMs: start,
      endAtMs: end,
      reasonLabel: '${value['reasonLabel'] ?? ''}',
      confidence: (value['confidence'] as num?)?.toDouble() ?? 1.0,
      id: '${value['id'] ?? ''}',
      scope: value['scope'] == LockExceptionScope.allDevices.name
          ? LockExceptionScope.allDevices
          : LockExceptionScope.deviceOnly,
      updatedAtMs: _intFrom(value['updatedAtMs']) ?? 0,
      cancelledAtMs: _intFrom(value['cancelledAtMs']),
      targetRuleId:
          value['targetRuleId'] is String &&
              (value['targetRuleId'] as String).isNotEmpty
          ? value['targetRuleId'] as String
          : null,
    );
  }

  static int? _intFrom(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse('$v');
  }
}

enum LockExceptionScope { deviceOnly, allDevices }
