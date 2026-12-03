import 'dart:io';
import 'dart:math' as math;

/// Bounded, recoverable cooldown for authenticated Cloud API traffic.
///
/// It holds no credential outside memory and never queues request bodies for
/// replay. A later successful request clears the delay only if it began in the
/// same failure generation.
class CloudRequestBackoff {
  DateTime? _blockedUntil;
  String? _credential;
  int? _credentialEpoch;
  int _failures = 0;
  int _generation = 0;

  int get generation => _generation;

  void useCredential(String? credential, int credentialEpoch) {
    if (credential == _credential && credentialEpoch == _credentialEpoch) {
      return;
    }
    _credential = credential;
    _credentialEpoch = credentialEpoch;
    _blockedUntil = null;
    _failures = 0;
    _generation++;
  }

  Duration remaining({DateTime? now}) {
    final DateTime current = now ?? DateTime.now();
    final DateTime? blockedUntil = _blockedUntil;
    if (blockedUntil == null || !blockedUntil.isAfter(current)) {
      return Duration.zero;
    }
    return blockedUntil.difference(current);
  }

  void failed({String? retryAfter, DateTime? now, int jitterMilliseconds = 0}) {
    final DateTime current = now ?? DateTime.now();
    _failures = _failures < 5 ? _failures + 1 : 5;
    final int baseMilliseconds = math
        .min(60000, 5000 * (1 << (_failures - 1)))
        .toInt();
    final int jitterLimit = baseMilliseconds ~/ 5;
    final int jitter = jitterMilliseconds.clamp(0, jitterLimit).toInt();
    final Duration exponential = Duration(
      milliseconds: math.min(60000, baseMilliseconds + jitter).toInt(),
    );
    final Duration advised = _parseRetryAfter(retryAfter, current);
    final Duration delay = advised > exponential
        ? (advised > const Duration(minutes: 5)
              ? const Duration(minutes: 5)
              : advised)
        : exponential;
    final DateTime proposed = current.add(delay);
    if (_blockedUntil == null || proposed.isAfter(_blockedUntil!)) {
      _blockedUntil = proposed;
    }
    _generation++;
  }

  void succeeded(int requestGeneration) {
    if (requestGeneration != _generation) return;
    _failures = 0;
    _blockedUntil = null;
  }

  static Duration _parseRetryAfter(String? value, DateTime now) {
    final String raw = value?.trim() ?? '';
    if (raw.isEmpty) return Duration.zero;
    final double? seconds = double.tryParse(raw);
    if (seconds != null && seconds.isFinite && seconds > 0) {
      return Duration(
        milliseconds: seconds >= 300 ? 300000 : (seconds * 1000).round(),
      );
    }
    try {
      final DateTime retryAt = HttpDate.parse(raw).toUtc();
      final Duration delay = retryAt.difference(now.toUtc());
      return delay.isNegative ? Duration.zero : delay;
    } on HttpException {
      return Duration.zero;
    }
  }
}
