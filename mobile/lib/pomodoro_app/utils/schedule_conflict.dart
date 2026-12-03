import '../models/no_lock_slot.dart';
import '../models/scheduled_break_rule.dart';

/// Detects overlap between "컴퓨터 사용 금지 시간" rules (always-locks,
/// [ScheduledBreakRule.strictLock] with [ScheduledBreakRule.syncToSixVpn])
/// and "시간대 잠금 예외" slots ([NoLockSlot]) — these two features can
/// legitimately coexist (a computer-block rule always wins, per user
/// decision 2026-08-01: exemptions never silently bypass it), but a
/// SILENT conflict is exactly the kind of thing a user sets up once and
/// then can't explain six weeks later ("왜 이 시간엔 예외가 안 먹히지"). Both
/// editors call [describeConflict] before saving and show its result in a
/// confirmation dialog — see ScheduledBreakEditor/NoLockScheduleEditor.
///
/// All positions are normalized onto a single cyclic week timeline
/// (`day*1440 + minuteOfDay`, 0..10079) so overnight-wrapping ranges (e.g.
/// 23:00-07:00) don't need special-cased day-boundary math — an overnight
/// range is just two segments on that timeline instead of one.
class ScheduleConflict {
  const ScheduleConflict({required this.slot, required this.occurrenceDay, required this.occurrenceStartMinute});
  final NoLockSlot slot;
  final int occurrenceDay; // 0=Mon..6=Sun
  final int occurrenceStartMinute;
}

const int _kWeekMinutes = 7 * 1440;

List<(int, int)> _weekSegments(int day, int startMinute, int endMinute) {
  final int base = day * 1440;
  if (endMinute > startMinute) {
    return <(int, int)>[(base + startMinute, base + endMinute)];
  }
  // Overnight (or endMinute == startMinute, treated as 24h -> still wraps):
  // today's part through midnight, plus tomorrow's part from midnight.
  return <(int, int)>[
    (base + startMinute, base + 1440),
    ((base + 1440) % _kWeekMinutes, (base + 1440) % _kWeekMinutes + endMinute),
  ];
}

bool _segmentsOverlap(List<(int, int)> a, List<(int, int)> b) {
  for (final (int aStart, int aEnd) in a) {
    for (final (int bStart, int bEnd) in b) {
      // Compare on the doubled timeline (0..2*kWeekMinutes) so a segment
      // that wrapped past the week boundary still compares correctly
      // against one that didn't, without a second special case.
      for (final int shift in <int>[0, _kWeekMinutes]) {
        if (aStart < bEnd + shift && bStart + shift < aEnd) return true;
        if (aStart + shift < bEnd && bStart < aEnd + shift) return true;
      }
    }
  }
  return false;
}

/// Every [NoLockSlot] that overlaps at least one occurrence of [rule] —
/// empty list means no conflict. `rule.durationMin` occurrences come from
/// [ScheduledBreakRule.occurrenceStartMinutes]; a computer-block rule with
/// `repeatEveryMin > 0` can have many, so this returns ALL conflicting
/// (slot, occurrence) pairs, not just the first, for a complete warning.
List<ScheduleConflict> findConflicts({
  required ScheduledBreakRule rule,
  required List<NoLockSlot> noLockSlots,
}) {
  final List<ScheduleConflict> out = <ScheduleConflict>[];
  for (final int day in rule.days) {
    for (final int occStart in rule.occurrenceStartMinutes()) {
      final int occEnd = occStart + rule.durationMin;
      final List<(int, int)> ruleSegs =
          occEnd <= 1440 ? <(int, int)>[(day * 1440 + occStart, day * 1440 + occEnd)] : <(int, int)>[
            (day * 1440 + occStart, day * 1440 + 1440),
            (((day + 1) % 7) * 1440, ((day + 1) % 7) * 1440 + (occEnd - 1440)),
          ];
      for (final NoLockSlot slot in noLockSlots) {
        final List<(int, int)> slotSegs = _weekSegments(slot.day, slot.startMinute, slot.endMinute);
        if (_segmentsOverlap(ruleSegs, slotSegs)) {
          out.add(ScheduleConflict(slot: slot, occurrenceDay: day, occurrenceStartMinute: occStart));
        }
      }
    }
  }
  return out;
}

/// Reverse direction — every [ScheduledBreakRule] (computer-block ones
/// only) that overlaps [candidate], a not-yet-saved [NoLockSlot] the user
/// is about to add. Used by NoLockScheduleEditor before saving a new
/// exemption.
List<ScheduledBreakRule> findConflictingBlockRules({
  required NoLockSlot candidate,
  required List<ScheduledBreakRule> rules,
}) {
  final List<ScheduledBreakRule> out = <ScheduledBreakRule>[];
  for (final ScheduledBreakRule rule in rules) {
    if (!rule.strictLock || !rule.enabled) continue;
    final List<ScheduleConflict> hits = findConflicts(
      rule: rule,
      noLockSlots: <NoLockSlot>[candidate],
    );
    if (hits.isNotEmpty) out.add(rule);
  }
  return out;
}
