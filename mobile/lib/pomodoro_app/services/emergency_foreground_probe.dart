import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'emergency_process_policy.dart';

/// Check only the foreground window's process for the single installed
/// companion app. No process/window sweep is performed.
bool isEmergencyProcessForeground(String expectedProcessName) {
  if (!Platform.isWindows || expectedProcessName.trim().isEmpty) return false;
  final int window = GetForegroundWindow();
  if (window == 0) return false;
  final Pointer<Uint32> processId = calloc<Uint32>();
  try {
    if (GetWindowThreadProcessId(window, processId) == 0 ||
        processId.value == 0) {
      return false;
    }
    final int process = OpenProcess(
      PROCESS_QUERY_LIMITED_INFORMATION,
      0,
      processId.value,
    );
    if (process == 0) return false;
    try {
      final Pointer<Uint16> path = calloc<Uint16>(MAX_PATH);
      final Pointer<Uint32> length = calloc<Uint32>()..value = MAX_PATH;
      try {
        if (QueryFullProcessImageName(process, 0, path.cast<Utf16>(), length) ==
            0) {
          return false;
        }
        return matchesEmergencyProcess(
          path.cast<Utf16>().toDartString(),
          expectedProcessName,
        );
      } finally {
        calloc.free(path);
        calloc.free(length);
      }
    } finally {
      CloseHandle(process);
    }
  } finally {
    calloc.free(processId);
  }
}

/// Show the break timer above other windows without taking foreground focus.
bool showBreakTimerWithoutActivation() {
  if (!Platform.isWindows) return false;
  final Pointer<Utf16> title = 'Vintage Pomodoro'.toNativeUtf16();
  final Pointer<Uint32> processId = calloc<Uint32>();
  try {
    final int window = FindWindow(nullptr, title);
    if (window == 0 ||
        GetWindowThreadProcessId(window, processId) == 0 ||
        processId.value != GetCurrentProcessId()) {
      return false;
    }
    ShowWindow(window, SW_SHOWNOACTIVATE);
    return SetWindowPos(
          window,
          HWND_TOPMOST,
          0,
          0,
          0,
          0,
          SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
        ) !=
        0;
  } finally {
    calloc.free(title);
    calloc.free(processId);
  }
}
