import 'dart:math' as math;

/// Slows compare-and-swap retries while another Pomodoro client is advancing
/// the shared revision. HTTP 409 is a successful response, so transport
/// backoff alone does not prevent competing clients from retrying in a loop.
class RevisionConflictBackoff {
  int _consecutiveConflicts = 0;
  DateTime? _retryAfter;

  int get consecutiveConflicts => _consecutiveConflicts;

  Duration recordConflict({DateTime? now, int jitterMilliseconds = 0}) {
    _consecutiveConflicts++;
    final int exponent = (_consecutiveConflicts - 1).clamp(0, 4).toInt();
    // A 2s first retry still lets both paired clients collide repeatedly
    // while the winning device is publishing timer ticks. Start at 10s so
    // the winner can advance and the loser can pull a stable revision first.
    final int exponentialSeconds = 10 << exponent;
    final int seconds = exponentialSeconds > 120 ? 120 : exponentialSeconds;
    // Devices commonly receive the same shared revision at nearly the same
    // time. Small bounded jitter prevents them from colliding again in lockstep.
    final int jitterLimitMs = math.min(
      seconds * 1000 ~/ 5,
      (120 - seconds) * 1000,
    );
    final int jitterMs = jitterMilliseconds.clamp(0, jitterLimitMs).toInt();
    final Duration delay = Duration(milliseconds: seconds * 1000 + jitterMs);
    _retryAfter = (now ?? DateTime.now()).add(delay);
    return delay;
  }

  Duration remaining({DateTime? now}) {
    final DateTime? retryAfter = _retryAfter;
    if (retryAfter == null) return Duration.zero;
    final Duration delay = retryAfter.difference(now ?? DateTime.now());
    return delay.isNegative ? Duration.zero : delay;
  }

  void reset() {
    _consecutiveConflicts = 0;
    _retryAfter = null;
  }
}
