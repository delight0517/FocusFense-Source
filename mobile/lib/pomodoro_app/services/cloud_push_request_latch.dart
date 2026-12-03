/// Coalesces push requests that arrive while a cloud snapshot is in flight.
///
/// A caller must rebuild the snapshot after consuming the pending request so
/// the follow-up contains the latest local timer state, not a stale body.
class CloudPushRequestLatch {
  bool _pending = false;
  bool _force = false;

  void request({required bool force}) {
    _pending = true;
    _force = _force || force;
  }

  /// Returns whether the pending push must bypass the semantic dirty check.
  /// Returns null when no request is waiting.
  bool? take() {
    if (!_pending) return null;
    final bool force = _force;
    _pending = false;
    _force = false;
    return force;
  }
}
