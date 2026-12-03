import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A single build's identity: the `build_info.json` file the build script
/// (`scripts/build_and_relaunch.ps1`) writes next to the freshly built
/// `.exe` every time it runs. [buildId] is a fresh timestamp+random string
/// per build — never reused — so "is there a newer build on disk" is a
/// simple string-inequality check, not a version-number comparison that
/// can go stale if a build script bug ever reuses/forgets to bump it.
class BuildInfo {
  const BuildInfo({required this.buildId, required this.builtAt});
  final String buildId;
  final DateTime? builtAt;

  static BuildInfo? tryParse(String json) {
    try {
      final Object? decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      final String? id = decoded['buildId'] as String?;
      if (id == null || id.isEmpty) return null;
      final String? builtAtStr = decoded['builtAt'] as String?;
      return BuildInfo(buildId: id, builtAt: builtAtStr == null ? null : DateTime.tryParse(builtAtStr));
    } catch (_) {
      return null;
    }
  }
}

/// Reads the build marker written by the build script, and independently
/// tracks the running executable's own last-modified time — belt-and-
/// suspenders against the exact failure mode the user flagged: "버전 넘버
/// (껍데기)가 똑같아서 업뎃을 못하는" (a build script bug leaves buildId
/// unchanged even though the binary actually changed). If either signal
/// moves, [AppUpdateService] treats it as an update.
class BuildInfoService {
  BuildInfoService._();
  static final BuildInfoService instance = BuildInfoService._();

  static const String kFileName = 'build_info.json';

  String get _exeDir => p.dirname(Platform.resolvedExecutable);

  File get _infoFile => File(p.join(_exeDir, kFileName));
  File get _exeFile => File(Platform.resolvedExecutable);

  Future<BuildInfo?> readCurrent() async {
    try {
      if (!await _infoFile.exists()) return null;
      final String text = await _infoFile.readAsString();
      return BuildInfo.tryParse(text);
    } catch (_) {
      return null;
    }
  }

  Future<DateTime?> exeModifiedAt() async {
    try {
      if (!await _exeFile.exists()) return null;
      return (await _exeFile.stat()).modified;
    } catch (_) {
      return null;
    }
  }
}
