import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../services/app_logger.dart';
import '../../services/cloud_account_service.dart';
import '../../services/database_service.dart';
import '../../services/drive_app_registry_service.dart';
import '../../services/hub_state_publisher_service.dart';
import '../../services/self_check_service.dart';
import '../../services/six_vpn_bridge_service.dart';
import '../../services/system_lag_diagnostic_service.dart';
import '../../services/time_sync_health_service.dart';
import '../../services/ui_friction_analyzer.dart';
import '../../services/app_settings_controller.dart';
import '../../services/i18n_service.dart';
import '../../theme/vintage_theme.dart';

/// 진단 tab: version/build, DB file path+size, 6VPN bridge status, a tail
/// of recent log lines, and a button to open the log folder in Explorer.
class DiagnosticsTab extends ConsumerStatefulWidget {
  const DiagnosticsTab({super.key});

  @override
  ConsumerState<DiagnosticsTab> createState() => _DiagnosticsTabState();
}

class _DiagnosticsTabState extends ConsumerState<DiagnosticsTab> {
  PackageInfo? _info;
  String _dbPath = '';
  int _dbSize = 0;
  String? _logPath;
  List<Map<String, Object?>> _otherApps = <Map<String, Object?>>[];
  SelfCheckReport? _selfCheck;
  Timer? _selfCheckTimer;
  StreamSubscription<void>? _cloudChanges;
  SystemLagReport? _lagReport;
  bool _lagScanRunning = false;
  UiFrictionReport? _frictionReport;
  bool _frictionScanRunning = false;
  BlueCloudDiagnosticReport? _blueCloudReport;
  bool _blueCloudScanRunning = false;
  BlueCloudSyncIncident? _syncIncident;

  @override
  void initState() {
    super.initState();
    _load();
    _syncIncident = CloudAccountService.instance.latestSyncIncident;
    _cloudChanges = CloudAccountService.instance.changes.listen((_) {
      if (!mounted) return;
      setState(() {
        _syncIncident = CloudAccountService.instance.latestSyncIncident;
      });
    });
    // Self-check depends on wall-clock time ("30분 후 시작" 같은 문구가
    // 그대로 멈춰있으면 그 자체가 또 다른 "당연한 게 안 되는" 사례가 되므로,
    // 탭이 열려 있는 동안엔 주기적으로 다시 계산).
    _selfCheckTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _loadSelfCheck(),
    );
  }

  @override
  void dispose() {
    _selfCheckTimer?.cancel();
    _cloudChanges?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final PackageInfo info = await PackageInfo.fromPlatform();
    final String dbPath = await DatabaseService.instance.dbFilePath;
    final int dbSize = await DatabaseService.instance.dbFileSizeBytes;
    final String? logPath = await AppLogger.instance.logFilePath;
    final List<Map<String, Object?>> otherApps = await DriveAppRegistryService
        .instance
        .listOtherApps();
    if (!mounted) return;
    setState(() {
      _info = info;
      _dbPath = dbPath;
      _dbSize = dbSize;
      _logPath = logPath;
      _otherApps = otherApps;
    });
    await _loadSelfCheck();
  }

  Future<void> _loadSelfCheck() async {
    final SelfCheckReport report = await SelfCheckService.instance.run();
    if (!mounted) return;
    setState(() => _selfCheck = report);
  }

  // On-demand only (button press) — unlike _loadSelfCheck this shells out to
  // PowerShell and samples live counters for ~1s, so it's too expensive to
  // run on the 30s auto-refresh timer. See SystemLagDiagnosticService's doc
  // comment for why this exists (2026-08-04 "3ds Max 렉" investigation).
  Future<void> _runLagScan() async {
    setState(() => _lagScanRunning = true);
    final SystemLagReport report = await SystemLagDiagnosticService.instance
        .run();
    if (!mounted) return;
    setState(() {
      _lagReport = report;
      _lagScanRunning = false;
    });
  }

  // UI friction detection Phase 1 (2026-08-20, ui_friction_service.dart /
  // ui_friction_analyzer.dart) — on-demand only, like the lag scan above:
  // no periodic background analysis, the user presses the button. Analyzer
  // also writes ui_friction_report.json to disk so
  // scripts/export_ui_friction_report.ps1 can push a non-empty report to
  // the releasepilot-hub without duplicating this logic in PowerShell.
  Future<void> _runFrictionScan() async {
    setState(() => _frictionScanRunning = true);
    final UiFrictionReport report =
        await UiFrictionAnalyzer.analyzeAndPersist();
    if (!mounted) return;
    setState(() {
      _frictionReport = report;
      _frictionScanRunning = false;
    });
  }

  Future<void> _runBlueCloudDiagnostic() async {
    setState(() => _blueCloudScanRunning = true);
    final BlueCloudDiagnosticReport report = await CloudAccountService.instance
        .runDiagnostic();
    if (!mounted) return;
    setState(() {
      _blueCloudReport = report;
      _blueCloudScanRunning = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    final SixVpnBridgeService bridge = SixVpnBridgeService.instance;
    final TimeSyncHealth? timeHealth = ref.watch(timeSyncHealthProvider);
    final List<String> lines = AppLogger.instance.recentLines;
    final List<String> tail = lines.length > 200
        ? lines.sublist(lines.length - 200)
        : lines;

    final List<String> anomalies = AppLogger.instance.recentAnomalies;

    return ListView(
      padding: const EdgeInsets.all(20),
      children: <Widget>[
        if (anomalies.isNotEmpty) ...<Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.orange),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    const Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: Colors.orange,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      t(
                        '이상 활동 감지됨 (${anomalies.length}건)',
                        'Anomalies detected (${anomalies.length})',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: Colors.orange.shade900,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ...anomalies.reversed
                    .take(5)
                    .map(
                      (String line) => Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          line,
                          style: TextStyle(
                            fontSize: 11,
                            fontFamily: context.vintageMonoFont,
                          ),
                        ),
                      ),
                    ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        Row(
          children: <Widget>[
            Text(t('지금 상태 자가진단', 'Live self-check'), style: _sectionStyle(v)),
            const Spacer(),
            if (_selfCheck != null)
              Text(
                t(
                  '${_selfCheck!.checkedAt.hour.toString().padLeft(2, '0')}:'
                      '${_selfCheck!.checkedAt.minute.toString().padLeft(2, '0')} 기준',
                  'as of ${_selfCheck!.checkedAt.hour.toString().padLeft(2, '0')}:'
                      '${_selfCheck!.checkedAt.minute.toString().padLeft(2, '0')}',
                ),
                style: TextStyle(fontSize: 11, color: v.inkSoft),
              ),
          ],
        ),
        Text(
          t(
            '지금 이 순간 어떤 스케줄/설정이 실제로 적용되고 있는지 — "설정은 했는데 왜 안 되지"를 '
                '나중에 알아채는 대신 여기서 바로 확인',
            'What schedule/settings are actually in effect right now — check it here instead of '
                'discovering later that "I set it up but it\'s not working"',
          ),
          style: TextStyle(fontSize: 11, color: v.inkSoft),
        ),
        const SizedBox(height: 8),
        if (_selfCheck == null)
          Text(
            t('확인 중...', 'Checking...'),
            style: TextStyle(fontSize: 12, color: v.inkSoft),
          )
        else
          ..._selfCheck!.items.map(
            (SelfCheckItem item) => Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: item.ok ? v.bg2 : Colors.orange.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: item.ok ? v.rule : Colors.orange),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      if (!item.ok) ...<Widget>[
                        const Icon(
                          Icons.warning_amber_rounded,
                          size: 14,
                          color: Colors.orange,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Text(
                        item.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: item.ok ? v.brass2 : Colors.orange.shade900,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.value,
                    style: TextStyle(fontSize: 12, color: v.ink),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 16),
        if (_syncIncident != null) ...<Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: Colors.orange),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    const Icon(
                      Icons.troubleshoot,
                      size: 17,
                      color: Colors.orange,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t('자동 동기화 진단', 'Automatic sync diagnosis'),
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.orange.shade900,
                        ),
                      ),
                    ),
                    Text(
                      'rev ${_syncIncident!.revision}',
                      style: TextStyle(fontSize: 11, color: v.inkSoft),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  _syncIncident!.cause,
                  style: TextStyle(fontSize: 12, color: v.ink),
                ),
                const SizedBox(height: 4),
                Text(
                  _syncIncident!.differences.join(' · '),
                  style: TextStyle(
                    fontSize: 11,
                    color: v.inkSoft,
                    fontFamily: context.vintageMonoFont,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${_syncIncident!.detectedAt.hour.toString().padLeft(2, '0')}:${_syncIncident!.detectedAt.minute.toString().padLeft(2, '0')} · ${t('읽기 전용, 타이머 변경 없음', 'read-only; timer unchanged')}',
                  style: TextStyle(fontSize: 10, color: v.inkSoft),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                t('Blue Cloud · Mac 동기화 판정', 'Blue Cloud · Mac sync verdict'),
                style: _sectionStyle(v),
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
            TextButton.icon(
              onPressed: _blueCloudScanRunning ? null : _runBlueCloudDiagnostic,
              icon: _blueCloudScanRunning
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_sync_outlined, size: 16),
              label: Text(
                _blueCloudScanRunning
                    ? t('확인 중...', 'Checking...')
                    : t('지금 판정', 'Check now'),
              ),
            ),
          ],
        ),
        Text(
          t(
            '로그인 표시만 보지 않고, Windows heartbeat → Blue Cloud state 조회 → 같은 계정의 Mac heartbeat와 timer snapshot까지 확인합니다. '
                '타이머를 덮어쓰지 않는 읽기 중심 진단입니다.',
            'Checks Windows heartbeat, Blue Cloud state, and whether a Mac heartbeat and timer snapshot exist under the same account. '
                'It does not overwrite the running timer.',
          ),
          style: TextStyle(fontSize: 11, color: v.inkSoft),
        ),
        const SizedBox(height: 8),
        if (_blueCloudReport == null)
          Text(
            t(
              '버튼을 눌러 Mac과 같은 Blue Cloud 계정인지 판정하세요.',
              'Press Check now to verify the Mac is on the same Blue Cloud account.',
            ),
            style: TextStyle(fontSize: 12, color: v.inkSoft),
          )
        else ...<Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: _blueCloudReport!.ok
                  ? v.bg2
                  : Colors.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: _blueCloudReport!.ok ? v.rule : Colors.orange,
              ),
            ),
            child: Text(
              _blueCloudReport!.verdict,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: _blueCloudReport!.ok ? v.brass2 : Colors.orange.shade900,
              ),
            ),
          ),
          const SizedBox(height: 6),
          ..._blueCloudReport!.stages.map(
            (BlueCloudDiagnosticStage stage) => Container(
              margin: const EdgeInsets.only(bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: stage.ok ? v.bg2 : Colors.orange.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: stage.ok ? v.rule : Colors.orange),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    stage.ok
                        ? Icons.check_circle_outline
                        : Icons.warning_amber_rounded,
                    size: 14,
                    color: stage.ok ? v.focusGreen : Colors.orange,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${stage.label}: ${stage.value}',
                      style: TextStyle(fontSize: 12, color: v.ink),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            Text(
              t('시스템 렉 진단', 'System lag diagnosis'),
              style: _sectionStyle(v),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: _lagScanRunning ? null : _runLagScan,
              icon: _lagScanRunning
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.search, size: 16),
              label: Text(
                _lagScanRunning
                    ? t('진단 중...', 'Diagnosing...')
                    : t('지금 진단', 'Diagnose now'),
              ),
            ),
          ],
        ),
        Text(
          t(
            '컴퓨터/다른 3D 앱이 버벅일 때, 이 앱이 원인인지 다른 프로세스·전원설정·그래픽 드라이버가 원인인지 한 번에 확인 '
                '(약 1~2초 소요, 설정을 바꾸지는 않습니다)',
            'When your computer/other 3D apps stutter, check in one shot whether this app is the cause or it\'s '
                'another process, power settings, or the graphics driver (takes about 1-2 seconds, changes no settings)',
          ),
          style: TextStyle(fontSize: 11, color: v.inkSoft),
        ),
        const SizedBox(height: 8),
        if (_lagReport != null)
          ..._lagReport!.findings.map((SystemLagFinding f) {
            final Color color = switch (f.severity) {
              'bad' => Colors.red,
              'warn' => Colors.orange,
              _ => v.rule,
            };
            final IconData? icon = switch (f.severity) {
              'bad' => Icons.error_outline,
              'warn' => Icons.warning_amber_rounded,
              _ => null,
            };
            return Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: f.severity == 'ok'
                    ? v.bg2
                    : color.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: color),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (icon != null) ...<Widget>[
                    Icon(icon, size: 14, color: color),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      f.text,
                      style: TextStyle(fontSize: 12, color: v.ink),
                    ),
                  ),
                ],
              ),
            );
          }),
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            // 2026-08-23 @incident: bare Text next to a Spacer() overflows to
            // the right once the row's available width shrinks below label+
            // button width (window-mode transitions) — same RenderFlex bug
            // that crashed the app mid-break-lock (bug_reports.json
            // 2026-08-22, then a hard crash 2026-08-23 10:01~10:02).
            // Expanded+ellipsis lets the label shrink first.
            Expanded(
              child: Text(
                t(
                  '설정 UI 분석 (버려진 설정 찾기)',
                  'Settings UI analysis (find buried settings)',
                ),
                style: _sectionStyle(v),
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
            TextButton.icon(
              onPressed: _frictionScanRunning ? null : _runFrictionScan,
              icon: _frictionScanRunning
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.search, size: 16),
              label: Text(
                _frictionScanRunning
                    ? t('분석 중...', 'Analyzing...')
                    : t('지금 분석', 'Analyze now'),
              ),
            ),
          ],
        ),
        Text(
          t(
            '설정 탭에서 한참 스크롤한 뒤에야 쓴 설정이 있는지 확인합니다 — 자주 그런 설정이 있다면 '
                '그 설정이 UI 안에서 너무 안 보이는 곳에 있다는 신호입니다 (동영상/콘텐츠 화면의 스크롤은 집계하지 않음)',
            'Checks whether there are settings you only used after scrolling a long way in the Settings tab — '
                'if that happens often, it\'s a sign the setting is too hidden in the UI '
                '(scrolling on video/content screens is not counted)',
          ),
          style: TextStyle(fontSize: 11, color: v.inkSoft),
        ),
        const SizedBox(height: 8),
        if (_frictionReport != null)
          _buildFrictionReportView(v, _frictionReport!),
        const SizedBox(height: 16),
        Text(t('버전', 'Version'), style: _sectionStyle(v)),
        Text(
          _info == null ? '...' : '${_info!.version}+${_info!.buildNumber}',
          style: TextStyle(fontFamily: context.vintageMonoFont, color: v.ink),
        ),
        const SizedBox(height: 16),
        Text(t('데이터베이스', 'Database'), style: _sectionStyle(v)),
        Text(_dbPath, style: TextStyle(fontSize: 12, color: v.inkSoft)),
        Text(
          '${(_dbSize / 1024).toStringAsFixed(1)} KB',
          style: TextStyle(fontSize: 12, color: v.inkSoft),
        ),
        const SizedBox(height: 16),
        Text(t('6VPN 연동', '6VPN integration'), style: _sectionStyle(v)),
        Text(
          bridge.isConnected
              ? t(
                  '연동됨 · 포트 ${bridge.connectedPort} · 마지막 확인 ${bridge.lastProbeAt}',
                  'Connected · port ${bridge.connectedPort} · last checked ${bridge.lastProbeAt}',
                )
              : t(
                  '연동 안 됨 · 마지막 확인 ${bridge.lastProbeAt}',
                  'Not connected · last checked ${bridge.lastProbeAt}',
                ),
          style: TextStyle(fontSize: 12, color: v.inkSoft),
        ),
        const SizedBox(height: 16),
        Text(
          t('Mac/iPhone과 시간 동기화', 'Time sync with Mac/iPhone'),
          style: _sectionStyle(v),
        ),
        if (timeHealth == null)
          Text(
            t('아직 확인된 동기화 없음', 'No sync confirmed yet'),
            style: TextStyle(fontSize: 12, color: v.inkSoft),
          )
        else
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: timeHealth.isHealthy
                  ? v.bg2
                  : Colors.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: timeHealth.isHealthy ? v.rule : Colors.orange,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  timeHealth.summary,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: timeHealth.isHealthy
                        ? v.ink
                        : Colors.orange.shade900,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  t(
                    '경로: ${timeHealth.source} · 확인 시각: ${timeHealth.checkedAt}',
                    'Path: ${timeHealth.source} · checked at: ${timeHealth.checkedAt}',
                  ),
                  style: TextStyle(fontSize: 11, color: v.inkSoft),
                ),
              ],
            ),
          ),
        const SizedBox(height: 16),
        Text(
          t(
            '릴리저 허브 경유 맥 상태 (참고용, 읽기 전용)',
            'Mac status via Releaser hub (reference only, read-only)',
          ),
          style: _sectionStyle(v),
        ),
        Builder(
          builder: (BuildContext context) {
            final Map<String, Object?>? macHub =
                HubStatePublisherService.instance.lastMacHubState;
            final DateTime? readAt =
                HubStatePublisherService.instance.lastMacHubReadAt;
            if (macHub == null) {
              return Text(
                t(
                  '아직 못 읽음 (허브 클론이 없거나 맥이 아직 안 올렸을 수 있음)',
                  'Not read yet (the hub clone may be missing, or the Mac hasn\'t uploaded yet)',
                ),
                style: TextStyle(fontSize: 12, color: v.inkSoft),
              );
            }
            final Object? timer = macHub['timer'];
            final String status = timer is Map
                ? '${timer['status']}'
                : t('알 수 없음', 'Unknown');
            final String updatedAt = '${macHub['updatedAt']}';
            return Text(
              t(
                '상태: $status · 맥이 마지막으로 올린 시각: $updatedAt · 여기서 읽은 시각: $readAt\n'
                    '(이 값은 표시만 함 — 이 타이머를 자동으로 움직이는 데는 쓰이지 않습니다)',
                'Status: $status · last uploaded by Mac: $updatedAt · last read here: $readAt\n'
                    '(this value is display-only — it is not used to drive this timer automatically)',
              ),
              style: TextStyle(fontSize: 12, color: v.inkSoft),
            );
          },
        ),
        const SizedBox(height: 16),
        Text(
          t(
            '같은 드라이브에 등록된 다른 앱 (AppRegistry)',
            'Other apps registered on the same drive (AppRegistry)',
          ),
          style: _sectionStyle(v),
        ),
        Text(
          t(
            '자동 등록됨 — zip으로 주고받을 필요 없이, 같은 클라우드 드라이브를 쓰는 앱은 여기 자동으로 나타납니다',
            'Auto-registered — no need to exchange zip files, apps sharing the same cloud drive show up here automatically',
          ),
          style: TextStyle(fontSize: 11, color: v.inkSoft),
        ),
        const SizedBox(height: 6),
        if (_otherApps.isEmpty)
          Text(
            t('아직 등록된 다른 앱이 없습니다', 'No other apps registered yet'),
            style: TextStyle(fontSize: 12, color: v.inkSoft),
          )
        else
          ..._otherApps.map(
            (Map<String, Object?> app) => Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: v.bg2,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: v.rule),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '${app['displayName'] ?? app['appId']}',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: v.ink,
                    ),
                  ),
                  Text(
                    '${app['purpose'] ?? ''}',
                    style: TextStyle(fontSize: 11, color: v.inkSoft),
                  ),
                  Text(
                    t(
                      '${app['platform'] ?? '?'} · v${app['version'] ?? '?'} · 마지막 확인 ${app['lastSeenAt'] ?? '?'}',
                      '${app['platform'] ?? '?'} · v${app['version'] ?? '?'} · last seen ${app['lastSeenAt'] ?? '?'}',
                    ),
                    style: TextStyle(fontSize: 10, color: v.inkSoft),
                  ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            Text('로그 (최근 ${tail.length}줄)', style: _sectionStyle(v)),
            const Spacer(),
            TextButton.icon(
              onPressed: () => AppLogger.instance.openLogFolder(),
              icon: const Icon(Icons.folder_open, size: 16),
              label: const Text('로그 폴더 열기'),
            ),
            TextButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('새로고침'),
            ),
          ],
        ),
        Container(
          height: 320,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: v.bg2,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: v.rule),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              tail.isEmpty ? '(로그 없음)' : tail.join('\n'),
              style: TextStyle(
                fontFamily: context.vintageMonoFont,
                fontSize: 11,
                color: v.ink,
              ),
            ),
          ),
        ),
        if (_logPath != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _logPath!,
              style: TextStyle(fontSize: 11, color: v.inkSoft),
            ),
          ),
      ],
    );
    // 블루프린트 §1.6 (2026-08-20 개정) — "이 통계는 사용자에게 절대 안
    // 보인다" 지시에 따라, 예전엔 여기(진단 탭 — 일반 사용자도 탭바에서
    // 누를 수 있는 정상 화면) 하단에 있던 UsageDevPanel(막대 차트/죽은
    // 기능/식은 기능/원시 수치/초기화 버튼)을 완전히 제거했다. 대체 경로:
    // usage_export_service.dart가 같은 데이터를 앱 종료 시/주기적으로
    // `%LocalAppData%\LaunchPad\usage_export_timer1.json`에 파일로 써서
    // LaunchPad(23_app_Releaser)가 읽게 한다 — 이 앱은 데스크톱 전용(ios/
    // android 폴더 없음)이라 §1.6의 모바일 공유시트 경로는 해당 없음.
  }

  Widget _buildFrictionReportView(VintageColors v, UiFrictionReport report) {
    if (report.isEmpty) {
      final String basis = report.totalEventsConsidered == 0
          ? '아직 기록된 사용 데이터가 없습니다 — 실제로 앱을 쓰면서 설정 탭을 스크롤/조작해야 데이터가 쌓입니다'
          : '기록 ${report.totalEventsConsidered}건을 살펴봤지만 뚜렷한 신호(같은 설정에서 반복된 큰 스크롤)는 아직 없습니다';
      return Text(basis, style: TextStyle(fontSize: 12, color: v.inkSoft));
    }
    Widget findingTile(BuriedSettingFinding f) {
      final bool isStructural = f.level == FrictionLevel.level2StructuralReview;
      final Color color = isStructural ? Colors.orange : v.brass2;
      return Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  isStructural ? Icons.warning_amber_rounded : Icons.swap_vert,
                  size: 14,
                  color: color,
                ),
                const SizedBox(width: 4),
                // 2026-08-23: same bare-Text-next-to-Spacer overflow pattern
                // as above — settingId can be long, Expanded lets it shrink.
                Expanded(
                  child: Text(
                    f.settingId,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: v.ink,
                    ),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
                Text(
                  isStructural ? 'Level 2 (사람 검토 필요)' : 'Level 1 (재배치 제안)',
                  style: TextStyle(
                    fontSize: 10,
                    color: color,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              '평균 ${f.avgScrollPx.toStringAsFixed(0)}px 스크롤 후 사용 · ${f.eventCount}건 · ${f.suggestion}',
              style: TextStyle(fontSize: 11, color: v.inkSoft),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '버려진(buried) 설정 후보 ${report.findings.length}개',
          style: TextStyle(fontSize: 12, color: v.inkSoft),
        ),
        const SizedBox(height: 6),
        ...report.findings.map(findingTile),
      ],
    );
  }

  TextStyle _sectionStyle(VintageColors v) => TextStyle(
    fontFamily: context.vintageSerifFont,
    fontFamilyFallback: kSerifFallback,
    fontWeight: FontWeight.bold,
    color: v.brass2,
    fontSize: 15,
  );
}
