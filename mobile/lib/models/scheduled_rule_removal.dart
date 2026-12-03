enum ScheduledRuleKind { domain, keyword }

/// A persisted request to remove one rule or replace a keyword after a delay.
final class ScheduledRuleRemoval {
  const ScheduledRuleRemoval({
    required this.ruleKind,
    required this.ruleId,
    required this.label,
    required this.dueAt,
    this.replacementPattern,
    this.scheduleId,
    this.presetId,
  });

  final ScheduledRuleKind ruleKind;
  final String ruleId;
  final String label;
  final DateTime dueAt;

  /// When set, the old keyword stays active until [dueAt], then its pattern is
  /// replaced in-place while preserving its schedule and preset association.
  final String? replacementPattern;
  final String? scheduleId;
  final String? presetId;

  bool get isReplacement => replacementPattern != null;

  String get key => '${ruleKind.name}:$ruleId';

  Map<String, Object?> toJson() => <String, Object?>{
    'ruleKind': ruleKind.name,
    'ruleId': ruleId,
    'label': label,
    'dueAt': dueAt.millisecondsSinceEpoch,
    'replacementPattern': replacementPattern,
    'scheduleId': scheduleId,
    'presetId': presetId,
  };

  static ScheduledRuleRemoval? fromJson(Map<String, Object?> json) {
    final ScheduledRuleKind? kind = switch (json['ruleKind']) {
      'domain' => ScheduledRuleKind.domain,
      'keyword' => ScheduledRuleKind.keyword,
      _ => null,
    };
    final String id = '${json['ruleId'] ?? ''}';
    final int? dueAt = (json['dueAt'] as num?)?.toInt();
    final String? replacementPattern = json['replacementPattern'] is String
        ? (json['replacementPattern'] as String).trim()
        : null;
    final String? scheduleId = json['scheduleId'] is String
        ? json['scheduleId'] as String
        : null;
    final String? presetId = json['presetId'] is String
        ? json['presetId'] as String
        : null;
    if (kind == null || id.isEmpty || dueAt == null) return null;
    if (replacementPattern != null &&
        (replacementPattern.isEmpty ||
            kind != ScheduledRuleKind.keyword ||
            scheduleId == null ||
            scheduleId.trim().isEmpty)) {
      return null;
    }
    return ScheduledRuleRemoval(
      ruleKind: kind,
      ruleId: id,
      label: '${json['label'] ?? ''}',
      dueAt: DateTime.fromMillisecondsSinceEpoch(dueAt),
      replacementPattern: replacementPattern,
      scheduleId: scheduleId,
      presetId: presetId,
    );
  }
}
