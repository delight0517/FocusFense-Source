/// One recurring weekly "don't lock the computer during a break" time
/// window — the exclusion-schedule counterpart to [LockScreenService]'s
/// existing single lock-window (`kBreakLockScheduleEnabled`): breaks still
/// run normally (timer, sound, overlay), only the OS `LockWorkStation` call
/// is suppressed while a slot is active.
///
/// Same shape as 6VPN_Image_Blocker's schedule editor `_Slot` (day
/// 0=Mon..6=Sun, startMinute/endMinute in 0..1440), reused per user request
/// so the two apps' schedule concepts stay directly comparable.
class NoLockSlot {
  const NoLockSlot({
    required this.id,
    required this.day,
    required this.startMinute,
    required this.endMinute,
  });

  final String id;
  final int day; // 0=Mon..6=Sun
  final int startMinute; // 0..1440
  final int endMinute; // 0..1440 (1440 = end of day; end < start means overnight)

  Map<String, Object?> toJson() =>
      <String, Object?>{'id': id, 'day': day, 'startMinute': startMinute, 'endMinute': endMinute};

  /// Parses a slot coming from an untrusted source (Mac/iPhone sync, disk).
  /// Range-validates day/start/end and rejects zero-length windows — mirrors
  /// a real incident on the Mac side of this same sync system (2026-07-28):
  /// its schedule-window field had no range/length validation, so a
  /// corrupted `00:00~00:00` (or an out-of-range) window could be stored and
  /// applied verbatim. Type-checking alone (as this method did before) isn't
  /// validation — a same-typed but out-of-range int passes right through.
  static NoLockSlot? fromJson(Object? v) {
    if (v is! Map) return null;
    final Object? id = v['id'];
    final Object? day = v['day'];
    final Object? start = v['startMinute'];
    final Object? end = v['endMinute'];
    if (id is! String || id.isEmpty) return null;
    if (day is! int || day < 0 || day > 6) return null;
    if (start is! int || start < 0 || start > 1440) return null;
    if (end is! int || end < 0 || end > 1440) return null;
    if (start == end) return null; // zero-length window — see incident note above
    return NoLockSlot(id: id, day: day, startMinute: start, endMinute: end);
  }
}
