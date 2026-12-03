# Focus Fense Windows uninstaller.
# Run from Windows Settings > Apps or the Start Menu removal shortcut.
# App-owned data is archived before removal; protection state is cleaned first.
[CmdletBinding()]
param(
  [switch] $Elevated,
  [int] $ParentPid = 0,
  [switch] $FromTemp,
  [switch] $ConfirmRemoval,
  [string] $OperationId = '',
  [string] $RecoveryLauncherPath = '',
  [switch] $DryRun,
  [switch] $IncludeUserData
)

$ErrorActionPreference = 'Stop'
$installRoot = Join-Path $env:LOCALAPPDATA 'Programs\FocusFense'
$appDataRoot = Join-Path $env:LOCALAPPDATA 'SixVPNBlocker'
$localFocusFenseRoot = Join-Path $env:LOCALAPPDATA 'FocusFense'
$roamingFocusFenseRoot = Join-Path $env:APPDATA 'com.sixcleanroom\Focus Fense'
$programDataRoot = Join-Path $env:ProgramData 'SixVPNBlocker'
$backupRoot = Join-Path $env:USERPROFILE 'Documents\FocusFence Canonical Backups\uninstall-archives'
$operationRoot = Join-Path $env:LOCALAPPDATA 'FocusFenseUninstall'
$operationFile = Join-Path $operationRoot 'operation.json'
$firefoxProfilesRoot = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
$firefoxExtensionId = 'sixvpn-blocker@sixvpnblocker.app'
$taskNames = @(
  'SixVPNBlockerWatchdog', 'SixVPNBlockerWatchdog2', 'SixVPNBlockerAutostart',
  'SixVPNBlockerBootGuard', 'SixVPNBlockerOfflineGuard',
  'SixVPNBlockerElevatedMaintain', 'SixVPNBrowserGuard', 'SixVPNTier3Watchdog',
  'FocusFense_UnmanagedChromiumGuard', 'FocusFense_AiParityDaemon',
  'FocusFense_AIClassExemptionSync', 'FocusFense Notion Feedback Signal Listener'
)

function Get-FocusFenseScheduledTasks {
  # Enumerate before filtering so access/module errors cannot be confused with
  # an absent exact-name task by -ErrorAction SilentlyContinue.
  $allTasks = @(Get-ScheduledTask -ErrorAction Stop)
  return @($allTasks | Where-Object {
    ($taskNames -contains $_.TaskName) -or ($_.TaskName -match '^(SixVPN|FocusFense|FocusFence)')
  })
}

function Get-FocusFenseRunValueNames([string] $RunPath) {
  $key = Get-OptionalRegistryKey $RunPath
  if ($null -eq $key) { return @() }
  $matched = @()
  foreach ($name in @($key.GetValueNames())) {
    if ($name -in @('SixVPNBlocker', 'FocusFense_RustWatchdog')) {
      $matched += $name
      continue
    }
    $val = [string]$key.GetValue($name, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($val -match '(?i)(Programs\\FocusFense|focusfense_cli\\Run-Watchdog\.vbs|SixVPNBlocker)') {
      $matched += $name
    }
  }
  return @($matched | Select-Object -Unique)
}

function Get-FocusFenseActiveProcesses {
  $procs = @()
  foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
    if ($p.ProcessId -eq $PID) { continue }
    $name = [string]$p.Name
    $cmd = [string]$p.CommandLine
    $exe = [string]$p.ExecutablePath
    if ($name -match '^(FocusFense|six_clean_room|6VPNBlocker|focusfense_watchdog)(\.exe)?$' -or
        ($name -match '^(pythonw|wscript)\.exe$' -and $cmd -match '(?i)(SixVPNBlocker|FocusFense|FocusFence|Run-Watchdog\.vbs)') -or
        ($exe -and $exe.StartsWith($installRoot, [StringComparison]::OrdinalIgnoreCase))) {
      $procs += $p
    }
  }
  return @($procs)
}

function Get-FocusFenseTargetDirectories([bool] $WithUserData) {
  $programsRoot = Join-Path $env:LOCALAPPDATA 'Programs'
  $list = @(
    (Join-Path $programsRoot 'FocusFense'),
    (Join-Path $programsRoot 'SixVPNBlocker'),
    (Join-Path $programsRoot 'FocusFence-1.0.0+464'),
    $appDataRoot,
    $programDataRoot,
    $localFocusFenseRoot
  )
  if ($WithUserData) {
    $list += $roamingFocusFenseRoot
  }
  return @($list)
}

function Get-FocusFenseIfeoResidues {
  $ifeoRoot = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
  $found = @()
  foreach ($key in @(Get-ChildItem -LiteralPath $ifeoRoot -ErrorAction Stop)) {
    $registryKey = Get-Item -LiteralPath $key.PSPath -ErrorAction Stop
    $debugger = [string]$registryKey.GetValue(
      'Debugger', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($debugger -and $debugger -match '(?i)(ProgramData\\SixVPNBlocker\\(BlockedBrowserToastLauncher\.vbs|ShowBlockedBrowserToast\.ps1)|SixVPNBlocker.*BlockedBrowserToast)') {
      $found += [pscustomobject]@{
        imageName = $key.PSChildName
        registryPath = $key.PSPath
        debugger = $debugger
      }
    }
  }
  return @($found)
}

function Get-OptionalRegistryKey([string] $Path) {
  try {
    return Get-Item -LiteralPath $Path -ErrorAction Stop
  } catch {
    if ($_.CategoryInfo.Category -eq [System.Management.Automation.ErrorCategory]::ObjectNotFound) {
      return $null
    }
    throw
  }
}

function Test-Administrator {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-FileManifest([string] $Root) {
  if (-not (Test-Path -LiteralPath $Root)) { return @() }
  $resolved = Get-Item -LiteralPath $Root -Force
  if (-not $resolved.PSIsContainer) {
    return @([pscustomobject]@{
      Path = '.'
      Length = $resolved.Length
      SHA256 = (Get-FileHash -LiteralPath $resolved.FullName -Algorithm SHA256).Hash
    })
  }
  $base = $resolved.FullName.TrimEnd('\')
  return @(Get-ChildItem -LiteralPath $base -File -Recurse -Force | ForEach-Object {
    [pscustomobject]@{
      Path = $_.FullName.Substring($base.Length).TrimStart('\')
      Length = $_.Length
      SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }
  } | Sort-Object Path)
}

function Get-FocusFenseFirefoxResidues {
  if (-not (Test-Path -LiteralPath $firefoxProfilesRoot)) { return @() }
  $found = @()
  foreach ($profile in @(Get-ChildItem -LiteralPath $firefoxProfilesRoot -Directory -ErrorAction Stop)) {
    foreach ($relative in @(
      "extensions\$firefoxExtensionId.xpi",
      "extensions\$firefoxExtensionId",
      "browser-extension-data\$firefoxExtensionId"
    )) {
      $candidate = Join-Path $profile.FullName $relative
      if (Test-Path -LiteralPath $candidate) {
        $found += [pscustomobject]@{ Profile = $profile.FullName; Kind = $relative; Path = $candidate }
      }
    }
    $metadataPath = Join-Path $profile.FullName 'extensions.json'
    if (Test-Path -LiteralPath $metadataPath) {
      try {
        $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -ErrorAction Stop
      } catch {
        throw "Cannot safely inspect Firefox add-on metadata; cleanup stopped: $metadataPath"
      }
      foreach ($addon in @($metadata.addons | Where-Object { $_.id -ceq $firefoxExtensionId })) {
        $found += [pscustomobject]@{ Profile = $profile.FullName; Kind = 'extensions.json'; Path = $metadataPath }
      }
    }
  }
  return @($found | Sort-Object Profile,Kind -Unique)
}

function Set-OperationState([string] $State, [string] $Stage, [string] $Detail = '', [string] $ArchivePath = '') {
  if ([string]::IsNullOrWhiteSpace($OperationId)) { return }
  New-Item -ItemType Directory -Path $operationRoot -Force | Out-Null
  $current = @{}
  if (Test-Path -LiteralPath $operationFile) {
    try {
      $old = Get-Content -LiteralPath $operationFile -Raw | ConvertFrom-Json
      foreach ($property in $old.PSObject.Properties) { $current[$property.Name] = $property.Value }
    } catch { throw "Uninstall status record is unreadable; refusing to continue: $operationFile" }
  }
  if ($current.operationId -and $current.operationId -ne $OperationId -and
      $current.state -notin @('completed','cancelled','failed','finalizer-failed','elevation-or-launch-failed','worker-failed')) {
    throw "A different uninstall operation owns the status record: $($current.operationId)"
  }
  if ($current.operationId -and $current.operationId -ne $OperationId) { $current = @{} }
  $current.operationId = $OperationId
  $current.updatedAt = (Get-Date).ToString('o')
  if (-not [string]::IsNullOrWhiteSpace($ArchivePath)) {
    $current.archivePath = $ArchivePath
    $current.archiveVerified = $true
  }
  if ($Stage -eq 'worker-exit') {
    if ($current.state -in @('preparing','elevation-requested')) { $current.state = 'worker-failed' }
    $current.workerExit = $Detail
    $current.parentProcessId = $PID
  } else {
    $current.state = $State
    $current.stage = $Stage
    $current.detail = $Detail
    $current.processId = $PID
  }
  $temp = "$operationFile.$PID.tmp"
  $current | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
  if (Test-Path -LiteralPath $operationFile) { Move-Item -LiteralPath $temp -Destination $operationFile -Force }
  else { Move-Item -LiteralPath $temp -Destination $operationFile }
}

if ($DryRun) {
  $dryTasks = @(Get-FocusFenseScheduledTasks | ForEach-Object { "$($_.TaskName) [$($_.State)]" })
  $dryRunKeys = @()
  foreach ($rp in @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
  )) {
    foreach ($vn in @(Get-FocusFenseRunValueNames $rp)) {
      $dryRunKeys += "$rp\$vn"
    }
  }
  $dryProcs = @(Get-FocusFenseActiveProcesses | ForEach-Object { "$($_.Name) (PID $($_.ProcessId))" })
  $dryTargets = @(Get-FocusFenseTargetDirectories ([bool]$IncludeUserData))
  $dryExistingTargets = @($dryTargets | Where-Object { Test-Path -LiteralPath $_ })
  $desktopRoot = [Environment]::GetFolderPath('Desktop')
  $startMenuRoot = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
  $dryShortcuts = @(
    @(Get-ChildItem -LiteralPath $desktopRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(Focus Fense|FocusFence|6 VPN Blocker).*(\.lnk|\.bat)$' } | ForEach-Object { $_.FullName }) +
    @(Get-ChildItem -LiteralPath $startMenuRoot -Recurse -File -Filter *.lnk -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -match 'Focus Fense|FocusFence|6 VPN Blocker' } | ForEach-Object { $_.FullName })
  )
  Write-Output ("DRYRUN_TASKS ({0}): {1}" -f $dryTasks.Count, ($dryTasks -join ', '))
  Write-Output ("DRYRUN_RUN_KEYS ({0}): {1}" -f $dryRunKeys.Count, ($dryRunKeys -join ', '))
  Write-Output ("DRYRUN_PROCESSES ({0}): {1}" -f $dryProcs.Count, ($dryProcs -join ', '))
  Write-Output ("DRYRUN_SHORTCUTS ({0}): {1}" -f $dryShortcuts.Count, ($dryShortcuts -join ', '))
  Write-Output ("DRYRUN_TARGET_DIRS ({0}/{1}): {2}" -f $dryExistingTargets.Count, $dryTargets.Count, ($dryExistingTargets -join ', '))
  Write-Output ("DRYRUN_INCLUDE_USER_DATA: {0}" -f ([bool]$IncludeUserData))
  Write-Output 'DRYRUN_OK'
  exit 0
}

if (-not $FromTemp) {
  if (-not (Test-Path -LiteralPath $PSCommandPath)) { throw 'Uninstaller source is missing.' }
  if ([string]::IsNullOrWhiteSpace($OperationId)) {
    $OperationId = [guid]::NewGuid().ToString('N')
  }
  $scriptHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
  New-Item -ItemType Directory -Path $operationRoot -Force | Out-Null
  Set-OperationState 'preparing' 'copy-script' "Source SHA256 $scriptHash"
  $tempCopy = Join-Path $env:TEMP ("FocusFense-Uninstall-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
  Copy-Item -LiteralPath $PSCommandPath -Destination $tempCopy
  if ((Get-FileHash -LiteralPath $tempCopy -Algorithm SHA256).Hash -ne $scriptHash) {
    Set-OperationState 'failed' 'copy-script' 'Temporary script hash mismatch; no removal was performed.'
    throw 'Temporary uninstaller copy verification failed.'
  }
  $args = @('-NoProfile','-File', ('"{0}"' -f $tempCopy), '-FromTemp', '-ParentPid', $PID, '-OperationId', $OperationId)
  if (-not [string]::IsNullOrWhiteSpace($RecoveryLauncherPath)) {
    $args += @('-RecoveryLauncherPath', ('"{0}"' -f $RecoveryLauncherPath))
  }
  if (Test-Administrator) { $args += '-Elevated' }
  if ($ConfirmRemoval) { $args += '-ConfirmRemoval' }
  if ($IncludeUserData) { $args += '-IncludeUserData' }
  Set-OperationState 'elevation-requested' 'start-elevated-worker' 'Waiting for elevated worker result.'
  $worker = $null
  try {
    $worker = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -Verb RunAs -PassThru -Wait
    Set-OperationState $(if ($worker.ExitCode -eq 0) { 'worker-finished' } else { 'worker-failed' }) 'worker-exit' "Worker PID $($worker.Id), exit code $($worker.ExitCode)."
  } catch {
    $failure = $_.Exception.Message
    try { Set-OperationState 'elevation-or-launch-failed' 'start-elevated-worker' $failure } catch {}
    Remove-Item -LiteralPath $tempCopy -Force -ErrorAction SilentlyContinue
    throw "Uninstall did not complete. Status: $operationFile. $failure"
  }
  Remove-Item -LiteralPath $tempCopy -Force -ErrorAction SilentlyContinue
  if ($worker.ExitCode -ne 0) { throw "Elevated uninstall worker failed with exit code $($worker.ExitCode). See $operationFile" }
  return
}

if (-not (Test-Administrator)) {
  Set-OperationState 'failed' 'elevation-check' 'Worker started without administrator rights; no removal was performed.'
  throw "Elevated worker lacks administrator rights. Status: $operationFile"
}

if ($ConfirmRemoval) {
  Set-OperationState 'awaiting-confirmation' 'confirmation' 'Explicit -ConfirmRemoval argument was supplied by the invoking command.'
} else {
  Set-OperationState 'awaiting-confirmation' 'confirmation' 'Visible elevated confirmation is required.'
  $answer = Read-Host 'This removes Focus Fense protection, recovery tasks, shortcuts and app files. Type REMOVE to continue'
  if ($answer -cne 'REMOVE') { Set-OperationState 'cancelled' 'confirmation' 'User did not type REMOVE; no removal was performed.'; Write-Output "Cancelled. Nothing was removed. Status: $operationFile"; exit 0 }
}

# Capture the complete app-owned state before cleanup. The archive is a
# recovery copy; it must not be mistaken for active protection after removal.
$protectionInventory = [ordered]@{
  captureTime = (Get-Date).ToString('o')
  appData = [pscustomobject]@{ path=$appDataRoot; present=(Test-Path -LiteralPath $appDataRoot); files=@() }
  programData = [pscustomobject]@{ path=$programDataRoot; present=(Test-Path -LiteralPath $programDataRoot); files=@() }
  scheduledTasks = @()
  services = @()
  firewallRules = @()
  nrptRules = @()
  ifeoDebuggers = @(Get-FocusFenseIfeoResidues)
  hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
}
if ($protectionInventory.appData.present) { $protectionInventory.appData.files = @(Get-FileManifest $appDataRoot) }
if ($protectionInventory.programData.present) { $protectionInventory.programData.files = @(Get-FileManifest $programDataRoot) }
foreach ($task in @(Get-FocusFenseScheduledTasks)) {
  $protectionInventory.scheduledTasks += [pscustomobject]@{ name=$task.TaskName; state=[string]$task.State; actions=@($task.Actions | ForEach-Object { [pscustomobject]@{ execute=$_.Execute; arguments=$_.Arguments; workingDirectory=$_.WorkingDirectory } }) }
}
foreach ($service in @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.PathName -match '(?i)(SixVPNBlocker|FocusFense|FocusFence)' })) {
  $protectionInventory.services += [pscustomobject]@{ name=$service.Name; displayName=$service.DisplayName; state=$service.State; pathName=$service.PathName }
}
foreach ($rule in @(Get-NetFirewallRule -ErrorAction Stop | Where-Object { $_.Name -like 'SixVPN_Block_*' -or $_.DisplayName -like 'SixVPN_Block_*' })) {
  $protectionInventory.firewallRules += [pscustomobject]@{ name=$rule.Name; displayName=$rule.DisplayName; enabled=[string]$rule.Enabled; direction=[string]$rule.Direction }
}
foreach ($rule in @(Get-DnsClientNrptRule -ErrorAction Stop | Where-Object { $_.Comment -eq 'SixVPNBlocker' })) {
  $protectionInventory.nrptRules += [pscustomobject]@{ name=$rule.Name; comment=$rule.Comment }
}

# Firefox profile files are changed only while Firefox is fully closed. This
# also avoids racing a live profile database or an active extension session.
$firefoxResidues = @(Get-FocusFenseFirefoxResidues)
$firefoxProcesses = @(Get-Process -Name firefox -ErrorAction SilentlyContinue)
if ($firefoxResidues.Count -gt 0 -and $firefoxProcesses.Count -gt 0) {
  Set-OperationState 'failed' 'firefox-profile-busy' 'FocusFense add-on files are present in Firefox profiles, but Firefox is running. Close Firefox normally, then start a new uninstall operation.'
  throw "Firefox is still running; no uninstall cleanup was started. Status: $operationFile"
}
if (@($firefoxResidues | Where-Object { $_.Kind -eq 'extensions.json' }).Count -gt 0) {
  Set-OperationState 'failed' 'firefox-addon-managed' 'Firefox still has a registered FocusFense add-on. Its native add-on manager must remove it before profile files can be changed.'
  throw "A FocusFense add-on is still registered in Firefox. No uninstall cleanup was started. Status: $operationFile"
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$archive = Join-Path $backupRoot $stamp
$log = Join-Path $archive 'uninstall.log'
try {
  New-Item -ItemType Directory -Path $archive -Force | Out-Null
  Start-Transcript -LiteralPath $log -Force | Out-Null
} catch {
  Set-OperationState 'failed' 'archive-initialize' $_.Exception.Message
  throw
}
try {
  Set-OperationState 'running' 'archive' "Archive: $archive"
  $protectionInventory | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $archive 'protection-inventory.json') -Encoding UTF8
  if ((Get-Item -LiteralPath (Join-Path $archive 'protection-inventory.json')).Length -le 0) { throw 'Protection inventory archive verification failed; no cleanup was performed.' }
  # Preserve a verifiable copy of app data and the current hosts file first.
  $dataArchive = Join-Path $archive 'SixVPNBlocker'
  if (Test-Path -LiteralPath $appDataRoot) {
    Copy-Item -LiteralPath $appDataRoot -Destination $dataArchive -Recurse -Force
    $sourceManifest = @(Get-FileManifest $appDataRoot)
    $copyManifest = @(Get-FileManifest $dataArchive)
    $sourceJson = ConvertTo-Json -InputObject $sourceManifest -Depth 4 -Compress
    $copyJson = ConvertTo-Json -InputObject $copyManifest -Depth 4 -Compress
    if ($sourceJson -cne $copyJson) { throw 'App data backup verification failed; no removal was performed.' }
    $sourceManifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $archive 'appdata-manifest.json') -Encoding UTF8
  }
  if (Test-Path -LiteralPath $programDataRoot) {
    $pdArchive = Join-Path $archive 'ProgramData-SixVPNBlocker'
    Copy-Item -LiteralPath $programDataRoot -Destination $pdArchive -Recurse -Force
    $pdManifest = @(Get-FileManifest $programDataRoot)
    $pdCopyManifest = @(Get-FileManifest $pdArchive)
    if ((ConvertTo-Json -InputObject $pdManifest -Depth 4 -Compress) -cne
        (ConvertTo-Json -InputObject $pdCopyManifest -Depth 4 -Compress)) {
      throw 'ProgramData backup verification failed; no removal was performed.'
    }
    $pdManifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $archive 'programdata-manifest.json') -Encoding UTF8
  }
  if (Test-Path -LiteralPath $localFocusFenseRoot) {
    $lfArchive = Join-Path $archive 'Local-FocusFense'
    Copy-Item -LiteralPath $localFocusFenseRoot -Destination $lfArchive -Recurse -Force
    $lfManifest = @(Get-FileManifest $localFocusFenseRoot)
    $lfCopyManifest = @(Get-FileManifest $lfArchive)
    if ((ConvertTo-Json -InputObject $lfManifest -Depth 4 -Compress) -cne
        (ConvertTo-Json -InputObject $lfCopyManifest -Depth 4 -Compress)) {
      throw 'Local FocusFense backup verification failed; no removal was performed.'
    }
    $lfManifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $archive 'local-focusfense-manifest.json') -Encoding UTF8
  }
  $firefoxExtensionArchive = Join-Path $archive 'FirefoxExtensions'
  $firefoxExtensionManifest = @()
  foreach ($residue in $firefoxResidues) {
    if ($residue.Kind -eq 'extensions.json') { continue }
    $relativeProfile = Split-Path -Leaf $residue.Profile
    $relativeKind = $residue.Kind -replace '[\\/]', '_'
    $destination = Join-Path (Join-Path $firefoxExtensionArchive $relativeProfile) $relativeKind
    New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
    if ((Get-Item -LiteralPath $residue.Path).PSIsContainer) {
      Copy-Item -LiteralPath $residue.Path -Destination $destination -Recurse -Force -ErrorAction Stop
    } else {
      Copy-Item -LiteralPath $residue.Path -Destination $destination -Force -ErrorAction Stop
    }
    $sourceManifest = @(Get-FileManifest $residue.Path)
    $copyManifest = @(Get-FileManifest $destination)
    if ((ConvertTo-Json -InputObject $sourceManifest -Depth 4 -Compress) -cne
        (ConvertTo-Json -InputObject $copyManifest -Depth 4 -Compress)) {
      throw "Firefox FocusFense extension archive verification failed; no profile cleanup was performed: $($residue.Path)"
    }
    $firefoxExtensionManifest += [pscustomobject]@{
      Profile = $relativeProfile
      Kind = $residue.Kind
      Source = $residue.Path
      Archive = $destination
      Files = $sourceManifest
    }
  }
  if ($firefoxExtensionManifest.Count -gt 0) {
    $firefoxExtensionManifest | ConvertTo-Json -Depth 8 |
      Set-Content -LiteralPath (Join-Path $archive 'firefox-extension-manifest.json') -Encoding UTF8
  }
  $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
  if (Test-Path -LiteralPath $hostsPath) { Copy-Item -LiteralPath $hostsPath -Destination (Join-Path $archive 'hosts.before') -Force }
  if (Test-Path -LiteralPath $hostsPath) {
    $hostsArchive = Join-Path $archive 'hosts.before'
    if (-not (Test-Path -LiteralPath $hostsArchive) -or
        (Get-FileHash -LiteralPath $hostsArchive -Algorithm SHA256).Hash -ne
        (Get-FileHash -LiteralPath $hostsPath -Algorithm SHA256).Hash) {
      throw 'Hosts-file archive verification failed; no removal was performed.'
    }
  }

  # Remove only stale exact-ID Firefox files after verifying that the native
  # add-on manager no longer lists the extension in any profile.
  $firefoxProcesses = @(Get-Process -Name firefox -ErrorAction SilentlyContinue)
  if ($firefoxResidues.Count -gt 0 -and $firefoxProcesses.Count -gt 0) {
    throw 'Firefox started during uninstall; refusing to mutate its live profiles.'
  }
  foreach ($residue in $firefoxResidues) {
    if ($residue.Kind -eq 'extensions.json') { continue }
    if (Test-Path -LiteralPath $residue.Path) {
      Remove-Item -LiteralPath $residue.Path -Recurse -Force -ErrorAction Stop
    }
  }
  $desktopRoot = [Environment]::GetFolderPath('Desktop')
  $desktopArchive = Join-Path $archive 'Desktop'
  New-Item -ItemType Directory -Path $desktopArchive -Force | Out-Null
  $desktopArtifacts = @(Get-ChildItem -LiteralPath $desktopRoot -File -ErrorAction SilentlyContinue | Where-Object {
    $_.Name -match '^(Focus Fense|FocusFence|6 VPN Blocker).*(\.lnk|\.bat)$'
  })
  foreach ($file in $desktopArtifacts) { Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $desktopArchive $file.Name) -Force }
  foreach ($file in $desktopArtifacts) {
    $copy = Join-Path $desktopArchive $file.Name
    if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash) {
      throw 'Desktop shortcut/script backup verification failed; no removal was performed.'
    }
  }

  Set-OperationState 'running' 'archive-verified' 'Preservation archive file copies and manifests were verified.' $archive

  # Quiesce exact FocusFense restart sources before touching protection policy.
  $taskArchive = Join-Path $archive 'scheduled-tasks'
  New-Item -ItemType Directory -Path $taskArchive -Force | Out-Null
  foreach ($task in @(Get-FocusFenseScheduledTasks)) {
    $name = $task.TaskName
    if ($task) {
      $taskXml = Export-ScheduledTask -TaskName $name -ErrorAction Stop
      if ([string]::IsNullOrWhiteSpace($taskXml)) { throw "Scheduled-task archive is empty for $name; protection cleanup was not started." }
      $taskXmlPath = Join-Path $taskArchive "$name.xml"
      $taskXml | Set-Content -LiteralPath $taskXmlPath -Encoding UTF8
      if ((Get-Item -LiteralPath $taskXmlPath).Length -le 0) { throw "Scheduled-task archive verification failed for $name." }
      if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $name -ErrorAction Stop }
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
    }
  }
  foreach ($process in @(Get-Process -Name FocusFense -ErrorAction SilentlyContinue)) {
    $processPath = $null
    try { $processPath = $process.Path } catch {}
    if ($processPath -and $processPath.StartsWith($installRoot,[StringComparison]::OrdinalIgnoreCase)) {
      try { [void]$process.CloseMainWindow() } catch {}
      Wait-Process -Id $process.Id -Timeout 15 -ErrorAction SilentlyContinue
      if (Get-Process -Id $process.Id -ErrorAction SilentlyContinue) {
        throw "FocusFense PID $($process.Id) did not exit after a normal close request. Uninstall stopped before policy/data deletion; close the app and retry."
      }
    }
  }
  foreach ($proc in @(Get-FocusFenseActiveProcesses)) {
    if ($proc.Name -notmatch '^FocusFense(\.exe)?$') {
      Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    }
  }

  # Remove only Focus Fense's managed hosts block and leave other host entries intact.
  Set-OperationState 'running' 'protection-cleanup' 'Removing app-owned protection entries and registrations.'
  if (Test-Path -LiteralPath $hostsPath) {
    $hostsText = [IO.File]::ReadAllText($hostsPath)
    $start = '# === 6 VPN Blocker BEGIN (managed) ==='
    $end = '# === 6 VPN Blocker END (managed) ==='
    $i = $hostsText.IndexOf($start, [StringComparison]::Ordinal)
    $j = $hostsText.IndexOf($end, [StringComparison]::Ordinal)
    if ($i -ge 0 -and $j -gt $i) {
      $j += $end.Length
      $hostsText = $hostsText.Remove($i, $j - $i).TrimEnd() + [Environment]::NewLine
      [IO.File]::WriteAllText($hostsPath, $hostsText, [Text.UTF8Encoding]::new($false))
      $hostsText = [IO.File]::ReadAllText($hostsPath)
      & "$env:SystemRoot\System32\ipconfig.exe" /flushdns | Out-Null
      & "$env:SystemRoot\System32\icacls.exe" $hostsPath /reset /c | Out-Null
      if ($LASTEXITCODE -ne 0) { throw 'Hosts protection ACL could not be restored.' }
    } elseif ($i -ge 0 -or $j -ge 0) { throw 'Hosts protection markers are malformed; refusing broad edits.' }
    if ($hostsText.Contains('# === 6 VPN Blocker BEGIN (managed) ===') -or
        $hostsText.Contains('# === 6 VPN Blocker END (managed) ===')) {
      throw 'Hosts protection markers are malformed or remain; cleanup stopped.'
    }
  }

  # Stop the app's DNS sink, restore adapters from its own backup and remove its NRPT rules.
  foreach ($pidName in @('dns_sink.pid','dns_sink_tcp.pid')) {
    $pidPath = Join-Path $programDataRoot $pidName
    if (Test-Path -LiteralPath $pidPath) {
      $pidText = (Get-Content -LiteralPath $pidPath -Raw -ErrorAction Stop).Trim()
      if ($pidText -match '^\d+$') {
        $sink = Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$pidText)" -ErrorAction Stop
        if ($sink) {
          if ([string]::IsNullOrWhiteSpace([string]$sink.ExecutablePath)) { throw "Cannot verify DNS sink executable ownership for PID $pidText." }
          if ($sink.ExecutablePath.StartsWith($programDataRoot,[StringComparison]::OrdinalIgnoreCase)) {
            Stop-Process -Id ([int]$pidText) -Force -ErrorAction Stop
            Wait-Process -Id ([int]$pidText) -Timeout 5 -ErrorAction SilentlyContinue
            if (Get-Process -Id ([int]$pidText) -ErrorAction SilentlyContinue) { throw "FocusFense DNS sink did not stop: PID $pidText" }
          }
        }
      }
      Remove-Item -LiteralPath $pidPath -Force -ErrorAction Stop
    }
  }
  $dnsBackup = Join-Path $programDataRoot 'dns_adapter_backup.txt'
  if (Test-Path -LiteralPath $dnsBackup) {
    Get-Content -LiteralPath $dnsBackup -Encoding UTF8 | ForEach-Object {
      $parts = $_ -split '\|', 2
      if ($parts.Count -lt 2) { return }
      if ([string]::IsNullOrWhiteSpace($parts[1])) {
        Set-DnsClientServerAddress -InterfaceAlias $parts[0] -ResetServerAddresses -ErrorAction Stop
      } else {
        $addresses = @($parts[1] -split ',' | Where-Object { $_ -match '\S' })
        if ($addresses.Count) { Set-DnsClientServerAddress -InterfaceAlias $parts[0] -ServerAddresses $addresses -ErrorAction Stop }
      }
    }
  }
  Get-DnsClientNrptRule -ErrorAction Stop | Where-Object { $_.Comment -eq 'SixVPNBlocker' } |
    ForEach-Object { Remove-DnsClientNrptRule -Name $_.Name -Force -ErrorAction Stop }
  Set-Service -Name Dnscache -StartupType Automatic -ErrorAction Stop
  Start-Service -Name Dnscache -ErrorAction Stop
  & "$env:SystemRoot\System32\ipconfig.exe" /flushdns | Out-Null
  if (@(Get-DnsClientNrptRule -ErrorAction Stop | Where-Object { $_.Comment -eq 'SixVPNBlocker' }).Count -gt 0) {
    throw 'FocusFense NRPT rules remain after cleanup.'
  }
  foreach ($pidName in @('dns_sink.pid','dns_sink_tcp.pid')) {
    if (Test-Path -LiteralPath (Join-Path $programDataRoot $pidName)) { throw "FocusFense DNS sink receipt remains: $pidName" }
  }

  # Remove app-owned firewall rules only.
  Get-NetFirewallRule -ErrorAction Stop | Where-Object {
    $_.Name -like 'SixVPN_Block_*' -or $_.DisplayName -like 'SixVPN_Block_*'
  } | Remove-NetFirewallRule -ErrorAction Stop
  if (@(Get-NetFirewallRule -ErrorAction Stop | Where-Object {
    $_.Name -like 'SixVPN_Block_*' -or $_.DisplayName -like 'SixVPN_Block_*'
  }).Count -gt 0) { throw 'FocusFense firewall rules remain after cleanup.' }

  # Restore Firefox user.js managed region and install-level policies only when
  # the FocusFense ownership markers prove the file is ours.
  $profilesRoot = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
  if (Test-Path -LiteralPath $profilesRoot) {
    Get-ChildItem -LiteralPath $profilesRoot -Directory -ErrorAction Stop | ForEach-Object {
      $userJs = Join-Path $_.FullName 'user.js'
      if (-not (Test-Path -LiteralPath $userJs)) { return }
      $bytes = [IO.File]::ReadAllBytes($userJs)
      $encoding = [Text.Encoding]::GetEncoding(28591)
      $text = $encoding.GetString($bytes)
      $begin = '// === FocusFense managed network prefs BEGIN ==='
      $finish = '// === FocusFense managed network prefs END ==='
      $a = $text.IndexOf($begin,[StringComparison]::Ordinal)
      $b = $text.IndexOf($finish,[StringComparison]::Ordinal)
      if ($a -ge 0 -and $b -gt $a) {
        $left = $text.LastIndexOf("`n",$a)
        if ($left -lt 0) { $left = 0 } else { $left++ }
        $right = $text.IndexOf("`n",$b)
        if ($right -lt 0) { $right = $text.Length } else { $right++ }
        $text = $text.Remove($left,$right-$left)
        [IO.File]::WriteAllBytes($userJs,$encoding.GetBytes($text))
      } elseif ($a -ge 0 -or $b -ge 0) { throw "Firefox managed prefs region is malformed: $userJs" }
    }
  }
  $pf86 = ${env:ProgramFiles(x86)}
  $firefoxDists = @((Join-Path $env:ProgramFiles 'Mozilla Firefox\distribution'),(Join-Path $pf86 'Mozilla Firefox\distribution'))
  foreach ($dist in $firefoxDists) {
    $dest = Join-Path $dist 'policies.json'
    $backup = $dest + '.focusfense-backup'
    $created = $dest + '.focusfense-created'
    if (Test-Path -LiteralPath $backup) {
      Copy-Item -LiteralPath $backup -Destination $dest -Force -ErrorAction Stop
      Remove-Item -LiteralPath $backup -Force -ErrorAction Stop
      Remove-Item -LiteralPath $created -Force -ErrorAction SilentlyContinue
    } elseif (Test-Path -LiteralPath $created) {
      $expected = [IO.File]::ReadAllText($created).Trim()
      $actual = if (Test-Path -LiteralPath $dest) { (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash } else { '' }
      if ($expected -and $expected -ne 'pending' -and $expected -eq $actual) { Remove-Item -LiteralPath $dest -Force -ErrorAction Stop }
      Remove-Item -LiteralPath $created -Force -ErrorAction Stop
    }
  }

  # Restore Opera's previously backed up policy files. When FocusFense created
  # the file itself, its adjacent pattern receipt bounds surgical removal.
  foreach ($profile in @('Opera Stable','Opera GX Stable')) {
    $dir = Join-Path (Join-Path $env:APPDATA "Opera Software\$profile") 'policies\managed'
    $dest = Join-Path $dir 'policies.json'
    $backup = $dest + '.focusfense-backup'
    $receipt = $dest + '.focusfense-patterns.json'
    if (Test-Path -LiteralPath $backup) {
      Copy-Item -LiteralPath $backup -Destination $dest -Force -ErrorAction Stop
      Remove-Item -LiteralPath $backup -Force -ErrorAction Stop
      Remove-Item -LiteralPath $receipt -Force -ErrorAction SilentlyContinue
    } elseif ((Test-Path -LiteralPath $receipt) -and (Test-Path -LiteralPath $dest)) {
      $patterns = @(Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json)
      $body = Get-Content -LiteralPath $dest -Raw | ConvertFrom-Json
      if ($body -isnot [pscustomobject]) { throw "Opera policy is not a JSON object: $dest" }
      if ($body.URLBlocklist -is [array]) {
        $keep = @($body.URLBlocklist | Where-Object { $_ -isnot [string] -or $patterns -cnotcontains $_ })
        if ($keep.Count) { $body.URLBlocklist = $keep } else { $body.PSObject.Properties.Remove('URLBlocklist') }
      }
      if ($body.ExtensionSettings -is [pscustomobject]) {
        $body.ExtensionSettings.PSObject.Properties.Remove('popjkofklmidngceakpcokopghehjngo')
        if ($body.ExtensionSettings.PSObject.Properties.Count -eq 0) { $body.PSObject.Properties.Remove('ExtensionSettings') }
      }
      foreach ($name in @('BuiltInDnsClientEnabled','DnsOverHttpsMode','IncognitoModeAvailability')) {
        if (($name -eq 'BuiltInDnsClientEnabled' -and $body.$name -ceq $false) -or
            ($name -eq 'DnsOverHttpsMode' -and $body.$name -ceq 'off') -or
            ($name -eq 'IncognitoModeAvailability' -and $body.$name -ceq 1)) { $body.PSObject.Properties.Remove($name) }
      }
      [IO.File]::WriteAllText($dest,(ConvertTo-Json -InputObject $body -Depth 30),[Text.UTF8Encoding]::new($false))
      Remove-Item -LiteralPath $receipt -Force -ErrorAction Stop
      if ($body.PSObject.Properties.Count -eq 0) { Remove-Item -LiteralPath $dest -Force -ErrorAction Stop }
    }
  }

  # Chrome/Edge machine policy files contain only FocusFense's generated
  # fields when their shape matches our exact generator; preserve other keys.
  foreach ($dir in @(
    (Join-Path $env:ProgramFiles 'Google\Chrome\Application\policies\managed'),
    (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\policies\managed'),
    (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\policies\managed'),
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\policies\managed')
  )) {
    $policyFile = Join-Path $dir 'policies.json'
    if (-not (Test-Path -LiteralPath $policyFile)) { continue }
    $body = Get-Content -LiteralPath $policyFile -Raw | ConvertFrom-Json
    if ($body -isnot [pscustomobject]) { throw "Managed browser policy is not valid JSON: $policyFile" }
    if ($body.DnsOverHttpsMode -ceq 'off') { $body.PSObject.Properties.Remove('DnsOverHttpsMode') }
    if ($body.BuiltInDnsClientEnabled -ceq $false) { $body.PSObject.Properties.Remove('BuiltInDnsClientEnabled') }
    if ($body.URLBlocklist -is [array]) { $body.PSObject.Properties.Remove('URLBlocklist') }
    if ($body.PSObject.Properties.Count -eq 0) {
      Remove-Item -LiteralPath $policyFile -Force -ErrorAction Stop
    } else {
      [IO.File]::WriteAllText($policyFile,(ConvertTo-Json -InputObject $body -Depth 30),[Text.UTF8Encoding]::new($false))
    }
  }

  # Remove only IFEO Debugger values that point to FocusFense's own toast.
  foreach ($residue in @(Get-FocusFenseIfeoResidues)) {
    Remove-ItemProperty -LiteralPath $residue.registryPath -Name Debugger -ErrorAction Stop
  }

  # Restore policy values from app ownership journals. Never delete an entire
  # browser policy key: it may contain unrelated user/admin settings.
  $policyState = Join-Path $env:LOCALAPPDATA 'SixVPNBlocker'
  $ownedListJournal = Join-Path $policyState 'owned_browser_lists_v1.json'
  $ownedPacJournal = Join-Path $policyState 'owned_pac_values_v1.json'
  $ownedDnsJournal = Join-Path $policyState 'owned_elevated_dns_v1.json'
  $ownedHardeningJournal = Join-Path $policyState 'owned_browser_hardening_v1.json'
  $ownedAllowlistJournal = Join-Path $policyState 'owned_url_allowlist_v1.json'
  $policyRoots = @(
    'HKCU:\SOFTWARE\Policies\Google\Chrome','HKLM:\SOFTWARE\Policies\Google\Chrome',
    'HKCU:\SOFTWARE\Policies\Microsoft\Edge','HKLM:\SOFTWARE\Policies\Microsoft\Edge',
    'HKCU:\SOFTWARE\Policies\Microsoft\EdgeBeta','HKLM:\SOFTWARE\Policies\Microsoft\EdgeBeta',
    'HKCU:\SOFTWARE\Policies\Microsoft\EdgeDev','HKLM:\SOFTWARE\Policies\Microsoft\EdgeDev',
    'HKCU:\SOFTWARE\Policies\Chromium','HKLM:\SOFTWARE\Policies\Chromium',
    'HKCU:\SOFTWARE\Policies\Mozilla\Firefox','HKLM:\SOFTWARE\Policies\Mozilla\Firefox',
    'HKCU:\SOFTWARE\Policies\NAVER\Whale','HKLM:\SOFTWARE\Policies\NAVER\Whale',
    'HKCU:\SOFTWARE\Policies\BraveSoftware\Brave-Browser','HKLM:\SOFTWARE\Policies\BraveSoftware\Brave-Browser',
    'HKCU:\SOFTWARE\Policies\Vivaldi','HKLM:\SOFTWARE\Policies\Vivaldi',
    'HKCU:\SOFTWARE\Policies\TheBrowserCompany\Arc','HKLM:\SOFTWARE\Policies\TheBrowserCompany\Arc',
    'HKCU:\SOFTWARE\Policies\Opera Software\Opera Stable','HKLM:\SOFTWARE\Policies\Opera Software\Opera Stable',
    'HKCU:\SOFTWARE\Policies\Opera Software\Opera GX','HKLM:\SOFTWARE\Policies\Opera Software\Opera GX',
    'HKCU:\SOFTWARE\Policies\Opera Software\Opera GX Stable','HKLM:\SOFTWARE\Policies\Opera Software\Opera GX Stable'
  )
  $listRoots = @($policyRoots | ForEach-Object { Join-Path $_ 'URLBlocklist'; Join-Path $_ 'WebsiteFilter\Block' })
  $listKeyAllow = @{}
  foreach ($root in $listRoots) {
    $native = $root -replace '^HKCU:', ('Registry::HKEY_USERS\' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) -replace '^HKLM:', 'Registry::HKEY_LOCAL_MACHINE'
    $listKeyAllow[$native.ToLowerInvariant()] = $true
  }
  if (Test-Path -LiteralPath $ownedListJournal) {
    $doc = Get-Content -LiteralPath $ownedListJournal -Raw | ConvertFrom-Json
    if ($doc.schema -ne 1 -or $null -eq $doc.entries) { throw 'Invalid browser-list ownership journal; protection cleanup stopped.' }
    foreach ($entry in @($doc.entries)) {
      $key = ([string]$entry.key -replace '^Registry::HKEY_USERS\\S-1-5-\d+(?:-\d+)+\\', 'HKCU:\')
      if ($key -notmatch '\\(?:URLBlocklist|WebsiteFilter\\Block)$' -or
          $entry.name -notmatch '^\d+$' -or $entry.value -isnot [string]) { throw 'Invalid browser-list ownership record; cleanup stopped.' }
      $native = $key -replace '^HKCU:', ('Registry::HKEY_USERS\' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) -replace '^HKLM:', 'Registry::HKEY_LOCAL_MACHINE'
      if (-not $listKeyAllow.ContainsKey($native.ToLowerInvariant())) { throw 'Browser-list journal target is outside FocusFense policy roots.' }
      if (Test-Path -LiteralPath $native) {
        $item = Get-Item -LiteralPath $native
        if ($item.GetValueNames() -contains [string]$entry.name -and
            $item.GetValue([string]$entry.name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) -ceq [string]$entry.value) {
          Remove-ItemProperty -LiteralPath $native -Name ([string]$entry.name) -ErrorAction Stop
        }
      }
    }
    Remove-Item -LiteralPath $ownedListJournal -Force -ErrorAction Stop
  }

  # Older batch writers predate the ownership journal. Their exact generated
  # list is persisted beside the app; remove those values plus known legacy
  # sentinels, while retaining any unrelated values in the same policy key.
  $legacyPatterns = @('<*>','*://youtube.com/*','*://*.youtube.com/*','*://youtu.be/*','[*.]blocked-test.example','[*.]wang004.com')
  foreach ($patternsFile in @(
    (Join-Path $env:LOCALAPPDATA 'SixVPNBlocker\policy_batch\url_blocklist_chromium_list.txt'),
    (Join-Path $env:LOCALAPPDATA 'SixVPNBlocker\policy_batch\url_blocklist_chromium_full.txt'),
    (Join-Path $env:ProgramData 'SixVPNBlocker\url_blocklist_chromium_list.txt'),
    (Join-Path $env:ProgramData 'SixVPNBlocker\url_blocklist_chromium_full.txt')
  )) {
    if (Test-Path -LiteralPath $patternsFile) { $legacyPatterns += @(Get-Content -LiteralPath $patternsFile -Encoding UTF8 | Where-Object { $_ -is [string] -and $_.Length -gt 0 }) }
  }
  $legacyPatternSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($pattern in $legacyPatterns) { [void]$legacyPatternSet.Add([string]$pattern) }
  foreach ($root in $policyRoots) {
    $listKey = Join-Path $root 'URLBlocklist'
    if (-not (Test-Path -LiteralPath $listKey)) { continue }
    $item = Get-Item -LiteralPath $listKey
    foreach ($name in @($item.GetValueNames() | Where-Object { $_ -match '^\d+$' })) {
      $value = [string]$item.GetValue($name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      if ($legacyPatternSet.Contains($value)) { Remove-ItemProperty -LiteralPath $listKey -Name $name -ErrorAction Stop }
    }
  }

  # PAC, proxy and DNS scalar journals restore their typed pre-FocusFense value.
  $pacSpecs = @()
  $pacNames = @('AutoConfigURL','ProxyMode','ProxyPacUrl','BuiltInDnsClientEnabled','DnsOverHttpsMode',
    'IncognitoModeAvailability','InPrivateModeAvailability','QuicAllowed','BrowserSwitcherEnabled','InternetExplorerIntegrationLevel','DisablePrivateBrowsing')
  $internetKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  foreach ($name in @('AutoConfigURL')) { $pacSpecs += [pscustomobject]@{key=$internetKey;name=$name} }
  foreach ($root in $policyRoots) { foreach ($name in $pacNames) { $pacSpecs += [pscustomobject]@{key=$root;name=$name} } }
  foreach ($journal in @($ownedPacJournal,$ownedDnsJournal,$ownedHardeningJournal)) {
    if (-not (Test-Path -LiteralPath $journal)) { continue }
    $doc = Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json
    if ($doc.schema -ne 1 -or $null -eq $doc.entries) { throw "Invalid PAC/DNS ownership journal: $journal" }
    foreach ($entry in @($doc.entries)) {
      $key = [string]$entry.key -replace ('^Registry::HKEY_USERS\\' + [regex]::Escape([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) + '\\'), 'HKCU:\'
      $spec = @($pacSpecs | Where-Object { $_.key -ieq $key -and $_.name -ceq [string]$entry.name })
      if ($spec.Count -ne 1 -or $entry.before.exists -isnot [bool] -or $entry.after.exists -cne $true -or
          $entry.after.kind -notin @('String','ExpandString','DWord','QWord') -or
          ($entry.before.exists -and ($entry.before.kind -notin @('String','ExpandString','DWord','QWord') -or $null -eq $entry.before.value))) {
        throw "Invalid PAC/DNS ownership record: $journal"
      }
      if (-not (Test-Path -LiteralPath $key)) { $current = @{exists=$false} }
      else {
        $item = Get-Item -LiteralPath $key
        if ($item.GetValueNames() -inotcontains [string]$entry.name) { $current = @{exists=$false} }
        else { $current = @{exists=$true;kind=$item.GetValueKind([string]$entry.name).ToString();value=[string]$item.GetValue([string]$entry.name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)} }
      }
      $matchesAfter = $current.exists -and $current.kind -ceq $entry.after.kind -and [string]$current.value -ceq [string]$entry.after.value
      $matchesPending = $null -ne $entry.pendingPrevious -and $entry.pendingPrevious.exists -and $current.exists -and $current.kind -ceq $entry.pendingPrevious.kind -and [string]$current.value -ceq [string]$entry.pendingPrevious.value
      if ($matchesAfter -or $matchesPending) {
        if ($entry.before.exists) {
          if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
          $restoreValue = $entry.before.value
          if ($entry.before.kind -ceq 'DWord') { $restoreValue = [int]$restoreValue }
          elseif ($entry.before.kind -ceq 'QWord') { $restoreValue = [long]$restoreValue }
          Set-ItemProperty -LiteralPath $key -Name ([string]$entry.name) -Value $restoreValue -Type ([string]$entry.before.kind) -ErrorAction Stop
        } elseif ($current.exists) { Remove-ItemProperty -LiteralPath $key -Name ([string]$entry.name) -ErrorAction Stop }
      }
    }
    Remove-Item -LiteralPath $journal -Force -ErrorAction Stop
  }

  # Old releases had no typed journal; remove only their exact app PAC URI.
  $legacyPacUris = @(
    [Uri]::new((Join-Path $appDataRoot 'sixvpn_block.pac')).AbsoluteUri,
    [Uri]::new((Join-Path $programDataRoot 'sixvpn_block.pac')).AbsoluteUri
  )
  foreach ($root in $policyRoots) {
    $settingsKey = Get-OptionalRegistryKey $root
    if ($null -ne $settingsKey) {
      $proxyPac = [string]$settingsKey.GetValue('ProxyPacUrl',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      $proxyMode = [string]$settingsKey.GetValue('ProxyMode',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      if ($legacyPacUris -icontains $proxyPac) {
        Remove-ItemProperty -LiteralPath $root -Name ProxyPacUrl -ErrorAction Stop
        if ($proxyMode -ceq 'pac_script') { Remove-ItemProperty -LiteralPath $root -Name ProxyMode -ErrorAction Stop }
      }
    }
  }
  $internetSettingsKey = Get-OptionalRegistryKey $internetKey
  $internetPac = if ($null -ne $internetSettingsKey) { [string]$internetSettingsKey.GetValue('AutoConfigURL',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } else { '' }
  if ($legacyPacUris -icontains $internetPac) {
    Remove-ItemProperty -LiteralPath $internetKey -Name AutoConfigURL -ErrorAction Stop
  }

  # Remove only FocusFense extension IDs from enterprise force-install lists
  # and ExtensionSettings; retain every other extension/admin policy entry.
  $ffExtensionIds = @('popjkofklmidngceakpcokopghehjngo','lkmhfebcfeabdfednkliegbincbkidba','bhljnpgggfgojcahcbphhdbmbibkcmom','bkhjcoegbppfcgfakokcbcddcaepkodn')
  foreach ($root in $policyRoots) {
    $forceKey = Join-Path $root 'ExtensionInstallForcelist'
    $item = Get-OptionalRegistryKey $forceKey
    if ($null -ne $item) {
      foreach ($name in @($item.GetValueNames() | Where-Object { $_ -match '^\d+$' })) {
        $value = [string]$item.GetValue($name)
        if (@($ffExtensionIds | Where-Object { $value -match ('^' + [regex]::Escape($_) + ',') }).Count -gt 0) {
          Remove-ItemProperty -LiteralPath $forceKey -Name $name -ErrorAction Stop
        }
      }
    }
    $policyKey = Get-OptionalRegistryKey $root
    if ($null -ne $policyKey -and $policyKey.GetValueNames() -contains 'ExtensionSettings') {
      $rawSettings = [string]$policyKey.GetValue('ExtensionSettings',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      if (-not [string]::IsNullOrWhiteSpace($rawSettings)) {
        try { $settings = ConvertFrom-Json -InputObject ([string]$rawSettings) -ErrorAction Stop }
        catch { throw "Cannot safely inspect ExtensionSettings at $root; cleanup stopped." }
        $changed = $false
        foreach ($id in $ffExtensionIds) {
          if ($settings.PSObject.Properties.Name -contains $id) { $settings.PSObject.Properties.Remove($id); $changed = $true }
        }
        if ($changed) { Set-ItemProperty -LiteralPath $root -Name ExtensionSettings -Value (ConvertTo-Json -InputObject $settings -Depth 30 -Compress) -Type String -ErrorAction Stop }
      }
    }
  }
  if (Test-Path -LiteralPath $ownedAllowlistJournal) {
    $doc = Get-Content -LiteralPath $ownedAllowlistJournal -Raw | ConvertFrom-Json
    if ($doc.schema -ne 1 -or $null -eq $doc.entries) { throw 'Invalid URLAllowlist ownership journal.' }
    $allowlistKeys = @($policyRoots | Where-Object { $_ -like 'HKCU:*' } | ForEach-Object { Join-Path $_ 'URLAllowlist'; if ($_ -like '*\Mozilla\Firefox') { Join-Path $_ 'WebsiteFilter\Exceptions' } })
    foreach ($entry in @($doc.entries)) {
      if ($entry.name -notmatch '^\d+$' -or $entry.value -isnot [string] -or $entry.kind -notin @('String','ExpandString') -or
          $allowlistKeys -inotcontains [string]$entry.key) { throw 'Invalid URLAllowlist ownership record.' }
      if (Test-Path -LiteralPath $entry.key) {
        $item = Get-Item -LiteralPath $entry.key
        if ($item.GetValueNames() -notcontains [string]$entry.name) {
          New-ItemProperty -LiteralPath $entry.key -Name ([string]$entry.name) -Value ([string]$entry.value) -PropertyType ([string]$entry.kind) -Force -ErrorAction Stop | Out-Null
        }
      } else {
        New-Item -Path $entry.key -Force | Out-Null
        New-ItemProperty -LiteralPath $entry.key -Name ([string]$entry.name) -Value ([string]$entry.value) -PropertyType ([string]$entry.kind) -Force -ErrorAction Stop | Out-Null
      }
    }
    Remove-Item -LiteralPath $ownedAllowlistJournal -Force -ErrorAction Stop
  }

  # Remove machine-wide and user autostart values and verify both hives.
  $machineRunPath = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
  $machineRun = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($machineRunPath,$true)
  if (-not $machineRun) { throw 'Cannot open HKLM FocusFense autostart key for removal and verification.' }
  try {
    foreach ($valName in @(Get-FocusFenseRunValueNames 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
      $machineRun.DeleteValue($valName, $false)
    }
  } finally { $machineRun.Close() }
  foreach ($runPath in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run','HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run')) {
    foreach ($valName in @(Get-FocusFenseRunValueNames $runPath)) {
      Remove-ItemProperty -LiteralPath $runPath -Name $valName -ErrorAction Stop
    }
  }

  # Task definitions are exported before removal so they can be restored if needed.
  $taskArchive = Join-Path $archive 'scheduled-tasks'
  New-Item -ItemType Directory -Path $taskArchive -Force | Out-Null
  foreach ($task in @(Get-FocusFenseScheduledTasks)) {
    $name = $task.TaskName
    if ($task) {
      $taskXml = Export-ScheduledTask -TaskName $name -ErrorAction Stop
      $taskXmlPath = Join-Path $taskArchive "$name.xml"
      if ([string]::IsNullOrWhiteSpace($taskXml)) { throw "Scheduled-task archive is empty for $name; no removal was performed." }
      $taskXml | Set-Content -LiteralPath $taskXmlPath -Encoding UTF8
      if (-not (Test-Path -LiteralPath $taskXmlPath) -or (Get-Item -LiteralPath $taskXmlPath).Length -le 0) {
        throw "Scheduled-task archive verification failed for $name; no removal was performed."
      }
      if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue }
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
    }
  }
  $remainingTasks = @(Get-FocusFenseScheduledTasks)
  if ($remainingTasks.Count -gt 0) { throw ('FocusFense scheduled tasks remain: ' + ($remainingTasks -join ', ')) }
  Write-Output ("REMAINING_TASKS={0}" -f $remainingTasks.Count)
  $remainingRunValues = @()
  foreach ($runPath in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run','HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
    foreach ($valName in @(Get-FocusFenseRunValueNames $runPath)) {
      $remainingRunValues += "$runPath\$valName"
    }
  }
  if ($remainingRunValues.Count -gt 0) {
    throw ("FocusFense autostart value remains: " + ($remainingRunValues -join ', '))
  }
  Write-Output ("REMAINING_RUN_KEYS={0}" -f $remainingRunValues.Count)
  $ffPolicyResidues = @()
  foreach ($root in $policyRoots) {
    $policyKey = Get-OptionalRegistryKey $root
    if ($null -ne $policyKey -and $policyKey.GetValueNames() -contains 'ExtensionSettings') {
      $settingsValue = [string]$policyKey.GetValue('ExtensionSettings',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } else { $settingsValue = '' }
    if (-not [string]::IsNullOrWhiteSpace($settingsValue)) {
      try { $settings = ConvertFrom-Json -InputObject ([string]$settingsValue) -ErrorAction Stop }
      catch { throw "Cannot verify remaining ExtensionSettings at $root." }
      if (@($ffExtensionIds | Where-Object { $settings.PSObject.Properties.Name -contains $_ }).Count) { $ffPolicyResidues += "$root\ExtensionSettings" }
    }
    $forceKey = Join-Path $root 'ExtensionInstallForcelist'
    $item = Get-OptionalRegistryKey $forceKey
    if ($null -ne $item) {
      foreach ($name in @($item.GetValueNames() | Where-Object { $_ -match '^\d+$' })) {
        $value = [string]$item.GetValue($name)
        if (@($ffExtensionIds | Where-Object { $value -match ('^' + [regex]::Escape($_) + ',') }).Count) { $ffPolicyResidues += "$forceKey\$name" }
      }
    }
  }
  if ($ffPolicyResidues.Count -gt 0) { throw ('FocusFense extension policies remain: ' + ($ffPolicyResidues -join ', ')) }
  $remainingPacUris = @()
  foreach ($root in $policyRoots) {
    $settingsKey = Get-OptionalRegistryKey $root
    if ($null -ne $settingsKey) {
      $proxyPac = [string]$settingsKey.GetValue('ProxyPacUrl',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      if ($legacyPacUris -icontains $proxyPac) { $remainingPacUris += "$root\ProxyPacUrl" }
    }
  }
  $internetSettingsKey = Get-OptionalRegistryKey $internetKey
  if ($null -ne $internetSettingsKey) {
    $internetPac = [string]$internetSettingsKey.GetValue('AutoConfigURL',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($legacyPacUris -icontains $internetPac) { $remainingPacUris += "$internetKey\AutoConfigURL" }
  }
  if ($remainingPacUris.Count -gt 0) { throw ('FocusFense PAC values remain: ' + ($remainingPacUris -join ', ')) }
  $profileResidues = @()
  if (Test-Path -LiteralPath $profilesRoot) {
    foreach ($profile in @(Get-ChildItem -LiteralPath $profilesRoot -Directory -ErrorAction Stop)) {
      $userJs = Join-Path $profile.FullName 'user.js'
      if (Test-Path -LiteralPath $userJs) {
        $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($userJs))
        if ($text.Contains('// === FocusFense managed network prefs BEGIN ===') -or $text.Contains('// === FocusFense managed network prefs END ===')) { $profileResidues += $userJs }
      }
    }
  }
  if ($profileResidues.Count -gt 0) { throw ('Firefox FocusFense managed prefs remain: ' + ($profileResidues -join ', ')) }
  $remainingFirefoxAddons = @(Get-FocusFenseFirefoxResidues)
  if ($remainingFirefoxAddons.Count -gt 0) {
    throw ('Firefox FocusFense add-on files or registrations remain: ' +
      (($remainingFirefoxAddons | ForEach-Object { "$($_.Profile):$($_.Kind)" }) -join ', '))
  }
  $remainingFirewall = @(Get-NetFirewallRule -ErrorAction Stop | Where-Object { $_.Name -like 'SixVPN_Block_*' -or $_.DisplayName -like 'SixVPN_Block_*' })
  if ($remainingFirewall.Count -gt 0) { throw ('FocusFense firewall rules remain: ' + (($remainingFirewall | ForEach-Object { $_.Name }) -join ', ')) }
  $remainingNrpt = @(Get-DnsClientNrptRule -ErrorAction Stop | Where-Object { $_.Comment -eq 'SixVPNBlocker' })
  if ($remainingNrpt.Count -gt 0) { throw ('FocusFense NRPT rules remain: ' + (($remainingNrpt | ForEach-Object { $_.Name }) -join ', ')) }
  $remainingServices = @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.PathName -match '(?i)(SixVPNBlocker|FocusFense|FocusFence)' })
  if ($remainingServices.Count -gt 0) { throw ('FocusFense-owned services remain: ' + (($remainingServices | ForEach-Object { $_.Name }) -join ', ')) }
  $remainingIfeo = @(Get-FocusFenseIfeoResidues)
  if ($remainingIfeo.Count -gt 0) {
    throw ('FocusFense IFEO debugger values remain: ' + (($remainingIfeo | ForEach-Object { $_.imageName }) -join ', '))
  }
  foreach ($profile in @('Opera Stable','Opera GX Stable')) {
    $dir = Join-Path (Join-Path $env:APPDATA "Opera Software\$profile") 'policies\managed'
    foreach ($suffix in @('.focusfense-backup','.focusfense-patterns.json')) {
      if (Test-Path -LiteralPath ((Join-Path $dir 'policies.json') + $suffix)) { throw "Opera FocusFense policy receipt remains: $profile$suffix" }
    }
  }
  Set-OperationState 'running' 'protection-cleanup-verified' 'Owned hosts, DNS, firewall, browser policy/extensions, tasks, services and autostart residues were checked; no matching protection hooks remain.' $archive
  Set-OperationState 'running' 'shortcuts-cleanup' 'Protection residue audit passed; removing app-owned shortcuts while preserving the retry registration through finalization.' $archive

  # Remove Start Menu links and the uninstaller registration.
  $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
  $startMenuArtifacts = @(Get-ChildItem -LiteralPath $startMenu -Recurse -File -Filter *.lnk -ErrorAction Stop |
    Where-Object { $_.BaseName -match 'Focus Fense|FocusFence|6 VPN Blocker' })
  $startMenuArchive = Join-Path $archive 'StartMenu'
  foreach ($file in $startMenuArtifacts) {
    $relative = $file.FullName.Substring($startMenu.Length).TrimStart('\')
    $copy = Join-Path $startMenuArchive $relative
    New-Item -ItemType Directory -Path (Split-Path -Parent $copy) -Force | Out-Null
    Copy-Item -LiteralPath $file.FullName -Destination $copy -Force
    if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash) {
      throw 'Start Menu backup verification failed; no removal was performed.'
    }
  }
  foreach ($file in $startMenuArtifacts) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop }
  foreach ($file in $desktopArtifacts) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop }
  @('Focus Fense','FocusFence','6 VPN Blocker') | ForEach-Object {
    $folder = Join-Path $startMenu $_
    if (Test-Path -LiteralPath $folder) {
      $folderChildren = @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction Stop)
      if ($folderChildren.Count -eq 0) {
        Remove-Item -LiteralPath $folder -Force -ErrorAction Stop
      }
    }
  }
  # Keep the Installed Apps registration until the detached finalizer proves
  # every allowlisted target is absent. It becomes the retry entry if cleanup
  # is interrupted after the app directory is removed.
  $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FocusFense'
  $remainingStartMenuLinks = @(Get-ChildItem -LiteralPath $startMenu -Recurse -File -Filter *.lnk -ErrorAction Stop |
    Where-Object { $_.BaseName -match 'Focus Fense|FocusFence|6 VPN Blocker' })
  if ($remainingStartMenuLinks.Count -gt 0) {
    throw ('FocusFense Start Menu shortcuts remain: ' + (($remainingStartMenuLinks | ForEach-Object FullName) -join ', '))
  }
  $remainingDesktopArtifacts = @(Get-ChildItem -LiteralPath $desktopRoot -File -ErrorAction Stop | Where-Object {
    $_.Name -match '^(Focus Fense|FocusFence|6 VPN Blocker).*(\.lnk|\.bat)$'
  })
  if ($remainingDesktopArtifacts.Count -gt 0) {
    throw ('FocusFense Desktop shortcuts/scripts remain: ' + (($remainingDesktopArtifacts | ForEach-Object FullName) -join ', '))
  }

  # Stop the installed app. The temp cleanup helper waits for its process to exit.
  foreach ($proc in @(Get-FocusFenseActiveProcesses)) {
    if ($proc.Name -notmatch '^FocusFense(\.exe)?$') {
      Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    }
  }
  Get-Process -Name FocusFense,six_clean_room,6VPNBlocker -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.Path -and $_.Path.StartsWith((Join-Path $env:LOCALAPPDATA 'Programs\'), [StringComparison]::OrdinalIgnoreCase)) {
      if (Get-Process -Id $_.Id -ErrorAction SilentlyContinue) {
        throw "App process $($_.ProcessName) PID $($_.Id) did not exit normally; final cleanup was not scheduled."
      }
    }
  }

  # Schedule a separate temp helper so the running script never deletes its own directory.
  Set-OperationState 'cleanup-pending' 'finalizer-start' "Archive verified at $archive; finalizer outcome pending." $archive
  if ([string]::IsNullOrWhiteSpace($RecoveryLauncherPath) -or
      -not (Test-Path -LiteralPath $RecoveryLauncherPath -PathType Leaf)) {
    throw 'A verified recovery launcher is required before app files can be removed.'
  }
  $recoveryRoot = Join-Path (Join-Path $operationRoot 'recovery') $OperationId
  New-Item -ItemType Directory -Path $recoveryRoot -Force | Out-Null
  $recoveryLauncher = Join-Path $recoveryRoot 'Invoke-FocusFenseUninstall.ps1'
  Copy-Item -LiteralPath $RecoveryLauncherPath -Destination $recoveryLauncher -Force -ErrorAction Stop
  $recoveryLauncherHash = (Get-FileHash -LiteralPath $RecoveryLauncherPath -Algorithm SHA256).Hash
  if ((Get-FileHash -LiteralPath $recoveryLauncher -Algorithm SHA256).Hash -ne $recoveryLauncherHash) {
    throw 'Recovery launcher archive verification failed; final file cleanup was not scheduled.'
  }
  $cleanup = Join-Path $env:TEMP ("FocusFense-Finalize-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
  @'
param([int]$WaitPid,[string]$TargetsJson,[string]$TempScript,[string]$AppDataRoot,[string]$ProgramDataRoot,[string]$OperationFile,[string]$OperationId,[string]$RecoveryRoot,[string]$UninstallKey,[string]$RecoveryUninstallString,[string]$LocalFocusFenseRoot = '',[string]$UserDataRoot = '')
Start-Sleep -Seconds 2
if ($WaitPid -gt 0) { try { Wait-Process -Id $WaitPid -Timeout 30 -ErrorAction SilentlyContinue } catch {} }
$Targets = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($TargetsJson)) | ConvertFrom-Json
$results = @()
$initialRelative = @{}
$failedItems = @()
function New-CleanupFailure {
  param(
    [string]$Path,
    [string]$RelativePath,
    [string]$Kind,
    [int]$Attempt,
    [string]$Phase,
    [bool]$AppearedDuringCleanup,
    [System.Management.Automation.ErrorRecord]$Failure
  )
  $exception = $Failure.Exception
  $nativeCode = $null
  $nativeSource = $null
  $inner = $exception
  while ($inner) {
    if ($inner -is [System.ComponentModel.Win32Exception]) {
      $nativeCode = $inner.NativeErrorCode
      $nativeSource = 'Win32Exception'
      break
    }
    $inner = $inner.InnerException
  }
  if ($null -eq $nativeCode -and $null -ne $exception) {
    $hresult = [int]$exception.HResult
    if (((($hresult -shr 16) -band 0x1fff) -eq 7)) {
      $nativeCode = $hresult -band 0xffff
      $nativeSource = 'HRESULT_FROM_WIN32'
    }
  }
  $attributes = $null
  $isReadOnly = $null
  $probeError = $null
  try {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $attributes = [string]$item.Attributes
    $isReadOnly = [bool]($item.Attributes -band [IO.FileAttributes]::ReadOnly)
  } catch {
    $probeError = '{0}: {1}' -f $_.Exception.GetType().FullName,$_.Exception.Message
  }
  return [pscustomobject]@{
    path = $Path
    relativePath = $RelativePath
    kind = $Kind
    attempt = $Attempt
    phase = $Phase
    appearedDuringCleanup = $AppearedDuringCleanup
    exceptionType = if ($null -ne $exception) { $exception.GetType().FullName } else { $null }
    errorCategory = [string]$Failure.CategoryInfo.Category
    message = if ($null -ne $exception) { $exception.Message } else { [string]$Failure }
    hresult = if ($null -ne $exception) { '0x{0:X8}' -f $exception.HResult } else { $null }
    win32Code = $nativeCode
    win32CodeSource = $nativeSource
    attributes = $attributes
    isReadOnly = $isReadOnly
    attributeProbeError = $probeError
    pathLength = $Path.Length
  }
}
foreach ($target in $Targets) {
  $full = [IO.Path]::GetFullPath($target).TrimEnd('\')
  $allowed = @([IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Programs')).TrimEnd('\'))
  $safeProgramTarget = [bool]($allowed | Where-Object { $full.StartsWith($_ + '\',[StringComparison]::OrdinalIgnoreCase) })
  $safeDataTarget = $full -ieq [IO.Path]::GetFullPath($AppDataRoot).TrimEnd('\')
  $safeProgramDataTarget = $full -ieq [IO.Path]::GetFullPath($ProgramDataRoot).TrimEnd('\')
  $effectiveLocalFocus = if ([string]::IsNullOrWhiteSpace($LocalFocusFenseRoot)) { Join-Path $env:LOCALAPPDATA 'FocusFense' } else { $LocalFocusFenseRoot }
  $safeLocalFocusTarget = $full -ieq [IO.Path]::GetFullPath($effectiveLocalFocus).TrimEnd('\')
  $safeUserDataTarget = (-not [string]::IsNullOrWhiteSpace($UserDataRoot)) -and ($full -ieq [IO.Path]::GetFullPath($UserDataRoot).TrimEnd('\'))
  if (-not ($safeProgramTarget -or $safeDataTarget -or $safeProgramDataTarget -or $safeLocalFocusTarget -or $safeUserDataTarget)) {
    $results += [pscustomobject]@{ target=$target; status='rejected-outside-allowlist'; attempts=0; error='Path is outside finalizer allowlist.' }
    continue
  }
  if (-not (Test-Path -LiteralPath $full)) {
    $results += [pscustomobject]@{ target=$full; status='already-absent'; attempts=0; remaining=@(); errors=@() }
    continue
  }
  $errors = @()
  $removed = $false
  $scanFailed = $false
  for ($attempt = 1; $attempt -le 4; $attempt++) {
    if (-not (Test-Path -LiteralPath $full)) { $removed = $true; break }
    try {
      $tree = @(Get-ChildItem -LiteralPath $full -Force -Recurse -ErrorAction Stop)
      if (-not $initialRelative.ContainsKey($full)) {
        $initialRelative[$full] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $tree) { [void]$initialRelative[$full].Add($item.FullName.Substring($full.Length).TrimStart('\')) }
      }
    } catch {
      $scanFailed = $true
      $errors += New-CleanupFailure -Path $full -RelativePath '.' -Kind 'target' -Attempt $attempt -Phase 'enumerate' -AppearedDuringCleanup $false -Failure $_
      break
    }
    foreach ($item in @($tree | Sort-Object { $_.FullName.Length } -Descending)) {
      if (-not (Test-Path -LiteralPath $item.FullName)) { continue }
      try {
        Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
      } catch {
        $relative = $item.FullName.Substring($full.Length).TrimStart('\')
        $newDuringRemoval = -not $initialRelative[$full].Contains($relative)
        $kind = if ($item.PSIsContainer) { 'directory' } else { 'file' }
        $errors += New-CleanupFailure -Path $item.FullName -RelativePath $relative -Kind $kind -Attempt $attempt -Phase 'remove-item' -AppearedDuringCleanup $newDuringRemoval -Failure $_
      }
    }
    try { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop } catch {
      $errors += New-CleanupFailure -Path $full -RelativePath '.' -Kind 'target' -Attempt $attempt -Phase 'remove-target' -AppearedDuringCleanup $false -Failure $_
    }
    if (-not (Test-Path -LiteralPath $full)) { $removed = $true; break }
    if ($attempt -lt 4) { Start-Sleep -Seconds ([Math]::Pow(2,$attempt - 1)) }
  }
  $remainingItems = @()
  if (-not $removed -and (Test-Path -LiteralPath $full)) {
    try {
      foreach ($item in @(Get-ChildItem -LiteralPath $full -Force -Recurse -ErrorAction Stop)) {
        $relative = $item.FullName.Substring($full.Length).TrimStart('\')
        $remainingItems += [pscustomobject]@{ path=$item.FullName; relativePath=$relative; kind=$(if ($item.PSIsContainer) { 'directory' } else { 'file' }); appearedDuringCleanup=(-not $initialRelative[$full].Contains($relative)) }
      }
    } catch {
      $remainingItems += New-CleanupFailure -Path $full -RelativePath '.' -Kind 'target' -Attempt 4 -Phase 'enumerate-remaining' -AppearedDuringCleanup $false -Failure $_
    }
    $failedItems += @($errors)
  }
  $results += [pscustomobject]@{ target=$full; status=$(if ($removed) { 'removed' } elseif ($scanFailed) { 'inspection-failed' } else { 'failed' }); attempts=$attempt; remaining=$remainingItems; errors=$errors }
}
$remaining = @($Targets | Where-Object { Test-Path -LiteralPath $_ })
$possibleRecreators = @()
try {
  foreach ($process in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
    if ($process.ProcessId -eq $PID) { continue }
    $command = [string]$process.CommandLine
    $image = [string]$process.ExecutablePath
    if (($command -and ($command.IndexOf($AppDataRoot,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $command.IndexOf($ProgramDataRoot,[StringComparison]::OrdinalIgnoreCase) -ge 0)) -or
        ($image -and ($image.StartsWith($AppDataRoot + '\',[StringComparison]::OrdinalIgnoreCase) -or $image.StartsWith($ProgramDataRoot + '\',[StringComparison]::OrdinalIgnoreCase)))) {
      $possibleRecreators += [pscustomobject]@{ kind='process-path-match'; processId=$process.ProcessId; name=$process.Name; executablePath=$image }
    }
  }
} catch { $possibleRecreators += [pscustomobject]@{ kind='process-inventory-failed'; message=$_.Exception.Message; hresult=('0x{0:X8}' -f $_.Exception.HResult) } }
try {
  foreach ($task in @(Get-ScheduledTask -ErrorAction Stop)) {
    foreach ($action in @($task.Actions)) {
      $actionText = '{0} {1} {2}' -f $action.Execute,$action.Arguments,$action.WorkingDirectory
      if ($actionText.IndexOf($AppDataRoot,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $actionText.IndexOf($ProgramDataRoot,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $possibleRecreators += [pscustomobject]@{ kind='scheduled-task-path-match'; taskName=$task.TaskName; state=[string]$task.State; action=$actionText }
      }
    }
  }
} catch { $possibleRecreators += [pscustomobject]@{ kind='scheduled-task-inventory-failed'; message=$_.Exception.Message; hresult=('0x{0:X8}' -f $_.Exception.HResult) } }
$state = if ($remaining.Count -eq 0 -and $possibleRecreators.Count -eq 0) { 'completed' } else { 'finalizer-failed' }
$detail = if ($state -eq 'completed') { 'All allowlisted targets are absent and no path-associated process or scheduled task was found.' } else { 'Cleanup is incomplete. Inspect finalizerResults and possibleRecreators; the Installed Apps entry remains available for a scoped retry.' }
$receiptPersisted = $false
try {
  $record = Get-Content -LiteralPath $OperationFile -Raw | ConvertFrom-Json
  if ($record.operationId -ne $OperationId) { throw "Operation receipt belongs to '$($record.operationId)', expected '$OperationId'." }
  if ($state -eq 'completed') {
    Remove-Item -LiteralPath $UninstallKey -Recurse -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $UninstallKey) { throw 'Windows Installed Apps uninstall registration remains after cleanup.' }
  }
  $record | Add-Member -NotePropertyName updatedAt -NotePropertyValue (Get-Date).ToString('o') -Force
  $record | Add-Member -NotePropertyName state -NotePropertyValue $state -Force
  $record | Add-Member -NotePropertyName stage -NotePropertyValue 'finalizer' -Force
  $record | Add-Member -NotePropertyName detail -NotePropertyValue $detail -Force
  $record | Add-Member -NotePropertyName finalizerResults -NotePropertyValue @($results) -Force
  $record | Add-Member -NotePropertyName possibleRecreators -NotePropertyValue @($possibleRecreators) -Force
  $record | Add-Member -NotePropertyName remainingTargets -NotePropertyValue @($remaining) -Force
  $record | Add-Member -NotePropertyName failedItems -NotePropertyValue @($failedItems) -Force
  $tempState = "$OperationFile.$PID.tmp"
  $record | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tempState -Encoding UTF8
  Move-Item -LiteralPath $tempState -Destination $OperationFile -Force
  $readBack = Get-Content -LiteralPath $OperationFile -Raw | ConvertFrom-Json
  if ($readBack.operationId -ne $OperationId -or $readBack.state -ne $state) { throw 'Finalizer receipt read-back did not match the operation and final state.' }
  $receiptPersisted = $true
} catch {
  $state = 'finalizer-failed'
  $detail = 'Finalizer could not persist and verify its completion receipt. Retry is required.'
  $recoveryRegistrationError = $null
  try {
    # A partially existing key is not proof that the recovery route survived.
    # Reapply both values and read back the exact command on every receipt failure.
    New-Item -Path $UninstallKey -Force -ErrorAction Stop | Out-Null
    Set-ItemProperty -LiteralPath $UninstallKey -Name DisplayName -Value 'Focus Fense (cleanup pending)' -ErrorAction Stop
    Set-ItemProperty -LiteralPath $UninstallKey -Name UninstallString -Value $RecoveryUninstallString -ErrorAction Stop
    $recoveryReadBack = Get-ItemProperty -LiteralPath $UninstallKey -Name UninstallString -ErrorAction Stop
    if ([string]$recoveryReadBack.UninstallString -cne $RecoveryUninstallString) {
      throw 'Recovery registration read-back did not match the operation-owned command.'
    }
  } catch {
    $recoveryRegistrationError = $_.Exception.Message
  }
  $receiptFailure = Join-Path (Split-Path -Parent $OperationFile) ("finalizer-receipt-{0}.failed.txt" -f $OperationId)
  @("state=finalizer-receipt-failed","intendedState=$state","detail=$detail","receiptError=$($_.Exception.Message)","recoveryRegistrationError=$recoveryRegistrationError","remainingTargets=$($remaining -join '; ')",($results | ConvertTo-Json -Depth 10),($possibleRecreators | ConvertTo-Json -Depth 8)) | Set-Content -LiteralPath $receiptFailure -Encoding UTF8
}
if ($state -eq 'completed' -and $receiptPersisted -and $RecoveryRoot -and (Test-Path -LiteralPath $RecoveryRoot)) {
  $postCleanup = Join-Path $env:TEMP ("FocusFense-Recovery-Cleanup-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
  $postCleanupLines = @(
    'param([int]$WaitPid,[string]$RecoveryRoot,[string]$TempScript)',
    'Start-Sleep -Seconds 2',
    'if ($WaitPid -gt 0) { try { Wait-Process -Id $WaitPid -Timeout 45 -ErrorAction SilentlyContinue } catch {} }',
    'try { if (Test-Path -LiteralPath $RecoveryRoot) { Remove-Item -LiteralPath $RecoveryRoot -Recurse -Force -ErrorAction Stop } } catch {}',
    'try { if ($TempScript -and (Test-Path -LiteralPath $TempScript)) { Remove-Item -LiteralPath $TempScript -Force -ErrorAction Stop } } catch {}',
    'try { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue } catch {}'
  )
  $postCleanupLines -join [Environment]::NewLine | Set-Content -LiteralPath $postCleanup -Encoding UTF8
  $postArgs = '-NoProfile -WindowStyle Hidden -File "{0}" -WaitPid {1} -RecoveryRoot "{2}" -TempScript "{3}"' -f $postCleanup, $PID, $RecoveryRoot, $TempScript
  try { $null = Start-Process -FilePath 'powershell.exe' -ArgumentList $postArgs -WindowStyle Hidden -PassThru } catch {}
} elseif ($TempScript) {
  Remove-Item -LiteralPath $TempScript -Force -ErrorAction SilentlyContinue
}
'@ | Set-Content -LiteralPath $cleanup -Encoding UTF8
  $targets = @(Get-FocusFenseTargetDirectories ([bool]$IncludeUserData))
  $recoveryFinalizer = Join-Path $recoveryRoot 'Finalize-FocusFenseUninstall.ps1'
  Copy-Item -LiteralPath $cleanup -Destination $recoveryFinalizer -Force -ErrorAction Stop
  $finalizerHash = (Get-FileHash -LiteralPath $cleanup -Algorithm SHA256).Hash
  if ((Get-FileHash -LiteralPath $recoveryFinalizer -Algorithm SHA256).Hash -ne $finalizerHash) {
    throw 'Persistent finalizer verification failed; app files were not scheduled for removal.'
  }
  $recoveryUninstallString = '"{0}" -NoProfile -WindowStyle Hidden -File "{1}" -ResumeOperationId "{2}"' -f (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'), $recoveryLauncher, $OperationId
  $record = Get-Content -LiteralPath $operationFile -Raw | ConvertFrom-Json
  if ($record.operationId -ne $OperationId) { throw 'Uninstall operation ownership changed before recovery registration.' }
  $record | Add-Member -NotePropertyName recoveryRoot -NotePropertyValue $recoveryRoot -Force
  $record | Add-Member -NotePropertyName recoveryLauncherPath -NotePropertyValue $recoveryLauncher -Force
  $record | Add-Member -NotePropertyName recoveryLauncherSha256 -NotePropertyValue $recoveryLauncherHash -Force
  $record | Add-Member -NotePropertyName finalizerPath -NotePropertyValue $recoveryFinalizer -Force
  $record | Add-Member -NotePropertyName finalizerSha256 -NotePropertyValue $finalizerHash -Force
  $record | Add-Member -NotePropertyName finalizerTargets -NotePropertyValue @($targets) -Force
  $record | Add-Member -NotePropertyName recoveryUninstallString -NotePropertyValue $recoveryUninstallString -Force
  $metadataTemp = "$operationFile.$PID.recovery.tmp"
  $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataTemp -Encoding UTF8
  Move-Item -LiteralPath $metadataTemp -Destination $operationFile -Force
  New-Item -Path $uninstallKey -Force | Out-Null
  Set-ItemProperty -LiteralPath $uninstallKey -Name DisplayName -Value 'Focus Fense (cleanup pending)' -ErrorAction Stop
  Set-ItemProperty -LiteralPath $uninstallKey -Name UninstallString -Value $recoveryUninstallString -ErrorAction Stop
  if ((Get-ItemProperty -LiteralPath $uninstallKey -Name UninstallString -ErrorAction Stop).UninstallString -cne $recoveryUninstallString) {
    throw 'Windows Installed Apps recovery route did not persist; final file cleanup was not scheduled.'
  }
  $encodedTargets = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($targets | ConvertTo-Json -Compress)))
  $waitPid = $PID
  $userDataArg = if ($IncludeUserData) { $roamingFocusFenseRoot } else { '' }
  $finalizerArgs = '-NoProfile -WindowStyle Hidden -File "{0}" -WaitPid {1} -TargetsJson {2} -TempScript "{3}" -AppDataRoot "{4}" -ProgramDataRoot "{5}" -OperationFile "{6}" -OperationId "{7}" -RecoveryRoot "{8}" -UninstallKey "{9}" -RecoveryUninstallString "{10}" -LocalFocusFenseRoot "{11}" -UserDataRoot "{12}"' -f $cleanup, $waitPid, $encodedTargets, $PSCommandPath, $appDataRoot, $programDataRoot, $operationFile, $OperationId, $recoveryRoot, $uninstallKey, $recoveryUninstallString, $localFocusFenseRoot, $userDataArg
  $null = Start-Process -FilePath 'powershell.exe' -ArgumentList $finalizerArgs -WindowStyle Hidden -PassThru
  Write-Output "Uninstall cleanup scheduled; final result is pending. Verified preservation archive: $archive. Retry entry: Windows Installed Apps. Status: $operationFile"
} catch {
  try {
    $failedRecord = Get-Content -LiteralPath $operationFile -Raw | ConvertFrom-Json -ErrorAction Stop
    $recoveryIsRegistered = $failedRecord.recoveryUninstallString -and
      (Test-Path -LiteralPath $uninstallKey) -and
      ((Get-ItemProperty -LiteralPath $uninstallKey -Name UninstallString -ErrorAction Stop).UninstallString -ceq $failedRecord.recoveryUninstallString)
    if ($recoveryIsRegistered) {
      Set-OperationState 'finalizer-failed' 'finalizer-start' ('Cleanup could not start or continue: ' + $_.Exception.Message) $failedRecord.archivePath
    } else {
      Set-OperationState 'failed' 'cleanup' $_.Exception.Message
    }
  } catch { try { Set-OperationState 'failed' 'cleanup' $_.Exception.Message } catch {} }
  throw
} finally {
  Stop-Transcript | Out-Null
}
