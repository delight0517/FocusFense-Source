import 'dart:async';
import 'dart:ffi';
import 'dart:convert';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';
import 'desktop_shortcut_service.dart';
import 'settings_service.dart';
import 'hidden_process_launcher.dart';
import 'autostart_registration_policy.dart';

/// Registers/unregisters a Windows "run at startup" entry, backed by the
/// `settings.autostart_enabled` flag. Enabled once automatically on the
/// very first launch per BLUEPRINT.md ("항상 데스크탑 시작시에 떠있길 원하고").
class AutostartService {
  AutostartService._();
  static final AutostartService instance = AutostartService._();

  // Fixed literal, never `PackageInfo.appName` — see @incident below.
  static const String _kAppName = 'Vintage Pomodoro';
  // @incident 2026-07-29 ("자동시작 켜져있어야 하는데 왜 안 켜져있냐"): an older
  // build used `PackageInfo.appName` (the exe's internal binary name,
  // 'vintage_pomodoro' — lowercase, no space, from CMake's BINARY_NAME) as
  // the registry Run-key value name, registered while running from a
  // Debug build before any Release build existed yet — so it pointed at
  // ...\Debug\vintage_pomodoro.exe, a path that gets wiped on every clean
  // rebuild. `launch_at_startup.enable()` only ever touches the value name
  // it's currently configured with, so switching to the fixed
  // 'Vintage Pomodoro' name (matching the desktop shortcut) left that
  // lowercase entry orphaned in the registry forever, silently failing at
  // every boot instead of ever launching anything. Explicitly deleted here
  // so this can't recur under a third name in the future either.
  static const String _kLegacyAppName = 'vintage_pomodoro';

  final SettingsService _settings = SettingsService.instance;
  bool _setupDone = false;
  Future<void> _operationTail = Future<void>.value();

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final Completer<T> result = Completer<T>();
    final Future<void> run = _operationTail.then((_) async {
      try {
        result.complete(await operation());
      } catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      }
    });
    _operationTail = run.catchError((Object _) {});
    return result.future;
  }

  Future<void> _ensureSetup() async {
    if (_setupDone) return;
    // Must resolve to the Release exe, not whatever's currently running —
    // if this happened to be launched from a Debug build (e.g. `flutter
    // run`), Platform.resolvedExecutable would point at
    // build\windows\x64\runner\Debug\..., and Windows would try to launch
    // that (possibly deleted/rebuilt-away) path on every future boot.
    launchAtStartup.setup(
      appName: _kAppName,
      appPath: DesktopShortcutService.instance.canonicalExecutablePath(),
    );
    _setupDone = true;
  }

  Future<bool> enable() => _serialize<bool>(_enable);

  Future<bool> _enable() async {
    try {
      await _ensureSetup();
      final AutostartRegistrationResult result =
          await reconcileAutostartEnabled(
            isScheduledTaskCurrent: _isLogonTaskCurrent,
            registerRunKeyFallback: () async {
              // `enable()` overwrites this app's value in place. Removing it
              // first creates a no-start window and can destroy the only
              // working fallback if registration is interrupted.
              await launchAtStartup.enable();
              return launchAtStartup.isEnabled();
            },
            registerScheduledTask: () => _syncLogonTask(enabled: true),
            removeRunKeyFallback: () async => _deleteCurrentRunKeyValue(),
          );
      _deleteLegacyRunKeyValue();
      if (!result.available) {
        await _settings.setBool(SettingsService.kAutostartEnabled, false);
        AppLogger.instance.warn(
          'autostart: enable failed; no verified logon route is available',
        );
        return false;
      }
      if (result.scheduledTaskReady && !result.runKeyFallbackRemoved) {
        AppLogger.instance.warn(
          'autostart: scheduled task is ready but duplicate Run-key cleanup failed',
        );
      } else if (!result.scheduledTaskReady) {
        AppLogger.instance.warn(
          'autostart: using Run-key fallback; scheduled task is unavailable',
        );
      }
      await _settings.setBool(SettingsService.kAutostartEnabled, true);
      AppLogger.instance.info('autostart: enabled');
      return true;
    } catch (e) {
      AppLogger.instance.warn('autostart: enable failed: $e');
      return false;
    }
  }

  /// Remove the legacy Run-key launch route. Logon recovery is owned by the
  /// scheduled task so its restart-on-failure policy sees the real process
  /// exit status instead of a duplicate instance returning success.
  bool _deleteCurrentRunKeyValue() {
    final Pointer<Utf16> subKey = TEXT(
      r'Software\Microsoft\Windows\CurrentVersion\Run',
    );
    final Pointer<IntPtr> hKey = calloc<IntPtr>();
    try {
      final int openResult = RegOpenKeyEx(
        HKEY_CURRENT_USER,
        subKey,
        0,
        KEY_SET_VALUE,
        hKey,
      );
      if (openResult == 2) return true; // ERROR_FILE_NOT_FOUND.
      if (openResult != ERROR_SUCCESS) return false;
      final Pointer<Utf16> valueName = TEXT(_kAppName);
      try {
        final int deleteResult = RegDeleteValue(hKey.value, valueName);
        if (deleteResult == 2) return true; // Already absent.
        if (deleteResult != ERROR_SUCCESS) return false;
        if (deleteResult == ERROR_SUCCESS) {
          AppLogger.instance.info(
            'autostart: removed duplicate Run-key launch; scheduled task owns recovery',
          );
        }
        return true;
      } finally {
        calloc.free(valueName);
        RegCloseKey(hKey.value);
      }
    } catch (e) {
      AppLogger.instance.warn('autostart: Run-key cleanup failed: $e');
      return false;
    } finally {
      calloc.free(subKey);
      calloc.free(hKey);
    }
  }

  /// Best-effort delete of `HKCU\...\Run\vintage_pomodoro` (see
  /// [_kLegacyAppName]'s doc) — safe to call unconditionally; a no-op if
  /// the value doesn't exist (already cleaned up, or a fresh install that
  /// never had it).
  void _deleteLegacyRunKeyValue() {
    final Pointer<Utf16> subKey = TEXT(
      r'Software\Microsoft\Windows\CurrentVersion\Run',
    );
    final Pointer<IntPtr> hKey = calloc<IntPtr>();
    try {
      final int openResult = RegOpenKeyEx(
        HKEY_CURRENT_USER,
        subKey,
        0,
        KEY_SET_VALUE,
        hKey,
      );
      if (openResult != 0) return; // ERROR_SUCCESS == 0; nothing to clean up
      final Pointer<Utf16> valueName = TEXT(_kLegacyAppName);
      try {
        final int deleteResult = RegDeleteValue(hKey.value, valueName);
        if (deleteResult == 0) {
          AppLogger.instance.info(
            'autostart: removed legacy registry entry "$_kLegacyAppName"',
          );
        }
      } finally {
        calloc.free(valueName);
      }
      RegCloseKey(hKey.value);
    } catch (e) {
      AppLogger.instance.warn('autostart: legacy registry cleanup failed: $e');
    } finally {
      calloc.free(subKey);
      calloc.free(hKey);
    }
  }

  Future<bool> disable() => _serialize<bool>(_disable);

  Future<bool> _disable() async {
    try {
      final bool taskRemoved = await _syncLogonTask(enabled: false);
      await _ensureSetup();
      await launchAtStartup.disable();
      final bool runKeyRemoved = _deleteCurrentRunKeyValue();
      _deleteLegacyRunKeyValue();
      if (!taskRemoved || !runKeyRemoved) {
        AppLogger.instance.warn(
          'autostart: disable could not verify removal of every logon route',
        );
        return false;
      }
      await _settings.setBool(SettingsService.kAutostartEnabled, false);
      AppLogger.instance.info('autostart: disabled');
      return true;
    } catch (e) {
      AppLogger.instance.warn('autostart: disable failed: $e');
      return false;
    }
  }

  Future<bool> _syncLogonTask({required bool enabled}) async {
    final String exe = DesktopShortcutService.instance
        .canonicalExecutablePath();
    final String separator = String.fromCharCode(92);
    final String localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    final String installRoot =
        localAppData + separator + 'Programs' + separator + 'VintagePomodoro';
    final String bootstrap = installRoot + separator + 'startup-recovery.ps1';
    final bool hasBootstrap = File(bootstrap).existsSync();
    final String systemRoot =
        Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final String powershell =
        systemRoot +
        separator +
        'System32' +
        separator +
        'WindowsPowerShell' +
        separator +
        'v1.0' +
        separator +
        'powershell.exe';
    final AutostartTaskAction taskAction = hasBootstrap
        ? AutostartTaskAction.recovery(
            powershellExecutable: powershell,
            installRoot: installRoot,
            bootstrapScript: bootstrap,
          )
        : AutostartTaskAction.direct(exe);
    final String actionExe = taskAction.executable.replaceAll("'", "''");
    final String actionArgs = taskAction.arguments.replaceAll("'", "''");
    final String actionDirectory = taskAction.workingDirectory.replaceAll(
      "'",
      "''",
    );
    final String actionScript = taskAction.arguments.isEmpty
        ? "\$action = New-ScheduledTaskAction -Execute '$actionExe' -WorkingDirectory '$actionDirectory'"
        : "\$action = New-ScheduledTaskAction -Execute '$actionExe' -Argument '$actionArgs' -WorkingDirectory '$actionDirectory'";
    final script = enabled
        ? '''
\$ErrorActionPreference = 'Stop'
\$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$actionScript
\$trigger = New-ScheduledTaskTrigger -AtLogOn -User \$user
\$principal = New-ScheduledTaskPrincipal -UserId \$user -LogonType Interactive -RunLevel Limited
\$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RestartCount 3 -RestartInterval ([TimeSpan]::FromMinutes(1)) -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'VintagePomodoroAtLogon' -Action \$action -Trigger \$trigger -Principal \$principal -Settings \$settings -Force | Out-Null
'''
        : "Unregister-ScheduledTask -TaskName 'VintagePomodoroAtLogon' -Confirm:\$false -ErrorAction SilentlyContinue";
    final bytes = script.codeUnits
        .expand((unit) => <int>[unit & 255, unit >> 8])
        .toList();
    final ok = await runHiddenNoWindow(
      'powershell.exe -NoProfile -NonInteractive -EncodedCommand ${base64Encode(bytes)}',
      timeout: const Duration(seconds: 20),
    );
    if (ok) {
      AppLogger.instance.info(
        'autostart: login task ${enabled ? 'registered' : 'removed'}',
      );
    } else {
      AppLogger.instance.warn('autostart: login task update failed');
    }
    return ok;
  }

  Future<bool> _isLogonTaskCurrent() async {
    final String exe = DesktopShortcutService.instance
        .canonicalExecutablePath()
        .replaceAll("'", "''");
    final String separator = String.fromCharCode(92);
    final String localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    final String installRoot =
        localAppData + separator + 'Programs' + separator + 'VintagePomodoro';
    final String bootstrap = installRoot + separator + 'startup-recovery.ps1';
    final String systemRoot =
        Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final String powershell =
        systemRoot +
        separator +
        'System32' +
        separator +
        'WindowsPowerShell' +
        separator +
        'v1.0' +
        separator +
        'powershell.exe';
    final AutostartTaskAction taskAction = File(bootstrap).existsSync()
        ? AutostartTaskAction.recovery(
            powershellExecutable: powershell,
            installRoot: installRoot,
            bootstrapScript: bootstrap,
          )
        : AutostartTaskAction.direct(exe);
    final String expectedExecute = taskAction.executable.replaceAll("'", "''");
    final String expectedArguments = taskAction.arguments.replaceAll("'", "''");
    final String expectedDirectory = taskAction.workingDirectory.replaceAll(
      "'",
      "''",
    );
    final String script =
        '''
\$task = Get-ScheduledTask -TaskName 'VintagePomodoroAtLogon' -ErrorAction SilentlyContinue
if (\$null -eq \$task -or \$task.State -eq 'Disabled') { exit 1 }
\$action = \$task.Actions | Select-Object -First 1
if (\$null -eq \$action -or [string]::IsNullOrWhiteSpace(\$action.Execute)) { exit 1 }
\$registered = [IO.Path]::GetFullPath(\$action.Execute)
\$expected = [IO.Path]::GetFullPath('$expectedExecute')
\$registeredDirectory = [IO.Path]::GetFullPath(\$action.WorkingDirectory)
\$expectedDirectory = [IO.Path]::GetFullPath('$expectedDirectory')
\$registeredArguments = [string]\$action.Arguments
if ([string]::Equals(\$registered, \$expected, [StringComparison]::OrdinalIgnoreCase) -and
    [string]::Equals(\$registeredDirectory, \$expectedDirectory, [StringComparison]::OrdinalIgnoreCase) -and
    [string]::Equals(\$registeredArguments, '$expectedArguments', [StringComparison]::OrdinalIgnoreCase)) { exit 0 }
exit 1
''';
    final List<int> bytes = script.codeUnits
        .expand((int unit) => <int>[unit & 255, unit >> 8])
        .toList();
    return runHiddenNoWindow(
      'powershell.exe -NoProfile -NonInteractive -EncodedCommand ${base64Encode(bytes)}',
      timeout: const Duration(seconds: 8),
    );
  }

  /// Called once at startup: if this is the very first-ever launch, turn
  /// autostart ON by default (per BLUEPRINT.md's default expectation).
  Future<void> runFirstLaunchDefaultIfNeeded() async {
    final bool done = await _settings.getBool(
      SettingsService.kFirstLaunchAutostartDone,
      false,
    );
    if (done) {
      // Reconcile the named Run-key value every launch when the preference is
      // enabled. Previously we only deleted the legacy lowercase value here;
      // the current "Vintage Pomodoro" value could keep pointing at an old
      // staging/MSIX executable indefinitely after the app moved or rebuilt.
      // That left the UI setting ON while Windows launched a stale build.
      final bool enabled = await _settings.getBool(
        SettingsService.kAutostartEnabled,
        true,
      );
      if (enabled) {
        await enable();
      }
      _deleteLegacyRunKeyValue();
      return;
    }
    final bool enabled = await enable();
    // If both OS registration routes fail, leave first-launch setup pending
    // so the next app start can retry instead of permanently suppressing it.
    if (enabled) {
      await _settings.setBool(SettingsService.kFirstLaunchAutostartDone, true);
    }
  }
}
