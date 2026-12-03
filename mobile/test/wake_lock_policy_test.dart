import 'package:flutter_test/flutter_test.dart';

import '../lib/pomodoro_app/services/wake_lock_policy.dart';

void main() {
  group('canRearmAfterExpiredWakeLock', () {
    final int firstWake = DateTime(2026, 12, 2, 6, 29).millisecondsSinceEpoch;
    final int firstDeadline = DateTime(2026, 12, 2, 8, 29).millisecondsSinceEpoch;
    final int secondWake = DateTime(2026, 12, 2, 9, 7).millisecondsSinceEpoch;

    test('allows a verified morning resume after the prior lock expires', () {
      expect(
        canRearmAfterExpiredWakeLock(
          wakeAtMs: secondWake,
          previousWakeAtMs: firstWake,
          previousDeadlineMs: firstDeadline,
          nowMs: DateTime(2026, 12, 2, 9, 8).millisecondsSinceEpoch,
        ),
        isTrue,
      );
    });

    test('does not rearm before the previous deadline', () {
      expect(
        canRearmAfterExpiredWakeLock(
          wakeAtMs: DateTime(2026, 12, 2, 8, 10).millisecondsSinceEpoch,
          previousWakeAtMs: firstWake,
          previousDeadlineMs: firstDeadline,
          nowMs: DateTime(2026, 12, 2, 8, 15).millisecondsSinceEpoch,
        ),
        isFalse,
      );
    });

    test('does not accept a wake candidate that predates the old deadline', () {
      expect(
        canRearmAfterExpiredWakeLock(
          wakeAtMs: DateTime(2026, 12, 2, 8, 20).millisecondsSinceEpoch,
          previousWakeAtMs: firstWake,
          previousDeadlineMs: firstDeadline,
          nowMs: DateTime(2026, 12, 2, 9, 8).millisecondsSinceEpoch,
        ),
        isFalse,
      );
    });

    test('does not carry the candidate into another local day', () {
      expect(
        canRearmAfterExpiredWakeLock(
          wakeAtMs: secondWake,
          previousWakeAtMs: firstWake,
          previousDeadlineMs: firstDeadline,
          nowMs: DateTime(2026, 12, 3, 9, 8).millisecondsSinceEpoch,
        ),
        isFalse,
      );
    });
  });
}
