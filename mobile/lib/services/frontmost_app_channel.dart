import 'dart:io' show Platform;
import 'dart:ffi';

import 'package:flutter/services.dart';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';

typedef _NtQueryInformationProcessNative = Int32 Function(
  IntPtr processHandle,
  Uint32 processInformationClass,
  Pointer<IntPtr> processInformation,
  Uint32 processInformationLength,
  Pointer<Uint32> returnLength,
);

typedef _NtQueryInformationProcessDart = int Function(
  int processHandle,
  int processInformationClass,
  Pointer<IntPtr> processInformation,
  int processInformationLength,
  Pointer<Uint32> returnLength,
);

/// Snapshot of [NSWorkspace.frontmostApplication] (macOS only).
final class FrontmostAppSnapshot {
  const FrontmostAppSnapshot({
    required this.bundleId,
    required this.localizedName,
    required this.processIdentifier,
    this.executablePath,
  });

  final String bundleId;
  final String localizedName;
  final int processIdentifier;

  /// Ephemeral Windows path used for local game classification only.
  final String? executablePath;
}

/// Native bridge for reading the frontmost app — used by [UsageTrackingService].
final class FrontmostAppChannel {
  FrontmostAppChannel._();
  static final FrontmostAppChannel instance = FrontmostAppChannel._();

  static const MethodChannel _channel = MethodChannel(
    'com.sixvpnblocker.app/frontmost',
  );

  Future<FrontmostAppSnapshot?> getFrontmost() async {
    if (Platform.isWindows) return _windowsFrontmost();
    if (!Platform.isMacOS) return null;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>('getFrontmost');
      if (raw is! Map) return null;
      final Map<Object?, Object?> m = raw;
      return FrontmostAppSnapshot(
        bundleId: '${m['bundleId'] ?? ''}',
        localizedName: '${m['localizedName'] ?? ''}',
        processIdentifier: (m['processIdentifier'] as int?) ?? 0,
      );
    } on MissingPluginException catch (e) {
      AppLogger.instance.warn('frontmost channel missing: $e');
      return null;
    } catch (e) {
      AppLogger.instance.warn('frontmost get failed: $e');
      return null;
    }
  }

  static bool isReadingWebViewHostExe(String exeName) {
    final String lower = exeName.trim().toLowerCase();
    return lower.contains('millie') ||
        lower.contains('aieducationalbook') ||
        lower.contains('selah');
  }

  /// Resolves embedded `msedgewebview2.exe` processes back to their hosting
  /// reading/writing app (such as `millie-desktop.exe`) using the parent chain.
  static String resolveReadingWebViewHostFromChain(
    String initialExe,
    Iterable<String> parentExes,
  ) {
    final String norm = initialExe.trim().toLowerCase();
    if (norm != 'msedgewebview2.exe') return norm;
    for (final String parent in parentExes) {
      if (isReadingWebViewHostExe(parent)) {
        return parent.trim().toLowerCase();
      }
    }
    return norm;
  }

  static final _NtQueryInformationProcessDart? _ntQueryInformationProcess =
      _loadNtQueryInformationProcess();

  static _NtQueryInformationProcessDart? _loadNtQueryInformationProcess() {
    if (!Platform.isWindows) return null;
    try {
      final DynamicLibrary ntdll = DynamicLibrary.open('ntdll.dll');
      return ntdll.lookupFunction<_NtQueryInformationProcessNative,
          _NtQueryInformationProcessDart>('NtQueryInformationProcess');
    } catch (_) {
      return null;
    }
  }

  static (String exe, String path)? _queryProcessExeAndPath(int pid) {
    if (pid <= 4) return null;
    final Pointer<Uint32> size = calloc<Uint32>()..value = 32768;
    final Pointer<Utf16> buffer = calloc<Uint16>(32768).cast<Utf16>();
    int process = 0;
    try {
      process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
      if (process == 0 ||
          QueryFullProcessImageName(process, 0, buffer, size) == 0) {
        return null;
      }
      final String path = buffer.toDartString(length: size.value);
      final String exe = path.replaceAll('\\', '/').split('/').last.toLowerCase();
      if (exe.isEmpty) return null;
      return (exe, path);
    } finally {
      if (process != 0) CloseHandle(process);
      calloc.free(buffer);
      calloc.free(size);
    }
  }

  static int? _queryParentPid(int pid) {
    final _NtQueryInformationProcessDart? query = _ntQueryInformationProcess;
    if (query == null || pid <= 4) return null;
    final int process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
    if (process == 0) return null;
    final Pointer<IntPtr> pbi = calloc<IntPtr>(6);
    final Pointer<Uint32> retLen = calloc<Uint32>();
    try {
      final int status = query(process, 0, pbi, sizeOf<IntPtr>() * 6, retLen);
      if (status < 0) return null;
      final int ppid = pbi[5];
      return ppid > 4 ? ppid : null;
    } finally {
      CloseHandle(process);
      calloc.free(retLen);
      calloc.free(pbi);
    }
  }

  FrontmostAppSnapshot? _windowsFrontmost() {
    final int rawHwnd = GetForegroundWindow();
    if (rawHwnd == 0) return null;
    final int rootHwnd = GetAncestor(rawHwnd, GA_ROOT);
    final int hwnd = rootHwnd != 0 ? rootHwnd : rawHwnd;
    final Pointer<Uint32> pid = calloc<Uint32>();
    try {
      GetWindowThreadProcessId(hwnd, pid);
      int effectivePid = pid.value;
      if (effectivePid == 0) return null;
      final (String, String)? initial = _queryProcessExeAndPath(effectivePid);
      if (initial == null) return null;
      (String, String) resolved = initial;
      if (resolved.$1 == 'msedgewebview2.exe') {
        int curPid = effectivePid;
        for (int hop = 0; hop < 6; hop++) {
          final int? ppid = _queryParentPid(curPid);
          if (ppid == null || ppid == curPid) break;
          final (String, String)? parentInfo = _queryProcessExeAndPath(ppid);
          if (parentInfo != null && isReadingWebViewHostExe(parentInfo.$1)) {
            effectivePid = ppid;
            resolved = parentInfo;
            break;
          }
          curPid = ppid;
        }
      }
      return FrontmostAppSnapshot(
        bundleId: 'win|${resolved.$1}',
        localizedName: resolved.$1,
        processIdentifier: effectivePid,
        executablePath: resolved.$2,
      );
    } finally {
      calloc.free(pid);
    }
  }
}
