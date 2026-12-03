/// Mouse actions pass only when their screen point falls inside the last valid
/// timer-window bounds; pointer movement is handled separately. Missing
/// bounds fail closed, including during an AI-work transition.
bool shouldPassLockedMousePoint({
  required int x,
  required int y,
  required int? left,
  required int? top,
  required int? right,
  required int? bottom,
}) {
  if (left == null || top == null || right == null || bottom == null) {
    return false;
  }
  return x >= left && x < right && y >= top && y < bottom;
}

const int kWindowsMouseMoveMessage = 0x0200;

/// Let the pointer move while allowing other mouse input only within the
/// current timer window. The caller applies this to physical and injected
/// events alike.
bool shouldPassLockedMouseMessage({
  required int message,
  required int x,
  required int y,
  required int? left,
  required int? top,
  required int? right,
  required int? bottom,
}) {
  if (message == kWindowsMouseMoveMessage) return true;
  return shouldPassLockedMousePoint(
    x: x,
    y: y,
    left: left,
    top: top,
    right: right,
    bottom: bottom,
  );
}
