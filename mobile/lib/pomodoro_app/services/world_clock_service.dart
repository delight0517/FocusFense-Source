import 'dart:async';
import 'dart:io';

import 'app_logger.dart';
import 'settings_service.dart';

/// "월드 타임" 기준 시계 보정 — 2026-08-03 user request: "이 앱의 타이머가 맥과 약
/// 15초 차이나. world time을 사용해서 이 간격 조차 줄여줄래?"
///
/// 왜 15초씩 어긋나는가: Windows/Mac 각자의 OS 시계가 서로 다른 방향/양으로 실제
/// 시각과 어긋나 있으면(NTP 동기화가 오래 안 됐거나, 수동으로 바꿨거나), 두 기기가
/// 세션을 미러링할 때 "지금이 몇 시냐"를 서로 다른 기준으로 계산해서 표시되는
/// 경과/남은 시간이 갈라짐 — `TimerEngine`이 이미 이 문제를 감지해서 방어하고 있음
/// (`remote startedAt for break implies elapsed=... likely clock skew — starting
/// fresh from now()` 로그), 하지만 그건 "더 어긋나지 않게 막는" 방어였지 "실제
/// 오차를 줄이는" 해결은 아니었음.
///
/// 이 서비스는 진짜 세계 표준시(UTC)를 별도 NTP 클라이언트 없이 저비용으로 추정한다
/// — 여러 개의 크고 안정적인 HTTPS 서버(구글/클라우드플레어/마이크로소프트)에 평범한
/// GET 요청을 보내고, 응답의 표준 `Date` 헤더(모든 HTTP 서버가 필수로 보내는 필드,
/// API 키/쿼터 없음 — 흔한 "world time API" 한 곳에 의존하다 그 서비스가 장애/쿼터
/// 초과로 막히는 사고를 원천 차단)를 왕복 지연 보정과 함께 읽어서 "로컬 시계가 진짜
/// 시각보다 얼마나 빠른/느린지"(offset)를 추정한다. 3개 중 과반수가 성공하면 중앙값을
/// 채택 — 한두 서버가 순간적으로 이상한 값을 주더라도 흔들리지 않음.
///
/// **실패해도 절대 상황을 악화시키지 않음** ("실패 없게" 요청 반영):
/// - 오프라인이거나 전부 실패하면 마지막으로 성공했던 offset을 계속 씀(설정에 영구
///   저장) — 앱을 새로 켤 때마다 0으로 리셋되지 않음.
/// - 그 마지막 값도 없으면(첫 실행, 한 번도 성공 못함) offset=0 — 지금까지의 동작과
///   완전히 동일(회귀 없음).
/// - 계산된 offset이 상식 밖으로 크면(24시간 초과 — 파싱 버그거나 신뢰 못 할 응답)
///   무시하고 이전 값 유지 — 이 저장소 전반에 이미 있는 "말도 안 되는 값 자동 보정"
///   패턴(`_sanitizeBreakDurationSec` 등)과 같은 정신.
class WorldClockService {
  WorldClockService._();
  static final WorldClockService instance = WorldClockService._();

  final SettingsService _settings = SettingsService.instance;

  static const List<String> _kProbeHosts = <String>[
    'https://www.google.com',
    'https://www.cloudflare.com',
    'https://www.microsoft.com',
  ];
  static const Duration _kProbeTimeout = Duration(seconds: 3);
  static const Duration _kRefreshInterval = Duration(minutes: 30);
  static const Duration _kMaxPlausibleOffset = Duration(hours: 24);

  Duration _offset = Duration.zero;
  bool _loaded = false;
  Timer? _refreshTimer;

  /// 진짜(추정) 현재 시각 — UTC. 오프셋이 아직 로드/계산되기 전이면 그냥 로컬
  /// 시계를 그대로 씀(never blocks, never throws) — [TimerEngine]이 기존에 쓰던
  /// `DateTime.now().toUtc()`와 100% 같은 동작이 기본값.
  DateTime now() => DateTime.now().toUtc().add(_offset);

  Duration get currentOffset => _offset;

  /// 앱 시작 시 1회 호출 — 저장된 마지막 offset을 즉시 적용(네트워크 기다릴 필요
  /// 없음)한 뒤, 백그라운드로 새로 측정해서 갱신. 이후 [_kRefreshInterval]마다 재측정.
  Future<void> start() async {
    await _loadPersistedOffset();
    unawaited(_refreshOnce());
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(_kRefreshInterval, (_) => unawaited(_refreshOnce()));
  }

  void stop() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  Future<void> _loadPersistedOffset() async {
    if (_loaded) return;
    final int savedMs = await _settings.getInt(SettingsService.kWorldClockOffsetMs, 0);
    _offset = Duration(milliseconds: savedMs);
    _loaded = true;
    if (savedMs != 0) {
      AppLogger.instance.info('world_clock: loaded persisted offset ${savedMs}ms from last successful measurement');
    }
  }

  Future<void> _refreshOnce() async {
    final List<Duration> samples = <Duration>[];
    for (final String host in _kProbeHosts) {
      final Duration? sample = await _probeOffset(host);
      if (sample != null) samples.add(sample);
    }

    // 과반수(3개 중 2개 이상)가 성공해야 신뢰 — 하나만 성공한 값으로 바꾸면 그
    // 서버 하나의 일시적 이상값에 흔들릴 수 있음. 과반 미달이면 이번 라운드는
    // 그냥 건너뛰고 기존 offset 유지(오프라인 등 일시적 상황을 대비한 안전장치).
    if (samples.length < 2) {
      AppLogger.instance.warn(
        'world_clock: only ${samples.length}/${_kProbeHosts.length} probes succeeded — keeping previous offset (${_offset.inMilliseconds}ms)',
      );
      return;
    }

    samples.sort((Duration a, Duration b) => a.inMilliseconds.compareTo(b.inMilliseconds));
    final Duration median = samples[samples.length ~/ 2];

    if (median.abs() > _kMaxPlausibleOffset) {
      AppLogger.instance.warn('world_clock: computed offset ${median.inMilliseconds}ms is implausible — ignoring, keeping previous');
      return;
    }

    final Duration previous = _offset;
    _offset = median;
    await _settings.setInt(SettingsService.kWorldClockOffsetMs, median.inMilliseconds);
    if ((median - previous).abs() > const Duration(seconds: 1)) {
      AppLogger.instance.info(
        'world_clock: offset updated ${previous.inMilliseconds}ms -> ${median.inMilliseconds}ms '
        '(local clock is ${median.isNegative ? "ahead of" : "behind"} true time by ${median.abs().inSeconds}s) '
        '[${samples.map((Duration d) => d.inMilliseconds).join(", ")}]',
      );
    }
  }

  /// 한 서버에 대해 요청 전/후 로컬 시각을 재서 왕복 지연의 절반만큼 보정한 뒤,
  /// `offset = 서버 Date - (요청 전 + 응답 후)/2`를 계산. 응답의 `Date` 헤더는 초
  /// 단위 정밀도라 아주 미세한 오차(최대 ~0.5초 + 왕복지연 절반)가 남지만, 15초
  /// 단위의 차이를 줄이는 데는 차고 넘치는 정밀도.
  Future<Duration?> _probeOffset(String url) async {
    final HttpClient client = HttpClient();
    try {
      client.connectionTimeout = _kProbeTimeout;
      final DateTime t0 = DateTime.now().toUtc();
      final HttpClientRequest req = await client.headUrl(Uri.parse(url)).timeout(_kProbeTimeout);
      final HttpClientResponse resp = await req.close().timeout(_kProbeTimeout);
      final DateTime t2 = DateTime.now().toUtc();
      await resp.drain<void>();

      final String? dateHeader = resp.headers.value(HttpHeaders.dateHeader);
      if (dateHeader == null) return null;
      final DateTime serverTime = HttpDate.parse(dateHeader).toUtc();

      final DateTime localMidpoint = t0.add(t2.difference(t0) ~/ 2);
      return serverTime.difference(localMidpoint);
    } catch (e) {
      AppLogger.instance.warn('world_clock: probe to $url failed: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
