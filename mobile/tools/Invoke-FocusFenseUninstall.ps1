# Supervised entry point registered in Windows Apps and the Start Menu.
# A failed finalizer keeps a hash-verified retry route in the per-user operation store.
[CmdletBinding()]
param([string]$ResumeOperationId = '')

$ErrorActionPreference = 'Stop'
$operationRoot = Join-Path $env:LOCALAPPDATA 'FocusFenseUninstall'
$operationFile = Join-Path $operationRoot 'operation.json'
$sourceUninstaller = Join-Path $PSScriptRoot 'Uninstall-FocusFense.ps1'
$powershellPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$terminalStates = @('completed','cancelled','failed','finalizer-failed','elevation-or-launch-failed','worker-failed','launcher-failed','launcher-no-receipt','receipt-mismatch','launcher-timeout','resume-launch-failed')
$operationId = if ([string]::IsNullOrWhiteSpace($ResumeOperationId)) { [guid]::NewGuid().ToString('N') } else { $ResumeOperationId }

function Save-Operation([hashtable] $Record) {
  New-Item -ItemType Directory -Path $operationRoot -Force | Out-Null
  $temporaryPath = "$operationFile.$PID.$([guid]::NewGuid().ToString('N')).tmp"
  $Record | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
  Move-Item -LiteralPath $temporaryPath -Destination $operationFile -Force
}

function Set-LauncherState([string] $State, [string] $Stage, [string] $Detail) {
  $record = @{}
  if (Test-Path -LiteralPath $operationFile) {
    $existing = Get-Content -LiteralPath $operationFile -Raw | ConvertFrom-Json
    if ($existing.operationId -and $existing.operationId -ne $operationId) {
      if ($existing.state -notin $terminalStates) { throw "Another uninstall operation is still active: $($existing.operationId)" }
      if ($existing.state -eq 'finalizer-failed' -and [string]::IsNullOrWhiteSpace($ResumeOperationId)) {
        throw "Previous uninstall cleanup still needs a retry. Use Windows Installed Apps and operation $($existing.operationId)."
      }
    } else {
      foreach ($property in $existing.PSObject.Properties) { $record[$property.Name] = $property.Value }
    }
  }
  $record.operationId = $operationId
  $record.updatedAt = (Get-Date).ToString('o')
  $record.state = $State
  $record.stage = $Stage
  $record.detail = $Detail
  $record.launcherProcessId = $PID
  Save-Operation $record
}

function Save-ResumeState([object] $Record, [string] $State, [string] $Stage, [string] $Detail) {
  if ($Record.operationId -ne $operationId) { throw 'Resume receipt operation ID changed.' }
  $Record | Add-Member -NotePropertyName updatedAt -NotePropertyValue (Get-Date).ToString('o') -Force
  $Record | Add-Member -NotePropertyName state -NotePropertyValue $State -Force
  $Record | Add-Member -NotePropertyName stage -NotePropertyValue $Stage -Force
  $Record | Add-Member -NotePropertyName detail -NotePropertyValue $Detail -Force
  $Record | Add-Member -NotePropertyName retryCount -NotePropertyValue ([int]$Record.retryCount + 1) -Force
  $temp = "$operationFile.$PID.retry.tmp"
  $Record | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $temp -Encoding UTF8
  Move-Item -LiteralPath $temp -Destination $operationFile -Force
}

function Read-Operation {
  if (-not (Test-Path -LiteralPath $operationFile -PathType Leaf)) { throw "Uninstall status receipt is missing: $operationFile" }
  try { return (Get-Content -LiteralPath $operationFile -Raw | ConvertFrom-Json -ErrorAction Stop) }
  catch { throw "Uninstall status receipt is unreadable: $operationFile" }
}

function Invoke-ResumeFinalizer {
  $record = Read-Operation
  if ($record.operationId -cne $ResumeOperationId) { throw 'Resume operation ID does not match the persisted receipt.' }
  if ($record.state -notin @('cleanup-pending','finalizer-pending','finalizer-failed','finalizer-retry-started','resume-launch-failed','finalizer-receipt-failed')) {
    throw "Operation '$ResumeOperationId' is not in a resumable finalizer state: $($record.state)."
  }
  if ($record.archiveVerified -ne $true -or -not (Test-Path -LiteralPath ([string]$record.archivePath) -PathType Container)) {
    throw 'The exact preservation archive is missing or was not verified; refusing cleanup retry.'
  }
  $backupRoot = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE 'Documents\FocusFence Canonical Backups\uninstall-archives')).TrimEnd('\') + '\'
  $archiveFull = [IO.Path]::GetFullPath([string]$record.archivePath)
  if (-not $archiveFull.StartsWith($backupRoot,[StringComparison]::OrdinalIgnoreCase)) { throw 'Archive path is outside the FocusFense uninstall archive root.' }
  $expectedRecovery = [IO.Path]::GetFullPath((Join-Path (Join-Path $operationRoot 'recovery') $ResumeOperationId)).TrimEnd('\')
  $recoveryRoot = [IO.Path]::GetFullPath([string]$record.recoveryRoot).TrimEnd('\')
  if ($recoveryRoot -ine $expectedRecovery) { throw 'Recovery helper path does not match this operation ID.' }
  $expectedLauncher = Join-Path $recoveryRoot 'Invoke-FocusFenseUninstall.ps1'
  $expectedFinalizer = Join-Path $recoveryRoot 'Finalize-FocusFenseUninstall.ps1'
  if ([IO.Path]::GetFullPath([string]$record.recoveryLauncherPath) -ine [IO.Path]::GetFullPath($expectedLauncher) -or
      [IO.Path]::GetFullPath([string]$record.finalizerPath) -ine [IO.Path]::GetFullPath($expectedFinalizer)) {
    throw 'Recovery script paths do not match the operation-owned recovery folder.'
  }
  foreach ($entry in @(@{path=$expectedLauncher;hash=[string]$record.recoveryLauncherSha256},@{path=$expectedFinalizer;hash=[string]$record.finalizerSha256})) {
    if (-not (Test-Path -LiteralPath $entry.path -PathType Leaf) -or
        (Get-FileHash -LiteralPath $entry.path -Algorithm SHA256).Hash -cne $entry.hash) {
      throw "Recovery script is missing or its SHA-256 changed: $($entry.path)"
    }
  }
  $programs = Join-Path $env:LOCALAPPDATA 'Programs'
  $expectedTargets = @(
    (Join-Path $programs 'FocusFense'),
    (Join-Path $programs 'SixVPNBlocker'),
    (Join-Path $programs 'FocusFence-1.0.0+464'),
    (Join-Path $env:LOCALAPPDATA 'SixVPNBlocker'),
    (Join-Path $env:ProgramData 'SixVPNBlocker'),
    (Join-Path $env:LOCALAPPDATA 'FocusFense')
  ) | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }
  $recordTargets = @($record.finalizerTargets | ForEach-Object { [IO.Path]::GetFullPath([string]$_).TrimEnd('\') })
  if ($recordTargets.Count -ne $expectedTargets.Count -or
      (@(Compare-Object ($expectedTargets | Sort-Object) ($recordTargets | Sort-Object)).Count -ne 0)) {
    throw 'Persisted cleanup targets differ from the exact FocusFense uninstall allowlist.'
  }
  $expectedUninstallString = '"{0}" -NoProfile -WindowStyle Hidden -File "{1}" -ResumeOperationId "{2}"' -f $powershellPath, $expectedLauncher, $ResumeOperationId
  if ([string]$record.recoveryUninstallString -cne $expectedUninstallString) { throw 'Persisted resume command does not match this operation.' }
  $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FocusFense'
  $registered = (Get-ItemProperty -LiteralPath $uninstallKey -Name UninstallString -ErrorAction Stop).UninstallString
  if ([string]$registered -cne $expectedUninstallString) { throw 'Windows Installed Apps no longer points to this exact verified resume operation.' }
  $live = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
    $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine.IndexOf($ResumeOperationId,[StringComparison]::OrdinalIgnoreCase) -ge 0
  })
  if ($live.Count -gt 0) { throw ('A finalizer for this operation is already running: ' + (($live | ForEach-Object { "$($_.Name) PID $($_.ProcessId)" }) -join ', ')) }
  if (-not (Test-Path -LiteralPath $powershellPath -PathType Leaf)) { throw "Windows PowerShell executable is missing: $powershellPath" }

  Save-ResumeState $record 'finalizer-retry-started' 'retry-preflight' 'Verified the exact archive, recovery scripts and allowlisted targets; resuming only the unfinished finalizer.'
  $encodedTargets = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($expectedTargets | ConvertTo-Json -Compress)))
  $appDataRoot = Join-Path $env:LOCALAPPDATA 'SixVPNBlocker'
  $programDataRoot = Join-Path $env:ProgramData 'SixVPNBlocker'
  $arguments = '-NoProfile -WindowStyle Hidden -File "{0}" -WaitPid 0 -TargetsJson {1} -TempScript "" -AppDataRoot "{2}" -ProgramDataRoot "{3}" -OperationFile "{4}" -OperationId "{5}" -RecoveryRoot "{6}" -UninstallKey "{7}" -RecoveryUninstallString "{8}"' -f $expectedFinalizer,$encodedTargets,$appDataRoot,$programDataRoot,$operationFile,$ResumeOperationId,$recoveryRoot,$uninstallKey,$expectedUninstallString
  try {
    $child = Start-Process -FilePath $powershellPath -ArgumentList $arguments -Verb RunAs -PassThru -Wait
  } catch {
    $record = Read-Operation
    Save-ResumeState $record 'resume-launch-failed' 'retry-launch' $_.Exception.Message
    [Console]::Error.WriteLine("Cleanup retry did not start. The operation remains available in Windows Installed Apps. Status: $operationFile. $($_.Exception.Message)")
    exit 3
  }
  $result = Read-Operation
  if ($result.operationId -cne $ResumeOperationId) { throw 'Finalizer changed the operation ID; refusing to report a result.' }
  if ($result.state -eq 'completed' -and $result.archiveVerified -eq $true -and (Test-Path -LiteralPath ([string]$result.archivePath) -PathType Container)) {
    Write-Output "Focus Fense cleanup completed after retry. Operation $ResumeOperationId. Status: $operationFile"
    exit 0
  }
  $remainingCount = @($result.remainingTargets).Count
  $failureCount = @($result.failedItems).Count
  [Console]::Error.WriteLine("Cleanup is still incomplete (state=$($result.state), remainingTargets=$remainingCount, failedPaths=$failureCount, childExit=$($child.ExitCode)). Run the same Windows Installed Apps entry to retry after the reported blocker is resolved. Status: $operationFile")
  exit 8
}

if (-not [string]::IsNullOrWhiteSpace($ResumeOperationId)) {
  try { Invoke-ResumeFinalizer } catch {
    [Console]::Error.WriteLine("Cleanup retry was refused safely. $($_.Exception.Message). Status: $operationFile")
    exit 2
  }
}

try {
  if (-not (Test-Path -LiteralPath $sourceUninstaller -PathType Leaf)) { throw "Canonical uninstaller is missing: $sourceUninstaller" }
  if (-not (Test-Path -LiteralPath $powershellPath -PathType Leaf)) { throw "Windows PowerShell executable is missing: $powershellPath" }
  $scriptHash = (Get-FileHash -LiteralPath $sourceUninstaller -Algorithm SHA256).Hash
  Set-LauncherState 'launcher-started' 'launcher-preflight' "Canonical script SHA256 $scriptHash"
} catch {
  $message = $_.Exception.Message
  try { Set-LauncherState 'launcher-failed' 'launcher-preflight' $message } catch {
    $fallbackPath = Join-Path $env:TEMP "FocusFense-Uninstall-$operationId-launcher-failed.txt"
    try { Set-Content -LiteralPath $fallbackPath -Value $message -Encoding UTF8 } catch {}
    [Console]::Error.WriteLine("Uninstall did not start and no operation receipt could be saved. $message Fallback: $fallbackPath")
    exit 2
  }
  [Console]::Error.WriteLine("Uninstall did not start. Status: $operationFile. $message")
  exit 2
}

try {
  $arguments = '-NoProfile -File "{0}" -OperationId "{1}" -RecoveryLauncherPath "{2}"' -f $sourceUninstaller,$operationId,$PSCommandPath
  $child = Start-Process -FilePath $powershellPath -ArgumentList $arguments -PassThru -Wait
} catch {
  $message = $_.Exception.Message
  try { Set-LauncherState 'elevation-or-launch-failed' 'launcher-child-start' $message } catch {}
  [Console]::Error.WriteLine("Uninstall child did not start or return. Cause was not classified as a UAC decision. Status: $operationFile. $message")
  exit 3
}

$deadline = [DateTime]::UtcNow.AddSeconds(90)
do {
  if (-not (Test-Path -LiteralPath $operationFile)) {
    try { Set-LauncherState 'launcher-no-receipt' 'launcher-receipt-check' "Child PID $($child.Id) exited $($child.ExitCode), but no operation receipt exists." } catch {}
    [Console]::Error.WriteLine("Uninstall returned without a receipt. Child PID $($child.Id), exit code $($child.ExitCode). Status: $operationFile")
    exit 4
  }
  try { $record = Read-Operation } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 5 }
  if ($record.operationId -ne $operationId) { [Console]::Error.WriteLine("Uninstall receipt belongs to another operation. Expected $operationId; found $($record.operationId)."); exit 6 }
  if ($record.state -eq 'launcher-started' -and $record.stage -eq 'launcher-preflight') {
    try { Set-LauncherState 'launcher-no-receipt' 'launcher-receipt-check' "Child PID $($child.Id) exited $($child.ExitCode), but the canonical uninstaller never advanced the preflight receipt." } catch {}
    [Console]::Error.WriteLine("Uninstall returned without entering the canonical uninstaller. Child PID $($child.Id), exit code $($child.ExitCode). Status: $operationFile")
    exit 4
  }
  if ($record.state -in $terminalStates) { break }
  if ($record.state -eq 'cleanup-pending' -and [DateTime]::UtcNow -ge $deadline) {
    try { Set-LauncherState 'finalizer-pending' 'launcher-finalizer-timeout' 'Worker returned, but finalizer confirmation did not arrive within 90 seconds. The Installed Apps retry entry remains available.' } catch {}
    [Console]::Error.WriteLine("Uninstall is still pending finalizer confirmation. The recovery entry remains in Windows Installed Apps. Status: $operationFile")
    exit 7
  }
  Start-Sleep -Seconds 1
} while ([DateTime]::UtcNow -lt $deadline)

$record = Read-Operation
if ($record.operationId -ne $operationId) { [Console]::Error.WriteLine('Uninstall operation ID changed while waiting; refusing to report a result.'); exit 6 }
if ($record.state -notin $terminalStates) {
  try { Set-LauncherState 'launcher-timeout' 'launcher-result-timeout' "Child PID $($child.Id) exited $($child.ExitCode), but the operation did not reach a terminal result within 90 seconds." } catch {}
  [Console]::Error.WriteLine("Uninstall result timed out without terminal confirmation. Retry entry remains if finalization started. Status: $operationFile")
  exit 7
}
if ($record.state -eq 'completed') {
  if ($record.archiveVerified -ne $true -or [string]::IsNullOrWhiteSpace([string]$record.archivePath) -or -not (Test-Path -LiteralPath ([string]$record.archivePath) -PathType Container)) {
    try { Set-LauncherState 'receipt-mismatch' 'launcher-final-check' 'Finalizer reported completion without a verified preservation archive path.' } catch {}
    [Console]::Error.WriteLine("Uninstall final receipt failed archive verification. Status: $operationFile")
    exit 9
  }
  Write-Output "Uninstall completed. Operation $operationId. Status: $operationFile"
  exit 0
}
$remainingCount = @($record.remainingTargets).Count
$failureCount = @($record.failedItems).Count
[Console]::Error.WriteLine("Uninstall did not complete successfully (state=$($record.state), remainingTargets=$remainingCount, failedPaths=$failureCount, childExit=$($child.ExitCode)). The same Windows Installed Apps entry can resume this exact operation. Status: $operationFile")
exit 8
