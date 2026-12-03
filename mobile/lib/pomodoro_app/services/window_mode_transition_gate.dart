/// One native window has one ordered effect lane. Obsolete queued modes are
/// discarded; the newest requested mode always runs after an in-flight change.
class WindowModeTransitionGate {
  Future<void> _tail = Future<void>.value();
  Future<void>? _latest;
  String? _desiredMode;
  int _revision = 0;
  int? _runningRevision;
  bool get isCurrentTransition => _runningRevision == _revision;

  Future<void> run(String mode, Future<void> Function() transition) {
    if (_latest != null && _desiredMode == mode) return _latest!;
    final revision = ++_revision;
    _desiredMode = mode;
    final operation = _tail.then((_) async {
      if (revision != _revision) return;
      _runningRevision = revision;
      try {
        await transition();
      } finally {
        _runningRevision = null;
      }
    });
    late final Future<void> tracked;
    tracked = operation.whenComplete(() {
      if (identical(_latest, tracked)) _latest = null;
    });
    _latest = tracked;
    _tail = tracked.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return tracked;
  }
}
