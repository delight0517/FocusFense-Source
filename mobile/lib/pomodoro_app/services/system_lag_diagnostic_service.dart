import 'dart:convert';
import 'dart:io';

import 'app_logger.dart';

/// One ranked line of a [SystemLagReport] — mirrors [SelfCheckItem]'s shape
/// (see self_check_service.dart) but for "is something outside this app
/// making the machine stutter" rather than "is this app's own config sane".
class SystemLagFinding {
  const SystemLagFinding({required this.severity, required this.text});
  final String severity; // 'bad' | 'warn' | 'ok'
  final String text;
}

class SystemLagReport {
  const SystemLagReport({required this.findings, required this.checkedAt});
  final List<SystemLagFinding> findings;
  final DateTime checkedAt;
  bool get hasBadFinding => findings.any((SystemLagFinding f) => f.severity == 'bad');
}

/// On-demand "왜 컴퓨터/다른 앱이 렉 걸리는지" scan — a 진단 tab button, NOT a
/// periodic check like [SelfCheckService]. @incident 2026-08-04: diagnosing a
/// single "3ds Max 렉" report by hand (spawning individual PowerShell calls
/// for CPU sampling, GPU power state, VRAM, driver age, watchdog tasks, one
/// at a time, reading each result before deciding the next) cost ~20 tool
/// calls and produced a wrong first answer (blamed this app off a raw
/// cumulative-CPU-seconds comparison, which doesn't account for uptime —
/// see the trap notes in scripts/diagnose_system_lag.ps1). The user asked
/// for that whole investigation to become a single cheap in-app action
/// instead of a repeat multi-turn investigation next time.
///
/// This intentionally does NOT try to detect "the user is describing lag" —
/// this app has no NLU. It's a manual button (진단 tab) the user presses when
/// they suspect Pomodoro (or something else) is the cause, and it answers
/// with a ranked verdict in one shot: is THIS app's own footprint (CPU/
/// threads) normal, and are the well-known external causes (GPU parked in a
/// low power state, stale GPU driver vs a newer Windows build, Balanced
/// power plan) present. Deliberately read-only — never changes any setting.
///
/// One `powershell -Command` invocation gathers everything and emits a
/// single JSON object, so this costs one process spawn (~1-2s), not a
/// dozen — keeping it cheap enough to run on demand without hesitation.
class SystemLagDiagnosticService {
  SystemLagDiagnosticService._();
  static final SystemLagDiagnosticService instance = SystemLagDiagnosticService._();

  static const String _kScript = r'''
$ErrorActionPreference = "SilentlyContinue"
$cores = [Environment]::ProcessorCount
$self = Get-Process vintage_pomodoro -ErrorAction SilentlyContinue | Select-Object -First 1
$selfCpuPct = $null
$selfThreads = $null
if ($self) {
  $selfThreads = $self.Threads.Count
  $up = ((Get-Date) - $self.StartTime).TotalSeconds
  if ($up -gt 5) { $selfCpuPct = [math]::Round(($self.CPU / $up) * 100, 2) }
}

$c1 = Get-Counter '\Process(*)\% Processor Time' -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 700
$c2 = Get-Counter '\Process(*)\% Processor Time' -ErrorAction SilentlyContinue
$top = $null
if ($c2) {
  $top = $c2.CounterSamples | Where-Object { $_.InstanceName -notin @('_total','idle') } |
    Sort-Object CookedValue -Descending | Select-Object -First 1
}
$topName = if ($top) { $top.InstanceName } else { $null }
$topPct = if ($top) { [math]::Round($top.CookedValue / $cores, 1) } else { 0 }

$scheme = (powercfg /getactivescheme) -join ' '
$balanced = $scheme -match 'Balanced'

$gpuLine = $null
$pstate = $null
$clockRatio = $null
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
  $raw = (& nvidia-smi --query-gpu=pstate,clocks.sm,clocks.max.sm,temperature.gpu --format=csv,noheader) -join ''
  $gpuLine = $raw
  $parts = $raw -split ',' | ForEach-Object { $_.Trim() }
  if ($parts.Count -ge 3) {
    $pstate = $parts[0]
    $now_ = [double](($parts[1] -replace '[^\d.]',''))
    $max_ = [double](($parts[2] -replace '[^\d.]',''))
    if ($max_ -gt 0) { $clockRatio = [math]::Round(($now_/$max_)*100) }
  }
}

$driverInfo = Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue |
  Where-Object { $_.DeviceClass -eq 'DISPLAY' -and $_.DeviceName -match 'NVIDIA|Radeon|Intel' } |
  Select-Object -First 1 DeviceName, DriverDate
$driverAgeDays = $null
$driverName = $null
if ($driverInfo -and $driverInfo.DriverDate) {
  $driverName = $driverInfo.DeviceName
  $driverAgeDays = ((Get-Date) - $driverInfo.DriverDate).Days
}
$lastHotfix = Get-HotFix -ErrorAction SilentlyContinue | Sort-Object InstalledOn -Descending | Select-Object -First 1
$driverOlderThanWindows = $false
if ($driverInfo -and $lastHotfix -and $driverInfo.DriverDate -and $lastHotfix.InstalledOn -gt $driverInfo.DriverDate) {
  $driverOlderThanWindows = $true
}

$watchdogCount = (Get-ScheduledTask -ErrorAction SilentlyContinue |
  Where-Object { $_.TaskName -match 'Watchdog|Guard' -and $_.State -ne 'Disabled' } | Measure-Object).Count

$result = [PSCustomObject]@{
  selfCpuPct             = $selfCpuPct
  selfThreads            = $selfThreads
  topProcess             = $topName
  topProcessPct          = $topPct
  balancedPowerPlan      = [bool]$balanced
  gpuLine                = $gpuLine
  gpuPstate              = $pstate
  gpuClockRatioPct       = $clockRatio
  driverName             = $driverName
  driverAgeDays          = $driverAgeDays
  driverOlderThanWindows = $driverOlderThanWindows
  watchdogCount          = $watchdogCount
}
$result | ConvertTo-Json -Compress
''';

  Future<SystemLagReport> run() async {
    final DateTime now = DateTime.now();
    try {
      final ProcessResult result = await Process.run(
        'powershell.exe',
        <String>['-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-Command', _kScript],
      ).timeout(const Duration(seconds: 15));

      final String stdout = (result.stdout as String?)?.trim() ?? '';
      if (stdout.isEmpty) {
        AppLogger.instance.warn('system_lag_diagnostic: empty output (exit ${result.exitCode})');
        return SystemLagReport(
          findings: const <SystemLagFinding>[
            SystemLagFinding(severity: 'warn', text: '진단 스크립트가 결과를 내지 못했습니다 (PowerShell 실행 실패 가능).'),
          ],
          checkedAt: now,
        );
      }

      final Map<String, Object?> data = jsonDecode(stdout) as Map<String, Object?>;
      final List<SystemLagFinding> findings = _interpret(data);
      AppLogger.instance.info('system_lag_diagnostic: ran, ${findings.length} finding(s), '
          'top process=${data['topProcess']} pstate=${data['gpuPstate']}');
      return SystemLagReport(findings: findings, checkedAt: now);
    } catch (e) {
      AppLogger.instance.warn('system_lag_diagnostic: failed: $e');
      return SystemLagReport(
        findings: <SystemLagFinding>[SystemLagFinding(severity: 'warn', text: '진단 중 오류가 발생했습니다: $e')],
        checkedAt: now,
      );
    }
  }

  // Same thresholds/logic as scripts/diagnose_system_lag.ps1's VERDICT
  // section — kept in sync manually since one is Dart and one is PowerShell.
  List<SystemLagFinding> _interpret(Map<String, Object?> d) {
    final List<SystemLagFinding> out = <SystemLagFinding>[];

    final double? selfCpu = (d['selfCpuPct'] as num?)?.toDouble();
    if (selfCpu != null) {
      if (selfCpu >= 15) {
        out.add(SystemLagFinding(severity: 'bad', text: '이 앱(빈티지 뽀모도로) 자체가 평균 $selfCpu% CPU를 쓰고 있습니다 — 비정상적으로 높습니다.'));
      } else if (selfCpu >= 6) {
        out.add(SystemLagFinding(severity: 'warn', text: '이 앱이 평균 $selfCpu% CPU를 쓰고 있습니다. 원인일 수 있지만 단독으로 심한 렉을 설명하기엔 낮은 편입니다.'));
      } else {
        out.add(SystemLagFinding(severity: 'ok', text: '이 앱의 CPU 사용량은 정상입니다 (평균 $selfCpu%).'));
      }
    }
    final int? threads = d['selfThreads'] as int?;
    if (threads != null && threads >= 120) {
      out.add(SystemLagFinding(severity: 'warn', text: '이 앱의 스레드 수가 $threads개로 많습니다 — 재시작을 권장합니다.'));
    }

    final String? topProcess = d['topProcess'] as String?;
    final double? topPct = (d['topProcessPct'] as num?)?.toDouble();
    if (topProcess != null && topPct != null) {
      if (topPct >= 15 && topProcess != 'vintage_pomodoro') {
        out.add(SystemLagFinding(severity: 'bad', text: '"$topProcess" 프로세스가 CPU $topPct%를 쓰고 있습니다 — 이 앱이 아니라 이 프로세스가 원인일 가능성이 높습니다.'));
      } else if (topPct < 6) {
        out.add(SystemLagFinding(severity: 'ok', text: 'CPU를 많이 쓰는 프로세스가 없습니다 (최고 "$topProcess" $topPct%) — 렉이 있다면 CPU 문제가 아닐 가능성이 높습니다.'));
      }
    }

    if (d['balancedPowerPlan'] == true) {
      out.add(const SystemLagFinding(
        severity: 'bad',
        text: 'Windows 전원 관리 옵션이 "균형 조정"입니다 — GPU/CPU가 절전 상태에 머물러 3D 작업 시 순간적으로 버벅일 수 있습니다. '
            '"고성능" 또는 "최고의 성능"으로 바꿔보세요.',
      ));
    }

    final String? pstate = d['gpuPstate'] as String?;
    final int? clockRatio = d['gpuClockRatioPct'] as int?;
    if (pstate != null && clockRatio != null) {
      if (clockRatio < 60) {
        out.add(SystemLagFinding(
          severity: 'bad',
          text: 'GPU가 $pstate 상태로 최대 클럭의 $clockRatio%에서만 동작 중입니다 — 순간적으로 절전 상태에서 깨어나야 해서 렉처럼 느껴질 수 있습니다.',
        ));
      } else {
        out.add(SystemLagFinding(severity: 'ok', text: 'GPU 클럭은 정상 범위입니다 ($pstate, 최대 클럭의 $clockRatio%).'));
      }
    }

    final String? driverName = d['driverName'] as String?;
    final int? driverAgeDays = d['driverAgeDays'] as int?;
    final bool driverOld = d['driverOlderThanWindows'] == true;
    if (driverName != null && driverAgeDays != null && driverAgeDays > 365) {
      final int months = (driverAgeDays / 30).round();
      if (driverOld) {
        out.add(SystemLagFinding(
          severity: 'bad',
          text: '$driverName 드라이버가 $months개월째 업데이트되지 않았고, 그 이후 Windows는 업데이트됐습니다 — '
              '오래된 그래픽 드라이버가 최신 Windows와 충돌해 렉을 일으키는 흔한 원인입니다. 드라이버 업데이트를 권장합니다.',
        ));
      } else {
        out.add(SystemLagFinding(severity: 'warn', text: '$driverName 드라이버가 $months개월째 업데이트되지 않았습니다.'));
      }
    }

    final int? watchdogCount = d['watchdogCount'] as int?;
    if (watchdogCount != null && watchdogCount > 0) {
      out.add(SystemLagFinding(
        severity: 'warn',
        text: '워치독/감시 예약 작업이 $watchdogCount개 활성화되어 있습니다 — 프로세스를 직접 종료해 테스트하면 자동으로 다시 켜질 수 있습니다. '
            '테스트할 땐 해당 앱의 트레이 아이콘에서 일시정지하세요.',
      ));
    }

    if (out.isEmpty) {
      out.add(const SystemLagFinding(severity: 'ok', text: '뚜렷한 이상 징후를 찾지 못했습니다.'));
    }
    return out;
  }
}
