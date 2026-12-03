import 'app_logger.dart';

/// Cross-channel push drift detector — mirrors Mac's
/// `checkCrossChannelAgreement()` (`main/main.js`), added per Mac's
/// 2026-08-05 request (`2026-08-05_mac-cross-channel-drift-logging-and-strict-lock-caps.md`).
///
/// This device pushes its own state out over two independent channels —
/// the Wi-Fi API (`MacSyncService.pushOnce`, debounced, fires promptly on
/// every local change) and the shared-folder file channel
/// (`IcloudSyncService._push`, its own poll/debounce cadence, and skipped
/// entirely when the fingerprint hasn't changed). Mac observed a real case
/// where the API channel correctly reported `mode:focus,running:true`
/// while the file channel still held an ~7-minute-old `mode:idle` snapshot
/// — not a permanent break, just a channel falling behind, but exactly the
/// kind of drift a user notices as "동기화 안 됨" before it self-corrects.
///
/// Every push (either channel) calls [recordPush]; if the OTHER channel's
/// most recent push disagrees on mode/running and is still "recent" (would
/// be expected to have caught up by now), this logs
/// `[sync-cross-channel] channels disagree` so a future report can be
/// diffed against Mac's own log instead of starting from scratch.
class SyncChannelDriftLogger {
  SyncChannelDriftLogger._();
  static final SyncChannelDriftLogger instance = SyncChannelDriftLogger._();

  static const Duration _kStaleThreshold = Duration(minutes: 2);

  _ChannelPush? _apiLast;
  _ChannelPush? _fileLast;

  void recordPush({required String channel, required String mode, required bool running}) {
    final _ChannelPush push = _ChannelPush(mode: mode, running: running, at: DateTime.now());
    final _ChannelPush? other = channel == 'api' ? _fileLast : _apiLast;
    if (channel == 'api') {
      _apiLast = push;
    } else {
      _fileLast = push;
    }
    if (other == null) return;
    final bool otherIsRecent = DateTime.now().difference(other.at) <= _kStaleThreshold;
    if (!otherIsRecent) return; // other channel just hasn't pushed in a while for an unrelated reason
    if (other.mode != mode || other.running != running) {
      AppLogger.instance.warn(
        '[sync-cross-channel] channels disagree for same device: '
        '$channel=mode:$mode,running:$running (just now) vs '
        '${channel == 'api' ? 'file' : 'api'}=mode:${other.mode},running:${other.running} '
        '(${DateTime.now().difference(other.at).inSeconds}s ago)',
      );
    }
  }
}

class _ChannelPush {
  _ChannelPush({required this.mode, required this.running, required this.at});
  final String mode;
  final bool running;
  final DateTime at;
}
