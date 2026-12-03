import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'hidden_process_launcher.dart';
import 'settings_service.dart';

/// Re-launches Vintage Pomodoro if the process is gone (crash, Task Manager
/// end-task, killed by another tool, etc.) — same proven pattern as the
/// sibling 6VPN_Image_Blocker app's `WindowsWatchdogService`: a Scheduled
/// Task that fires a hidden VBS launcher (window style 0, so no console
/// flash) every minute, checking a small PowerShell script. Two tasks
/// staggered 30s apart give effectively 30-second check coverage.
class WindowsWatchdogService {
  WindowsWatchdogService._();
  static final WindowsWatchdogService instance = WindowsWatchdogService._();

  static const String kTaskName = 'VintagePomodoroWatchdog';
  static const String kTaskNameStagger = 'VintagePomodoroWatchdog2';
  static const List<String> kAllTaskNames = <String>[
    kTaskName,
    kTaskNameStagger,
  ];
  static const String kProcessName = 'vintage_pomodoro';
  static const String _kPomodoroPauseSuffix = '.paused_for_pomodoro';

  static String get _markerDir {
    final String la = Platform.environment['LOCALAPPDATA'] ?? '';
    return p.join(la, 'VintagePomodoro', 'watchdog');
  }

  static String get _targetFile => p.join(_markerDir, 'watchdog_target.txt');
  static String get _scriptFile => p.join(_markerDir, 'watchdog.ps1');
  static String get _vbsLauncherFile =>
      p.join(_markerDir, 'watchdog_launch.vbs');

  static String get _companionRegistrationFile {
    final String la = Platform.environment['LOCALAPPDATA'] ?? '';
    return p.join(
      la,
      'SixVPNBlocker',
      'companion_watchdog',
      'vintage_pomodoro.txt',
    );
  }

  static String get _pausedCompanionRegistrationFile =>
      '$_companionRegistrationFile$_kPomodoroPauseSuffix';

  bool get isSupported => Platform.isWindows;
  bool _strictRecoveryRequired = false;
  bool _timerSessionActive = false;
  bool _timerStrictLockActive = false;
  bool _independentStrictLockActive = false;
  Future<void> _sessionSync = Future<void>.value();

  static bool pauseRecoveryForSession({
    required bool active,
    required bool strictLock,
    bool independentStrictLock = false,
  }) => active && !strictLock && !independentStrictLock;

  static String _wscriptExe() {
    final String windir = Platform.environment['WINDIR'] ?? r'C:\Windows';
    return p.join(windir, 'System32', 'wscript.exe');
  }

  Future<bool> isInstalled() async {
    if (!isSupported) return false;
    for (final String name in kAllTaskNames) {
      if (await _taskInstalled(name)) return true;
    }
    return false;
  }

  static String _powershellExe() {
    final String windir = Platform.environment['WINDIR'] ?? r'C:\Windows';
    return p.join(
      windir,
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );
  }

  /// schtasks.exe is a console-subsystem exe — Process.run()-ing it directly
  /// from this GUI app flashes a visible console window every time (no
  /// window-style flag of its own, unlike powershell.exe).
  ///
  /// @incident 2026-07-29 (blue console flash reported live, tracked down via
  /// the window-flicker capture tool): this used to route through
  /// `powershell -WindowStyle Hidden -Command`, which [hidden_process_launcher.dart]'s
  /// doc comment already documents as CONFIRMED UNRELIABLE on this machine
  /// (`-WindowStyle Hidden` only asks the terminal host to hide the window —
  /// it can still flash) — this file's own old comment claimed it was "same
  /// fix as icon_extraction_service.dart", but that was the pre-fix version;
  /// the real fix ([runHiddenNoWindow], `CREATE_NO_WINDOW` via `CreateProcessW`)
  /// was generalized to every OTHER PowerShell call site in this app
  /// (desktop_shortcut_service.dart, windows_process_lister.dart,
  /// icon_extraction_service.dart) but this file was missed. Since this
  /// runs at every app startup (`syncIfNeeded` -> `isInstalled`/`uninstall`)
  /// and this app has been relaunched many times in a single session
  /// (rebuild-and-relaunch loop), that's a flash on every one of those
  /// restarts, not just once.
  Future<bool> _runHidden(String commandLine) {
    final String full =
        '${_powershellExe()} -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "${commandLine.replaceAll('"', '\\"')}"';
    return runHiddenNoWindow(full, timeout: const Duration(seconds: 8));
  }

  Future<bool> _taskInstalled(String name) async {
    try {
      final String taskLit = "'${name.replaceAll("'", "''")}'";
      return await _runHidden("schtasks.exe /Query /TN $taskLit /FO LIST");
    } catch (_) {
      return false;
    }
  }

  Future<void> _writeScriptAndTarget(String exePath) async {
    final Directory dir = Directory(_markerDir);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    await File(_targetFile).writeAsString(exePath.trim(), flush: true);

    final String ps =
        '''
\$ErrorActionPreference = "SilentlyContinue"
# Skip first 45s after boot — the autostart entry may still be legitimately
# launching the app; without this the watchdog fights its own boot sequence.
if ((Get-CimInstance Win32_OperatingSystem).LastBootUpTime) {
  \$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
  if (((Get-Date) - \$boot).TotalSeconds -lt 45) { exit 0 }
}
\$pauseFile = Join-Path \$env:LOCALAPPDATA "VintagePomodoro\\watchdog\\watchdog.paused_for_build"
if (Test-Path -LiteralPath \$pauseFile) { exit 0 }
\$pathFile = Join-Path \$env:LOCALAPPDATA "VintagePomodoro\\watchdog\\watchdog_target.txt"
if (-not (Test-Path -LiteralPath \$pathFile)) { exit 0 }
\$exe = (Get-Content -LiteralPath \$pathFile -Raw).Trim()
if ([string]::IsNullOrWhiteSpace(\$exe)) { exit 0 }
if (-not (Test-Path -LiteralPath \$exe)) { exit 0 }
\$want = (Resolve-Path -LiteralPath \$exe).Path
\$installDir = [System.IO.Path]::GetDirectoryName(\$want)
\$found = \$false
Get-Process -Name '$kProcessName' -ErrorAction SilentlyContinue | ForEach-Object {
  if (-not \$_.Path) { return }
  \$p = (Resolve-Path -LiteralPath \$_.Path).Path
  if ([System.IO.Path]::GetDirectoryName(\$p) -ieq \$installDir) { \$script:found = \$true }
}
if (\$found) { exit 0 }
if (Test-Path -LiteralPath \$pauseFile) { exit 0 }
\$wd = Split-Path -LiteralPath \$exe
Start-Process -FilePath \$exe -WorkingDirectory \$wd | Out-Null
''';
    await File(_scriptFile).writeAsString(ps, flush: true);

    final String psForVbs = _scriptFile.replaceAll('"', '""');
    final String vbs =
        'CreateObject("Wscript.Shell").Run '
        '"powershell.exe -NoProfile -ExecutionPolicy Bypass -NoLogo -NonInteractive '
        '-WindowStyle Hidden -File ""$psForVbs""", 0, False';
    await File(_vbsLauncherFile).writeAsString(vbs, flush: true);
  }

  /// When was the build at [exePath] produced — from the `build_info.json`
  /// that build_and_relaunch.ps1 drops next to every exe, falling back to the
  /// exe's own last-modified time. Used to pick the FRESHEST binary as the
  /// watchdog target (see [_resolveExePath]).
  DateTime _buildTimeOf(String exePath) {
    try {
      final File info = File(p.join(p.dirname(exePath), 'build_info.json'));
      if (info.existsSync()) {
        final RegExpMatch? m = RegExp(
          r'"builtAt"\s*:\s*"([^"]+)"',
        ).firstMatch(info.readAsStringSync());
        final DateTime? t = m == null ? null : DateTime.tryParse(m.group(1)!);
        if (t != null) return t;
      }
    } catch (_) {
      /* fall through to mtime */
    }
    try {
      return File(exePath).lastModifiedSync();
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  Future<String?> _resolveExePath() async {
    final String exe = Platform.resolvedExecutable;
    if (!exe.toLowerCase().endsWith('.exe') || !File(exe).existsSync()) {
      return null;
    }
    // @incident 2026-08-21/22: a Debug build that crashes on keyboard-hook
    // install must not be what the watchdog keeps relaunching.
    // @incident 2026-09-04: but "always prefer Release" meant the watchdog
    // pointed at a chronically STALE Release exe (build_and_relaunch defaults
    // to Debug, so nobody rebuilds Release) — killing the running v2 Debug
    // build for a test brought an ancient Release build back to life, with an
    // obsolete sync channel and a stray keyboard lock. Both incidents want
    // the same thing: **relaunch whichever sibling build is NEWEST.** A
    // freshly built Debug wins over a weeks-old Release; a Release rebuilt
    // after a bad Debug wins over that Debug. build_and_relaunch.ps1 also
    // writes watchdog_target.txt directly on launch, so this only has to get
    // the between-restarts refresh right.
    final RegExp seg = RegExp(r'\\(Debug|Release)\\', caseSensitive: false);
    final RegExpMatch? m = seg.firstMatch(exe);
    if (m != null) {
      final String other = m.group(1)!.toLowerCase() == 'debug'
          ? exe.replaceFirst(seg, r'\Release\')
          : exe.replaceFirst(seg, r'\Debug\');
      if (other != exe && File(other).existsSync()) {
        final DateTime running = _buildTimeOf(exe);
        final DateTime sibling = _buildTimeOf(other);
        if (sibling.isAfter(running)) {
          AppLogger.instance.info(
            'watchdog: sibling build is newer (${sibling.toIso8601String()} vs ${running.toIso8601String()}) '
            '— registering it instead ($other)',
          );
          return other;
        }
      }
    }
    return exe;
  }

  /// Same 2026-07-29 flash fix as [_runHidden] — writes the registration
  /// script to a temp file and runs it via [runHiddenNoWindow] instead of
  /// `Process.run(..., '-WindowStyle', 'Hidden', '-Command', ...)`.
  Future<bool> _registerOnePsTask(String taskName, int offsetSec) async {
    final String execLit = "'${_wscriptExe().replaceAll("'", "''")}'";
    final String argsLit =
        "'//B //Nologo \"${_vbsLauncherFile.replaceAll("'", "''")}\"'";
    final String taskLit = "'${taskName.replaceAll("'", "''")}'";
    final String script = <String>[
      r"$ErrorActionPreference='Stop'",
      "\$a=New-ScheduledTaskAction -Execute $execLit -Argument $argsLit",
      "\$start=Get-Date -Hour 0 -Minute 0 -Second $offsetSec -Millisecond 0",
      "\$t=New-ScheduledTaskTrigger -Once -At \$start",
      r"$t.Repetition=(New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 9999)).Repetition",
      r'$s=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew',
      r'$p=New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited',
      "Register-ScheduledTask -TaskName $taskLit -Action \$a -Trigger \$t -Settings \$s -Principal \$p -Force | Out-Null",
    ].join('\n');

    final File tmp = File(p.join(_markerDir, 'register_task_$taskName.ps1'));
    await Directory(_markerDir).create(recursive: true);
    await tmp.writeAsString(script);
    try {
      final String commandLine =
          '${_powershellExe()} -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "${tmp.path}"';
      return await runHiddenNoWindow(
        commandLine,
        timeout: const Duration(seconds: 8),
      );
    } finally {
      try {
        await tmp.delete();
      } catch (_) {
        /* best-effort cleanup */
      }
    }
  }

  Future<void> install() async {
    if (!isSupported) return;
    final String? exe = await _resolveExePath();
    if (exe == null) return;
    await _writeScriptAndTarget(exe);
    for (int i = 0; i < kAllTaskNames.length; i++) {
      final bool ok = await _registerOnePsTask(kAllTaskNames[i], i * 30);
      AppLogger.instance.info(
        'watchdog: task ${kAllTaskNames[i]} registered=$ok',
      );
    }
  }

  Future<void> uninstall() async {
    if (!isSupported) return;
    for (final String name in kAllTaskNames) {
      if (!await _taskInstalled(name)) continue;
      final String taskLit = "'${name.replaceAll("'", "''")}'";
      await _runHidden("schtasks.exe /Delete /F /TN $taskLit");
    }
    AppLogger.instance.info('watchdog: tasks removed');
  }

  /// Called once at startup: writes/refreshes the target-exe marker (so a
  /// Debug->Release rebuild keeps pointing at the right binary), then picks
  /// exactly one watchdog mechanism.
  ///
  /// @incident 2026-07-24: this used to *always* install this app's own two
  /// Scheduled Tasks AND register as a 6VPN companion — two independent
  /// watchdogs running side by side for no reason, each periodically
  /// shelling out to schtasks.exe/powershell.exe. Per user request, now
  /// prefers sharing 6VPN's existing watchdog: if 6VPN is installed, this
  /// app registers as its companion only and any previously-installed own
  /// Scheduled Tasks are torn down. This app's own Scheduled Tasks are only
  /// installed as a fallback when 6VPN isn't present at all.
  Future<void> syncIfNeeded() async {
    if (!isSupported) return;
    await _restorePomodoroPausedRegistration();
    final String? exe = await _resolveExePath();
    if (exe == null) return;
    try {
      await _writeScriptAndTarget(exe);
    } catch (e) {
      AppLogger.instance.warn('watchdog: syncIfNeeded failed: $e');
    }

    if (_strictRecoveryRequired || await _wakeProtectionRequiresRecovery()) {
      _strictRecoveryRequired = true;
      // A directory existing is not evidence that a companion monitor is
      // alive. Wake protection owns both staggered recovery tasks itself;
      // the installed companion watcher may not consume its registration.
      await install();
      return;
    }
    final bool sixVpnPresent = await _registerWithSixVpnIfPresent();
    if (sixVpnPresent) {
      if (await isInstalled()) {
        await uninstall();
        AppLogger.instance.info(
          'watchdog: own Scheduled Tasks removed — sharing 6VPN watchdog instead',
        );
      }
      return;
    }

    try {
      if (!await isInstalled()) {
        await install();
        AppLogger.instance.info(
          'watchdog: auto-installed (6VPN not present — own Scheduled Tasks active)',
        );
      }
    } catch (e) {
      AppLogger.instance.warn('watchdog: syncIfNeeded failed: $e');
    }
  }

  /// Ordinary active timers may stay closed, but any enforced lock must
  /// recover after Task Manager ends the process. Keep timer-break ownership
  /// separate from independent scheduled-lock ownership so a focus/idle phase
  /// update cannot unregister recovery for a still-active scheduled lock.
  Future<void> setTimerSessionActive(bool active, {bool strictLock = false}) {
    return _enqueueSessionSync(() async {
      _timerSessionActive = active;
      _timerStrictLockActive = active && strictLock;
      await _syncRecoveryOwnership();
    });
  }

  /// Independent scheduled locks outlive Pomodoro focus/break phase changes.
  /// They must keep a relaunch path registered until their owner releases.
  Future<void> setIndependentStrictLockActive(bool active) {
    return _enqueueSessionSync(() async {
      _independentStrictLockActive = active;
      await _syncRecoveryOwnership();
    });
  }

  Future<void> _enqueueSessionSync(Future<void> Function() action) {
    final next = _sessionSync.then((_) => action());
    _sessionSync = next.catchError((Object error) {
      AppLogger.instance.warn(
        'watchdog: recovery synchronization failed: $error',
      );
    });
    return next;
  }

  Future<void> _syncRecoveryOwnership() async {
    if (!isSupported) return;
    final bool wakeProtectionRequiresRecovery =
        await _wakeProtectionRequiresRecovery();
    _strictRecoveryRequired =
        (_timerSessionActive && _timerStrictLockActive) ||
        _independentStrictLockActive ||
        wakeProtectionRequiresRecovery;
    final File registration = File(_companionRegistrationFile);
    final File pausedRegistration = File(_pausedCompanionRegistrationFile);
    try {
      if (pauseRecoveryForSession(
        active: _timerSessionActive,
        strictLock: _timerStrictLockActive,
        independentStrictLock: _independentStrictLockActive,
      ) &&
          !wakeProtectionRequiresRecovery) {
        if (await registration.exists()) {
          await registration.rename(pausedRegistration.path);
        }
        // The app's own scheduled tasks are also a relaunch path when 6VPN
        // is absent, so remove them while this timer session is active.
        await uninstall();
        AppLogger.instance.info(
          'watchdog: restart recovery paused for active Pomodoro; Task Manager/Command Prompt exit will stay closed',
        );
        return;
      }

      if (await pausedRegistration.exists() && !(await registration.exists())) {
        await pausedRegistration.rename(registration.path);
      }
      await syncIfNeeded();
      if (_strictRecoveryRequired) {
        AppLogger.instance.info(
          'watchdog: enforced-lock recovery enabled; forced exit will relaunch without resetting deadline '
          '(timerStrict=$_timerStrictLockActive independentStrict=$_independentStrictLockActive)',
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        'watchdog: could not update active-session recovery state: $e',
      );
    }
  }

  Future<bool> _wakeProtectionRequiresRecovery() async {
    try {
      final bool enabled = await SettingsService.instance.getBool(
        'wake_lock_enabled',
        false,
      );
      final int deadline = await SettingsService.instance.getInt(
        'wake_lock_until',
        0,
      );
      return enabled || deadline > DateTime.now().millisecondsSinceEpoch;
    } catch (error) {
      // If startup storage is temporarily unavailable, keep any already
      // requested lock recovery active until a later reconciliation can read
      // the persisted setting and deadline.
      AppLogger.instance.warn(
        'watchdog: wake preference read unavailable; preserving current recovery state: $error',
      );
      return true;
    }
  }

  Future<void> _restorePomodoroPausedRegistration() async {
    try {
      final File pausedRegistration = File(_pausedCompanionRegistrationFile);
      final File registration = File(_companionRegistrationFile);
      if (await pausedRegistration.exists() && !(await registration.exists())) {
        await pausedRegistration.rename(registration.path);
        AppLogger.instance.info(
          'watchdog: restored companion registration after manual app restart',
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        'watchdog: could not restore paused Pomodoro registration: $e',
      );
    }
  }

  /// If the sibling 6VPN_Image_Blocker app is installed (its own
  /// `%LOCALAPPDATA%\SixVPNBlocker` dir exists), drop a small registration
  /// file into its `companion_watchdog` folder — 6VPN's own 1-minute
  /// Scheduled Task watchdog (see its `windows_watchdog_service.dart`) scans
  /// that folder each run and relaunches any registered companion exe that
  /// isn't running, exactly like it already does for itself. Returns
  /// whether 6VPN was found (callers use this to decide whether this app's
  /// own separate watchdog is still needed — see `syncIfNeeded`). No-ops
  /// silently if 6VPN isn't installed — never creates that directory.
  Future<bool> _registerWithSixVpnIfPresent() async {
    try {
      final String la = Platform.environment['LOCALAPPDATA'] ?? '';
      if (la.isEmpty) return false;
      // A build can kill the app while 6VPN's watchdog is polling. If that
      // watchdog launches the old binary during the build, do not recreate
      // the companion registration that the builder deliberately paused.
      // The build script restores the paused registration in its finally.
      final File buildPause = File(
        p.join(la, 'VintagePomodoro', 'watchdog', 'watchdog.paused_for_build'),
      );
      if (await buildPause.exists()) {
        AppLogger.instance.info(
          'watchdog: skipping 6VPN companion registration while a build is active',
        );
        return true;
      }
      final Directory sixVpnDir = Directory(p.join(la, 'SixVPNBlocker'));
      if (!await sixVpnDir.exists()) return false;
      final String? exe = await _resolveExePath();
      if (exe == null) return false;
      final Directory companionDir = Directory(
        p.join(sixVpnDir.path, 'companion_watchdog'),
      );
      if (!await companionDir.exists()) {
        await companionDir.create(recursive: true);
      }
      final File regFile = File(
        p.join(companionDir.path, 'vintage_pomodoro.txt'),
      );
      await regFile.writeAsString('$kProcessName\n$exe\n', flush: true);
      await healStrayPauseIfAny();

      AppLogger.instance.info(
        'watchdog: registered as 6VPN companion watchdog target',
      );
      return true;
    } catch (e) {
      AppLogger.instance.warn(
        'watchdog: 6VPN companion registration failed: $e',
      );
      return false;
    }
  }

  /// @incident 2026-07-29: `scripts/build_and_relaunch.ps1` temporarily
  /// renames the companion registration file to `.paused_for_build` around a
  /// build so 6VPN's watchdog doesn't fight the rebuild, then renames it
  /// back in a `finally`. But a hard kill of that script mid-build (terminal
  /// closed, tool timeout, a DIFFERENT session's build getting interrupted —
  /// confirmed to happen in practice, not just theoretical) skips the
  /// `finally` too, leaving the paused sibling stuck forever. 6VPN's
  /// watchdog then can't find a valid registration and blind-relaunches this
  /// app on its own ~30s cycle, stealing foreground every time.
  ///
  /// Called both at startup (via [_registerWithSixVpnIfPresent]) AND
  /// periodically while running (see [SixVpnBridgeService.probeOnce], which
  /// already ticks every 30s regardless of this app's own state — reusing
  /// that existing timer instead of adding a new one, per this repo's
  /// performance-budget convention). Startup alone isn't enough: this app
  /// can run for hours between restarts, and a stray pause created by
  /// ANOTHER session's crashed build during that stretch would otherwise
  /// stay stuck — causing renewed foreground-stealing — until this app
  /// happens to restart. The periodic call bounds that exposure to ~30s.
  Future<void> healStrayPauseIfAny() async {
    try {
      final String la = Platform.environment['LOCALAPPDATA'] ?? '';
      if (la.isEmpty) return;
      final File buildPause = File(
        p.join(la, 'VintagePomodoro', 'watchdog', 'watchdog.paused_for_build'),
      );
      if (await buildPause.exists()) return;
      final String companionDir = p.join(
        la,
        'SixVPNBlocker',
        'companion_watchdog',
      );
      final File pausedRegFile = File(
        p.join(companionDir, 'vintage_pomodoro.txt.paused_for_build'),
      );
      if (!await pausedRegFile.exists()) return;
      final File regFile = File(p.join(companionDir, 'vintage_pomodoro.txt'));
      if (await regFile.exists()) {
        // A fresh registration already exists (e.g. we just wrote one at
        // startup) — the paused sibling is a redundant leftover, safe to
        // just remove.
        await pausedRegFile.delete();
      } else {
        // No live registration at all — restore it by renaming the paused
        // file back, so 6VPN's watchdog has something valid to read again.
        await pausedRegFile.rename(regFile.path);
      }
      AppLogger.instance.info(
        'watchdog: cleaned up a stale paused_for_build sibling from a previous crashed build',
      );
    } catch (e) {
      AppLogger.instance.warn('watchdog: healStrayPauseIfAny failed: $e');
    }
  }
}
