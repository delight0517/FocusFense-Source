enum SessionType { focus, breakSession }

extension SessionTypeX on SessionType {
  String get dbValue => this == SessionType.focus ? 'focus' : 'break';

  static SessionType fromDb(String v) =>
      v == 'focus' ? SessionType.focus : SessionType.breakSession;
}

enum SessionStatus { inProgress, completed, interrupted }

extension SessionStatusX on SessionStatus {
  String get dbValue {
    switch (this) {
      case SessionStatus.inProgress:
        return 'in_progress';
      case SessionStatus.completed:
        return 'completed';
      case SessionStatus.interrupted:
        return 'interrupted';
    }
  }

  static SessionStatus fromDb(String v) {
    switch (v) {
      case 'completed':
        return SessionStatus.completed;
      case 'interrupted':
        return SessionStatus.interrupted;
      default:
        return SessionStatus.inProgress;
    }
  }
}

class Session {
  Session({
    required this.id,
    required this.type,
    required this.startedAt,
    this.endedAt,
    required this.plannedDurationSec,
    this.actualDurationSec = 0,
    this.wasSkipped = false,
    this.status = SessionStatus.inProgress,
    this.sixVpnDistractionSec,
    this.tags = const <String>[],
    this.tagWeights = const <String, double>{},
    this.blockReasonLabel,
  });

  final String id;
  final SessionType type;
  final DateTime startedAt;
  final DateTime? endedAt;
  final int plannedDurationSec;
  final int actualDurationSec;
  final bool wasSkipped;
  final SessionStatus status;
  final int? sixVpnDistractionSec;
  final List<String> tags;
  /// Persisted counterpart of [TimerState.blockReasonLabel] (2026-07-28
  /// fix, "대낮에 8시간 블락, 00:00 표기" incident follow-up investigation):
  /// this used to NOT be persisted at all, so a restored break's
  /// blockReasonLabel was always null regardless of whether the original
  /// break was a scheduled/labeled lock or a casual one — meaning
  /// TimerEngine._restoreRunningSessionIfAny's sanitizer (7h ceiling, the
  /// permissive default) and _onTick's per-second self-heal check (which
  /// picks the ceiling from blockReasonLabel, always null on restore ->
  /// 1h ceiling) DISAGREED on a restored break longer than 1h. In
  /// practice this saved us — the stricter check always won and force-
  /// ended anything over 1h within a second — but it means a legitimate
  /// multi-hour scheduled lock (e.g. the nightly 7h 안전모드) could never
  /// actually survive an app restart either. Persisting the label closes
  /// that gap: restore now knows definitively which ceiling applies.
  final String? blockReasonLabel;

  /// Tag name -> percentage (0-100) of this session's time that counts
  /// toward that tag. Multiple tags can share a session (e.g. 50/50 split
  /// between "글쓰기" and "코딩"); entries sum to ~100.
  final Map<String, double> tagWeights;

  Session copyWith({
    DateTime? endedAt,
    int? actualDurationSec,
    bool? wasSkipped,
    SessionStatus? status,
    int? sixVpnDistractionSec,
    List<String>? tags,
    Map<String, double>? tagWeights,
  }) {
    return Session(
      id: id,
      type: type,
      startedAt: startedAt,
      endedAt: endedAt ?? this.endedAt,
      plannedDurationSec: plannedDurationSec,
      actualDurationSec: actualDurationSec ?? this.actualDurationSec,
      wasSkipped: wasSkipped ?? this.wasSkipped,
      status: status ?? this.status,
      sixVpnDistractionSec: sixVpnDistractionSec ?? this.sixVpnDistractionSec,
      tags: tags ?? this.tags,
      tagWeights: tagWeights ?? this.tagWeights,
    );
  }

  Map<String, Object?> toDbMap() => <String, Object?>{
        'id': id,
        'type': type.dbValue,
        'started_at': startedAt.toIso8601String(),
        'ended_at': endedAt?.toIso8601String(),
        'planned_duration_sec': plannedDurationSec,
        'actual_duration_sec': actualDurationSec,
        'was_skipped': wasSkipped ? 1 : 0,
        'status': status.dbValue,
        'six_vpn_distraction_sec': sixVpnDistractionSec,
        'block_reason_label': blockReasonLabel,
      };

  static Session fromDbMap(
    Map<String, Object?> m, {
    List<String> tags = const <String>[],
    Map<String, double> tagWeights = const <String, double>{},
  }) {
    return Session(
      id: m['id'] as String,
      type: SessionTypeX.fromDb(m['type'] as String),
      startedAt: DateTime.parse(m['started_at'] as String),
      endedAt: m['ended_at'] == null ? null : DateTime.parse(m['ended_at'] as String),
      plannedDurationSec: m['planned_duration_sec'] as int,
      actualDurationSec: m['actual_duration_sec'] as int,
      wasSkipped: (m['was_skipped'] as int) == 1,
      status: SessionStatusX.fromDb(m['status'] as String),
      sixVpnDistractionSec: m['six_vpn_distraction_sec'] as int?,
      tags: tags,
      tagWeights: tagWeights,
      blockReasonLabel: m['block_reason_label'] as String?,
    );
  }
}
