import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';

const int _kCreateNoWindow = 0x08000000;
const int _kStartfUseShowWindow = 0x00000001;

/// Runs [commandLine] via `CreateProcessW` with the `CREATE_NO_WINDOW`
/// creation flag — unlike `-WindowStyle Hidden` or the `WScript.Shell.Run`
/// wrapper (both of which merely ASK the OS/terminal host to hide the
/// window), `CREATE_NO_WINDOW` means Windows never allocates a console for
/// the new process in the first place.
///
/// @incident 2026-07-24 (icon_extraction_service.dart, b then c): both of
/// those "hidden" techniques were confirmed — via live `SetWinEventHook`
/// capture — to still flash a visible blue `conhost.exe`/`ConsoleWindowClass`
/// window on this machine, because this PC's default terminal-hosting app
/// can override/race the hide request. This is the only reliable fix, and
/// the only one that should be used anywhere in this codebase for spawning
/// a console-subsystem exe (`powershell.exe`, `schtasks.exe`, etc.) from
/// this GUI app.
///
/// @incident 2026-07-29 ("컴퓨터를 키자 계속 푸른색 터미널이 떠서"): this exact
/// flash was still happening on every single app launch because
/// [DesktopShortcutService]'s `ensureSingleShortcut()` (called at every
/// startup, not just once) was still using `Process.run` + `-WindowStyle
/// Hidden` instead of this helper — the icon-extraction fix above was never
/// generalized to the OTHER PowerShell call sites in the app. Extracted
/// here (previously private to icon_extraction_service.dart) so every call
/// site shares one proven-safe implementation instead of each hand-rolling
/// (or forgetting to hand-roll) the same fix.
///
/// A caller that needs the process's output should have [commandLine] write
/// to a temp file and read that back after this returns true (see
/// icon_extraction_service.dart/windows_process_lister.dart) — this
/// function only reports whether the process exited with code 0.
Future<bool> runHiddenNoWindow(String commandLine, {required Duration timeout}) async {
  final Pointer<Utf16> cmdLine = commandLine.toNativeUtf16();
  final Pointer<STARTUPINFO> startupInfo = calloc<STARTUPINFO>();
  final Pointer<PROCESS_INFORMATION> processInfo = calloc<PROCESS_INFORMATION>();
  try {
    startupInfo.ref.cb = sizeOf<STARTUPINFO>();
    startupInfo.ref.dwFlags = _kStartfUseShowWindow;
    startupInfo.ref.wShowWindow = SW_HIDE;

    final int created = CreateProcess(
      nullptr, // lpApplicationName: resolved from lpCommandLine instead
      cmdLine, // must be a mutable buffer — CreateProcess may write to it
      nullptr,
      nullptr,
      0, // bInheritHandles
      _kCreateNoWindow,
      nullptr,
      nullptr,
      startupInfo,
      processInfo,
    );

    if (created == 0) {
      AppLogger.instance.warn('hidden_process: CreateProcess failed (GetLastError=${GetLastError()})');
      return false;
    }

    final int hProcess = processInfo.ref.hProcess;
    try {
      final int waitResult = WaitForSingleObject(hProcess, timeout.inMilliseconds);
      if (waitResult != WAIT_OBJECT_0) {
        return false; // timed out or wait failed
      }
      final Pointer<Uint32> exitCode = calloc<Uint32>();
      try {
        GetExitCodeProcess(hProcess, exitCode);
        return exitCode.value == 0;
      } finally {
        calloc.free(exitCode);
      }
    } finally {
      CloseHandle(hProcess);
      CloseHandle(processInfo.ref.hThread);
    }
  } finally {
    calloc.free(cmdLine);
    calloc.free(startupInfo);
    calloc.free(processInfo);
  }
}
