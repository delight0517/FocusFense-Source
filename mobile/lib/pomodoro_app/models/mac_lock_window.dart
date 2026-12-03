/// One of Mac's `lockMode.activeWindows[]` entries — an arbitrary-count,
/// day-agnostic (recurs daily) lock-apply window. The exclusion-schedule
/// counterpart of [NoLockSlot]/[DurationOverrideRule]'s multi-window shape,
/// but for Mac's *lock-apply* concept rather than Windows' single
/// `{enabled,startMinute,endMinute,days[]}` `schedule` field.
///
/// See requests/done/2026-07-31_lockmode-schema-mismatch-fixed-on-mac.md —
/// Mac approved (2026-08-04) a dedicated model for this rather than
/// squeezing arbitrary windows into Windows' single-window `schedule`.
/// Always `source: 'mac'` here — Windows has no local editor for these
/// (only displays them, see [MacLockWindowsReadOnlyList]); a window a
/// Windows user wants still goes through the existing single `schedule`
/// field, which Mac already merges on its own side.
class MacLockWindow {
  const MacLockWindow({required this.startMin, required this.endMin, this.label = ''});

  final int startMin; // 0..1440, minutes since midnight
  final int endMin; // 0..1440 (end < start means overnight)
  final String label;

  static MacLockWindow? fromJson(Object? v) {
    if (v is! Map) return null;
    final Object? start = v['startMin'];
    final Object? end = v['endMin'];
    if (start is! int || start < 0 || start > 1440) return null;
    if (end is! int || end < 0 || end > 1440) return null;
    if (start == end) return null; // zero-length window
    return MacLockWindow(startMin: start, endMin: end, label: (v['label'] as String?)?.trim() ?? '');
  }

  Map<String, Object?> toJson() => <String, Object?>{'startMin': startMin, 'endMin': endMin, 'label': label};

  bool isActiveAt(DateTime now) {
    final int nowMin = now.hour * 60 + now.minute;
    return startMin <= endMin ? (nowMin >= startMin && nowMin < endMin) : (nowMin >= startMin || nowMin < endMin);
  }
}
