const int kLockedKeyReturn = 0x0D;
const int kLockedKeyEscape = 0x1B;

/// A strict lock is healthy only when both the keyboard and mouse hooks are
/// present. A partial hook pair must be torn down and installed again.
bool areKeyboardLockHooksComplete({
  required int keyboardHookHandle,
  required int mouseHookHandle,
}) => keyboardHookHandle != 0 && mouseHookHandle != 0;

/// The UI may claim that a strict lock is enforced only when policy requires
/// it and both native hooks were actually installed. A running break by itself
/// is not evidence that Windows input is being intercepted.
bool shouldReportStrictLockEnforced({
  required bool lockRequired,
  required bool hooksInstalled,
}) => lockRequired && hooksInstalled;

/// Returns true only for the two physical-key actions allowed during lock.
bool shouldPassLockedKeyboardKey(int virtualKey) =>
    virtualKey == kLockedKeyReturn || virtualKey == kLockedKeyEscape;
