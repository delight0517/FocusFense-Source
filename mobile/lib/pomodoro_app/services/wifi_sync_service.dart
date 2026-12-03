import 'dart:async';
import 'dart:io';

import 'anomaly_guard_service.dart';
import 'app_logger.dart';
import 'settings_service.dart';

/// "현재 와이파이 사용하기" — finds the local Pomodoro API server (the Mac
/// app, see MAC_SYNC_HANDOFF.md) on the current /24 subnet by probing
/// `GET /health` on every host, and persists the winning base URL.
///
/// This service only covers discovery + persistence + the button's UI
/// states. The actual push/pull sync against the schema confirmed from the
/// Mac app's real source lives in [MacSyncService].
class WifiSyncService {
  WifiSyncService._();
  static final WifiSyncService instance = WifiSyncService._();

  static const int kServerPort = 8787;
  static const Duration kProbeTimeout = Duration(milliseconds: 700);

  final SettingsService _settings = SettingsService.instance;

  Future<String?> get savedApiBaseUrl => _settings.getString(SettingsService.kSyncApiBaseUrl);

  /// Probes a specific base URL's `/health` — used to check whether an
  /// already-saved [savedApiBaseUrl] is still reachable (e.g. Mac's IP
  /// changed after a reboot) before falling back to a full subnet scan.
  Future<bool> healthCheck(String baseUrl) async {
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = kProbeTimeout;
      final HttpClientRequest req =
          await client.getUrl(Uri.parse('$baseUrl/health')).timeout(kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(kProbeTimeout);
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Auto-connect, no button press needed: if the saved base URL still
  /// answers, keep it; otherwise re-scan the subnet and save whatever's
  /// found. Returns the resulting base URL (or null if nothing's reachable
  /// on this network right now).
  Future<String?> ensureConnected() async {
    final String? saved = await savedApiBaseUrl;
    if (saved != null && await healthCheck(saved)) return saved;
    return discoverAndSave();
  }

  /// Scans the current Wi-Fi/Ethernet /24 subnet for a host answering
  /// `GET http://<host>:$kServerPort/health` with a 2xx status. Returns the
  /// discovered base URL (e.g. `http://192.168.0.42:8787`) on success, or
  /// null if nothing answered within the scan.
  Future<String?> discoverAndSave() async {
    // This is a genuine 254-host subnet scan — the kind of "예측 밖의 스캔"
    // (unexpected scan) a security-conscious user would want an audit
    // trail for. It's meant to be user-triggered (the "현재 와이파이 사용하기"
    // button) or occasional, so more than a handful within a few minutes
    // is worth flagging — a bug looping this call would otherwise look
    // indistinguishable from normal use in the log.
    AnomalyGuardService.instance.checkRate(
      'wifi_subnet_scan',
      maxCalls: 5,
      window: const Duration(minutes: 5),
      description: '와이파이 서브넷 스캔(254개 IP 탐색)',
    );

    final String? localIp = await _localIPv4();
    if (localIp == null) {
      AppLogger.instance.warn('wifi_sync: no local IPv4 address found (not on Wi-Fi/Ethernet?)');
      return null;
    }

    final String prefix = _subnetPrefix(localIp);
    AppLogger.instance.info('wifi_sync: scanning $prefix.1-254 on port $kServerPort');

    // Probe the whole /24 concurrently — 254 hosts at a ~700ms timeout each
    // would take minutes serially; in parallel this finishes in well under
    // a second past whatever the slowest non-responder's timeout is.
    final List<Future<String?>> probes = List<Future<String?>>.generate(254, (int i) {
      final String host = '$prefix.${i + 1}';
      return _probeHealth(host);
    });

    final List<String?> results = await Future.wait(probes);
    final String? found = results.firstWhere((String? r) => r != null, orElse: () => null);

    if (found == null) {
      AppLogger.instance.warn('wifi_sync: no server found on $prefix.0/24');
      return null;
    }

    await _settings.setString(SettingsService.kSyncApiBaseUrl, found);
    AppLogger.instance.info('wifi_sync: discovered and saved $found');
    return found;
  }

  Future<String?> _probeHealth(String host) async {
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = kProbeTimeout;
      final HttpClientRequest req =
          await client.getUrl(Uri.parse('http://$host:$kServerPort/health')).timeout(kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(kProbeTimeout);
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        return 'http://$host:$kServerPort';
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> _localIPv4() async {
    try {
      final List<NetworkInterface> interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      for (final NetworkInterface iface in interfaces) {
        for (final InternetAddress addr in iface.addresses) {
          if (!addr.isLoopback) return addr.address;
        }
      }
    } catch (e) {
      AppLogger.instance.warn('wifi_sync: could not list network interfaces: $e');
    }
    return null;
  }

  String _subnetPrefix(String ipv4) {
    final List<String> parts = ipv4.split('.');
    return parts.take(3).join('.');
  }
}
