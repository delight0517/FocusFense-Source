import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_logger.dart';

/// Returns the generation time of a snapshot when it is explicitly present.
/// Timer `updatedAt` is a logical-transition timestamp and can remain equal to
/// `startsAt` for a long-running session, so it must not stand in for snapshot
/// freshness or device-clock health.
int? generatedAtForTimeHealth(Map<String, Object?> snapshot) {
  final Object? value = snapshot['generatedAt'];
  if (value is! num || value <= 0) return null;
  return value.toInt();
}

/// Result of comparing one incoming remote snapshot's clock/timezone info
/// against this device's own — see [TimeSyncHealthService].
class TimeSyncHealth {
  const TimeSyncHealth({
    required this.checkedAt,
    required this.source,
    required this.deltaMs,
    required this.localTzOffsetMinutes,
    this.remoteTzOffsetMinutes,
    this.remoteLocalTimeLabel,
  });

  final DateTime checkedAt;
  final String source; // 'pull' | 'stream' | 'icloud'
  /// local_now - remote.generatedAt, in ms. Large regardless of sign means
  /// something is off — network/polling lag alone should stay under a few
  /// seconds to low tens of seconds ON THE FAST CHANNELS. `icloud` is a
  /// file-polling channel with its own backoff (see [IcloudSyncService] —
  /// up to several minutes between writes when both devices are idle), so
  /// it needs a much looser threshold — see [_warnThresholdMsFor].
  final int deltaMs;
  final int localTzOffsetMinutes;
  final int? remoteTzOffsetMinutes;
  final String? remoteLocalTimeLabel;

  // @incident 2026-08-03 ("맥이랑 시간이 10초 정도 밀려있다"): a single 3-minute
  // threshold for every channel was BOTH too loose (couldn't catch the ~10s
  // drift the user actually cares about on the fast Wi-Fi channels) AND too
  // tight (iCloud's normal idle-backoff polling gap regularly exceeds 3
  // minutes with nothing actually wrong, producing a repeating false-alarm
  // sawtooth in the log — confirmed live: "시계 차이 큼" growing 3.1min →
  // 7.2min then "resolved" every cycle, purely from polling cadence, not a
  // real clock/timezone problem). Split per-channel so each threshold
  // actually means "this channel's normal lag has been exceeded."
  static const int _kDeltaWarnMsFast = 10 * 1000; // pull/stream: near-realtime
  static const int _kDeltaWarnMsIcloud = 8 * 60 * 1000; // file-poll + cloud propagation + idle backoff

  int get _warnThresholdMs => source == 'icloud' ? _kDeltaWarnMsIcloud : _kDeltaWarnMsFast;

  /// True when the remote device reports a different UTC offset than us —
  /// the direct, unambiguous signal (not a guess from delta size) that one
  /// device's timezone is misconfigured. Null (not false) when the remote
  /// snapshot predates this field being added, so callers can distinguish
  /// "checked, no mismatch" from "couldn't check".
  bool? get tzOffsetMismatch =>
      remoteTzOffsetMinutes == null ? null : remoteTzOffsetMinutes != localTzOffsetMinutes;

  /// True when the gap is bigger than this channel's own plausible lag —
  /// see [_warnThresholdMs] for why this isn't one constant across channels.
  bool get suspiciouslyLarge => deltaMs.abs() > _warnThresholdMs;

  bool get isHealthy => tzOffsetMismatch != true && !suspiciouslyLarge;

  String get summary {
    if (isHealthy) return '정상 (지연 ${(deltaMs / 1000).round()}초)';
    final List<String> reasons = <String>[];
    if (tzOffsetMismatch == true) {
      final String local = _fmtOffset(localTzOffsetMinutes);
      final String remote = _fmtOffset(remoteTzOffsetMinutes!);
      reasons.add('시간대 불일치 (이 기기 $local, 상대 기기 $remote)');
    }
    if (suspiciouslyLarge && tzOffsetMismatch != true) {
      final double absSec = deltaMs.abs() / 1000;
      final String magnitude = absSec < 120 ? '${absSec.toStringAsFixed(1)}초' : '${(absSec / 60).toStringAsFixed(1)}분';
      reasons.add('시계 차이 큼 ($magnitude, $source 채널)');
    }
    final String remoteLabel = remoteLocalTimeLabel != null ? ', 상대 기기 시각=$remoteLocalTimeLabel' : '';
    return '⚠ ${reasons.join(', ')}$remoteLabel';
  }

  static String _fmtOffset(int minutes) {
    final String sign = minutes >= 0 ? '+' : '-';
    final int abs = minutes.abs();
    return 'UTC$sign${(abs ~/ 60).toString().padLeft(2, '0')}:${(abs % 60).toString().padLeft(2, '0')}';
  }
}

/// Checks every incoming remote sync snapshot (Wi-Fi pull/stream, iCloud
/// file channel) for a clock/timezone mismatch and keeps the latest result
/// for the Diagnostics tab to display — see MAC_SYNC_HANDOFF.md §17-5/§18.
///
/// Before this existed, diagnosing "타이머 시간이 안 맞아" meant manually
/// decoding epoch millis out of `sync_delay:` log lines by hand (see the
/// 2026-07-29 incident this fixes) — every future case now surfaces
/// automatically, and because [MacSyncService.buildSnapshot] sends
/// `tzOffsetMinutes`/`localTimeLabel` on every push, once Mac sends the
/// same two fields back this becomes a real two-way health check, not just
/// something only Windows can diagnose.
class TimeSyncHealthService extends StateNotifier<TimeSyncHealth?> {
  TimeSyncHealthService() : super(null);

  void recordCheck({
    required String source,
    required int remoteGeneratedAtMs,
    int? remoteTzOffsetMinutes,
    String? remoteLocalTimeLabel,
  }) {
    final DateTime now = DateTime.now();
    final int deltaMs = now.millisecondsSinceEpoch - remoteGeneratedAtMs;
    final TimeSyncHealth result = TimeSyncHealth(
      checkedAt: now,
      source: source,
      deltaMs: deltaMs,
      localTzOffsetMinutes: now.timeZoneOffset.inMinutes,
      remoteTzOffsetMinutes: remoteTzOffsetMinutes,
      remoteLocalTimeLabel: remoteLocalTimeLabel,
    );
    final bool wasHealthy = state?.isHealthy ?? true;
    state = result;
    // Edge-triggered by default (log once when it goes bad, not on every
    // single poll) — EXCEPT the fast channels while already unhealthy,
    // where we log every check anyway. Rationale (user request, "민감하게
    // 캐치해줄래" — catch it more sensitively): a single-digit-second drift
    // on pull/stream is exactly the class of thing that's easy to dismiss
    // as noise from one log line, but a run of consecutive checks showing
    // it holding steady (not just a one-off blip) is the real signal.
    if (!result.isHealthy && (wasHealthy || source != 'icloud')) {
      AppLogger.instance.warn('time_sync_health: mismatch via $source — ${result.summary}');
    } else if (result.isHealthy && !wasHealthy) {
      AppLogger.instance.info('time_sync_health: mismatch resolved via $source (delta ${(deltaMs / 1000).toStringAsFixed(1)}s)');
    }
  }
}

final StateNotifierProvider<TimeSyncHealthService, TimeSyncHealth?> timeSyncHealthProvider =
    StateNotifierProvider<TimeSyncHealthService, TimeSyncHealth?>((Ref ref) => TimeSyncHealthService());
