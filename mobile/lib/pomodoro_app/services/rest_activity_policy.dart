/// Rest activity exempts this computer's ordinary break lock, including a
/// mirrored timer. It never edits the shared session or its absolute deadline.
bool allowsRestActivityDuringBreak({
  required bool selectedActivity,
  required bool breakRunning,
  required bool remoteMirrored,
  required String? reasonLabel,
  required bool classBlocked,
}) => selectedActivity && breakRunning && reasonLabel == null && !classBlocked;
