import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'hidden_process_launcher.dart';

/// One running process row, used by the "실행 중인 앱에서 고르기" picker so the
/// user never has to type an exact .exe name by hand.
///
/// Ported from 6VPN_Image_Blocker's `WindowsProcessLister` (same idea: list
/// running processes, prefer the ones with a window, but still surface
/// windowless game launchers like Battle.net/Steam/Epic that a game session
/// depends on even though they never show a window themselves).
final class RunningProcessInfo {
  const RunningProcessInfo({
    required this.exeName,
    required this.pid,
    required this.windowTitle,
    this.executablePath,
  });

  final String exeName;
  final int pid;
  final String windowTitle;
  final String? executablePath;

  bool get hasWindow => windowTitle.isNotEmpty && windowTitle != 'N/A';

  String get displayLabel => hasWindow ? windowTitle : exeName;
}

/// Lists running processes on Windows so a picker screen can show them
/// instead of asking the user to type an exact executable name.
class WindowsProcessLister {
  WindowsProcessLister._();

  static final WindowsProcessLister instance = WindowsProcessLister._();

  List<RunningProcessInfo>? _cache;
  Future<List<RunningProcessInfo>>? _inflight;

  /// Windowless launchers that a "game session" depends on — surfaced even
  /// when the picker is filtered to "창이 있는 앱만" (has-window only), since
  /// these never own a foreground window themselves.
  static const Set<String> _gameBackgroundExes = <String>{
    'battle.net.exe',
    'agent.exe',
    'steam.exe',
    'steamwebhelper.exe',
    'epicgameslauncher.exe',
    'riotclientservices.exe',
  };

  List<RunningProcessInfo> peekCached() => _cache ?? const <RunningProcessInfo>[];

  Future<List<RunningProcessInfo>> refreshAsync() {
    return _inflight ??= _doFetch().whenComplete(() {
      _inflight = null;
    });
  }

  Future<List<RunningProcessInfo>> _doFetch() async {
    if (!Platform.isWindows) return const <RunningProcessInfo>[];
    try {
      return await _doFetchInner().timeout(
        const Duration(seconds: 10),
        onTimeout: () => _cache ?? const <RunningProcessInfo>[],
      );
    } catch (e, st) {
      if (kDebugMode) debugPrint('WindowsProcessLister fetch failed: $e\n$st');
      return _cache ?? const <RunningProcessInfo>[];
    }
  }

  Future<List<RunningProcessInfo>> _doFetchInner() async {
    const String preamble =
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
        "\$OutputEncoding = [System.Text.Encoding]::UTF8; "
        "\$ProgressPreference = 'SilentlyContinue'; ";
    const String windowed =
        "Get-Process | Where-Object { \$_.MainWindowHandle -ne 0 -and \$_.MainWindowTitle.Length -gt 0 } | "
        "Select-Object Id,ProcessName,MainWindowTitle,@{N='Path';E={\$_.Path}}";
    final String backgroundNames = _gameBackgroundExes
        .map((String e) => e.replaceAll('.exe', ''))
        .map((String e) => "'$e'")
        .join(',');
    final String background =
        "Get-Process -Name $backgroundNames -ErrorAction SilentlyContinue | "
        "Select-Object Id,ProcessName,@{N='MainWindowTitle';E={''}},@{N='Path';E={\$_.Path}}";

    // @incident 2026-07-29 ("컴퓨터를 키자 계속 푸른색 터미널이 떠서"): switched from
    // `Process.run(..., '-WindowStyle', 'Hidden', ...)` to the
    // `CREATE_NO_WINDOW`-based [runHiddenNoWindow] (see its doc — the
    // `-WindowStyle Hidden` flag is not reliably honored on this class of
    // machine). That helper only reports exit-success, not stdout, so the
    // script writes its JSON to a temp file instead of stdout, read back
    // here once the process exits.
    final Directory tmpDir = await getTemporaryDirectory();
    final File outFile = File(p.join(tmpDir.path, 'vp_process_list_${DateTime.now().microsecondsSinceEpoch}.json'));
    final String escapedOut = outFile.path.replaceAll("'", "''");
    final String pipeline =
        "(@($windowed) + @($background) | ConvertTo-Json -Compress -Depth 3) | "
        "Out-File -LiteralPath '$escapedOut' -Encoding utf8";

    File? scriptFile;
    try {
      scriptFile = File(p.join(tmpDir.path, 'vp_process_list_${DateTime.now().microsecondsSinceEpoch}.ps1'));
      await scriptFile.writeAsString(preamble + pipeline);
      final String commandLine = 'powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass '
          '-WindowStyle Hidden -File "${scriptFile.path}"';
      final bool ok = await runHiddenNoWindow(commandLine, timeout: const Duration(seconds: 8));
      if (!ok || !await outFile.exists()) {
        return _cache ?? const <RunningProcessInfo>[];
      }
      final String stdout = (await outFile.readAsString()).trim();
      final List<RunningProcessInfo> parsed = _parse(stdout);
      final List<RunningProcessInfo> filtered = _filterNoise(parsed);
      _cache = filtered;
      return filtered;
    } finally {
      try {
        await scriptFile?.delete();
      } catch (_) {
        /* best-effort cleanup */
      }
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {
        /* best-effort cleanup */
      }
    }
  }

  List<RunningProcessInfo> _parse(String stdout) {
    if (stdout.isEmpty) return const <RunningProcessInfo>[];
    Object? decoded;
    try {
      decoded = jsonDecode(stdout);
    } catch (_) {
      return const <RunningProcessInfo>[];
    }
    final List<dynamic> rows = <dynamic>[];
    if (decoded is List<dynamic>) {
      rows.addAll(decoded);
    } else if (decoded is Map<String, dynamic>) {
      rows.add(decoded);
    }

    final List<RunningProcessInfo> out = <RunningProcessInfo>[];
    final Set<String> seen = <String>{};
    for (final dynamic row in rows) {
      if (row is! Map<String, dynamic>) continue;
      final String name = ((row['ProcessName'] as String?) ?? '').trim();
      final int pid = (row['Id'] as num?)?.toInt() ?? 0;
      final String title = ((row['MainWindowTitle'] as String?) ?? '').trim();
      if (name.isEmpty) continue;
      final String exe = '${name.toLowerCase()}.exe';
      if (seen.contains(exe)) continue;
      seen.add(exe);
      final String pathRaw = ((row['Path'] as String?) ?? '').trim();
      out.add(RunningProcessInfo(
        exeName: exe,
        pid: pid,
        windowTitle: title,
        executablePath: pathRaw.isEmpty ? null : pathRaw,
      ));
    }
    out.sort((RunningProcessInfo a, RunningProcessInfo b) {
      final int c = a.displayLabel.toLowerCase().compareTo(b.displayLabel.toLowerCase());
      if (c != 0) return c;
      return a.exeName.compareTo(b.exeName);
    });
    return out;
  }

  List<RunningProcessInfo> _filterNoise(List<RunningProcessInfo> rows) {
    const Set<String> noise = <String>{
      'svchost.exe',
      'runtimebroker.exe',
      'dllhost.exe',
      'conhost.exe',
      'sihost.exe',
      'searchhost.exe',
      'system.exe',
      'registry.exe',
      'smss.exe',
      'csrss.exe',
      'wininit.exe',
      'services.exe',
      'lsass.exe',
      'fontdrvhost.exe',
      'dwm.exe',
      'explorer.exe',
      'textinputhost.exe',
    };
    return rows.where((RunningProcessInfo r) => !noise.contains(r.exeName)).toList();
  }
}
