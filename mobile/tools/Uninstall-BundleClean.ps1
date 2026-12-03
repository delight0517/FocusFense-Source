# FocusFence + 3F Browser + AI Account Router clean uninstaller helper.
# Invoked silently by Inno Setup [UninstallRun] or Steam uninstall hooks.
param(
  [string] $InstallDir = '',
  [switch] $RemoveBundledRouterState,
  [switch] $PurgeAppData
)

$ErrorActionPreference = 'SilentlyContinue'

function Stop-ProcessesInRoot([string] $RootDir) {
  if ([string]::IsNullOrWhiteSpace($RootDir)) { return }
  $normRoot = [System.IO.Path]::GetFullPath($RootDir).TrimEnd('\')
  Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
    try {
      $p = $_.Path
      if (-not $p) { return }
      $full = [System.IO.Path]::GetFullPath($p)
      if ($full.StartsWith($normRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
      }
    } catch {}
  }
}

# 1. Stop ONLY processes executing inside this specific InstallDir
Stop-ProcessesInRoot $InstallDir

# 2. Remove scheduled tasks pointing to InstallDir (or legacy bundle tasks if no separate canonical install)
$canonicalExe = Join-Path $env:LOCALAPPDATA 'Programs\FocusFense\FocusFense.exe'
$hasSeparateCanonical = (Test-Path -LiteralPath $canonicalExe) -and (
  [string]::IsNullOrWhiteSpace($InstallDir) -or
  ([System.IO.Path]::GetFullPath($canonicalExe).StartsWith(([System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase) -eq $false)
)

$taskNames = @(
  'SixVPNBlockerWatchdog', 'SixVPNBlockerWatchdog2', 'SixVPNBlockerAutostart',
  'SixVPNBlockerBootGuard', 'SixVPNBlockerOfflineGuard',
  'SixVPNBlockerElevatedMaintain', 'SixVPNBrowserGuard', 'SixVPNTier3Watchdog',
  'FocusFenseWatchdog', 'AIAccountRouterAutostart'
)
foreach ($t in $taskNames) {
  $task = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
  if (-not $task) { continue }
  $actionsText = ($task.Actions | Out-String)
  if ($hasSeparateCanonical -and $InstallDir -and ($actionsText -notmatch [regex]::Escape($InstallDir))) {
    continue
  }
  Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
}

# 3. Clean HKCU Run entries pointing into InstallDir (or all bundle entries if no separate install)
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$approvedKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
if (Test-Path -LiteralPath $runKey) {
  $props = Get-ItemProperty -LiteralPath $runKey -ErrorAction SilentlyContinue
  foreach ($valName in @('SixVPNBlocker', 'FocusFense', 'AIAccountRouter')) {
    $val = $props.$valName
    if (-not $val) { continue }
    if ($hasSeparateCanonical -and $InstallDir -and ($val -notmatch [regex]::Escape($InstallDir))) {
      continue
    }
    Remove-ItemProperty -LiteralPath $runKey -Name $valName -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $approvedKey) {
      Remove-ItemProperty -LiteralPath $approvedKey -Name $valName -ErrorAction SilentlyContinue
    }
  }
}

# 4. Optional app state cleanup (never deletes Documents\FocusFence Books)
if ($PurgeAppData -and (-not $hasSeparateCanonical)) {
  foreach ($rel in @('SixVPNBlocker', 'VintagePomodoro')) {
    $target = Join-Path $env:LOCALAPPDATA $rel
    if (Test-Path -LiteralPath $target) {
      Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

if ($RemoveBundledRouterState) {
  $svcJson = Join-Path $env:LOCALAPPDATA 'AIAccountRouter\service.json'
  $standaloneRouter = Join-Path $env:LOCALAPPDATA 'Programs\AIAccountRouter\bin\server.js'
  if ((Test-Path -LiteralPath $svcJson) -and (-not (Test-Path -LiteralPath $standaloneRouter))) {
    Remove-Item -LiteralPath $svcJson -Force -ErrorAction SilentlyContinue
  }
}

Write-Output "FocusFence bundle clean uninstall complete."
exit 0
