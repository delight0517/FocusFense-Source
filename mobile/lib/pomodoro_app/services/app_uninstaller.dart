import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'hidden_process_launcher.dart';

class UninstallAudit {
  const UninstallAudit({
    required this.ready,
    required this.blockers,
    required this.reportPath,
  });
  final bool ready;
  final List<String> blockers;
  final String reportPath;
}

/// Runs the packaged Windows remover from an operation folder outside app data.
class AppUninstaller {
  AppUninstaller._();
  static final AppUninstaller instance = AppUninstaller._();
  static const String _asset = 'scripts/uninstall.ps1';

  Future<String> _stage(String operationId) async {
    final String local =
        Platform.environment['LOCALAPPDATA'] ??
        (throw StateError('LOCALAPPDATA is unavailable'));
    final Directory operation = Directory(
      p.join(local, 'VintagePomodoroUninstall', 'operations', operationId),
    );
    await operation.create(recursive: true);
    final File script = File(p.join(operation.path, 'uninstall.ps1'));
    final ByteData data = await rootBundle.load(_asset);
    await script.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return script.path;
  }

  Future<UninstallAudit> audit() async {
    if (!Platform.isWindows) throw UnsupportedError('Windows only');
    final String id = DateTime.now().toUtc().toIso8601String().replaceAll(
      RegExp(r'[^0-9A-Za-z]'),
      '-',
    );
    final String script = await _stage(id);
    final String local = Platform.environment['LOCALAPPDATA']!;
    final String report = p.join(
      local,
      'VintagePomodoroUninstall',
      'operations',
      id,
      'result.json',
    );
    final bool ok = await runHiddenNoWindow(
      'powershell.exe -NoLogo -NoProfile -NonInteractive -File "${script.replaceAll('"', '`"')}" -Mode Audit -OperationId "$id" -ParentProcessId $pid',
      timeout: const Duration(minutes: 3),
    );
    if (!ok || !await File(report).exists())
      throw StateError('감사 보고서를 만들지 못했습니다. 기록: $report');
    final Map<String, dynamic> result =
        jsonDecode(await File(report).readAsString()) as Map<String, dynamic>;
    return UninstallAudit(
      ready: result['status'] == 'ready',
      blockers: (result['blockers'] as List<dynamic>? ?? const <dynamic>[])
          .cast<String>(),
      reportPath: report,
    );
  }

  Future<String> startRemoval(String reportPath) async {
    final Map<String, dynamic> audit =
        jsonDecode(await File(reportPath).readAsString())
            as Map<String, dynamic>;
    if (audit['status'] != 'ready') throw StateError('최신 감사가 준비 상태가 아닙니다.');
    final String id = audit['operationId'] as String;
    final String script = p.join(p.dirname(reportPath), 'uninstall.ps1');
    // The detached worker waits for this exact app process to exit. No execution-policy override is used.
    await Process.start('powershell.exe', <String>[
      '-NoLogo',
      '-NoProfile',
      '-NonInteractive',
      '-File',
      script,
      '-Mode',
      'Remove',
      '-OperationId',
      id,
      '-ParentProcessId',
      '$pid',
    ], mode: ProcessStartMode.detached);
    return p.join(p.dirname(reportPath), 'result.json');
  }
}
