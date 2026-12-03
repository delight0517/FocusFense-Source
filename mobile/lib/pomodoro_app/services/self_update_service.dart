import 'dart:async';
import 'dart:io';

import 'app_logger.dart';

/// "자체 재빌드" 버튼 (2026-07-29, 사용자 요청) — 앱 안에서 바로 최신 소스로
/// 안전하게 재빌드+재시작. 패턴은 이 PC의 다른 프로젝트 `devtool/17AppDelete`
/// ("Delete Fix" 앱)의 셀프 업데이터를 그대로 이식한 것 — 사용자가 명시적으로
/// "fix라는 앱이 빌드를 안전히 하는 방법을 모방해달라"고 요청함.
///
/// 왜 이렇게 해야 하는가: Windows에서는 실행 중인 프로세스가 자기 자신의 exe
/// 파일을 직접 덮어쓸 수 없다(파일이 잠겨 있음). 그래서 이 앱은 (1) 자기
/// PID를 인자로 넘긴 **분리(detached)·숨김(Hidden) 헬퍼 프로세스**를 먼저
/// 띄우고, (2) 스스로 `exit(0)`으로 종료한다. 헬퍼([scripts/self_update_silent.ps1])는
/// 그 PID가 **실제로 사라진 걸 폴링으로 확인한 뒤에만** 빌드를 시작 —
/// "일단 죽여놓고 되길 바라는" 경쟁 상태가 아니라, 확인 후 진행하는 순서가
/// 보장된다. 빌드 자체는 이 저장소의 유일한 빌드 경로인
/// `scripts/build_and_relaunch.ps1`을 그대로 위임 호출 — analyze/빌드
/// 락/6VPN 워치독 일시정지 등 기존 안전장치를 전부 그대로 재사용하고,
/// 여기서 빌드 로직을 중복 구현하지 않는다.
class SelfUpdateService {
  SelfUpdateService._();
  static final SelfUpdateService instance = SelfUpdateService._();

  /// Log file the helper script writes to — surfaced in 설정 tab so a failed
  /// self-update isn't a silent dead end (the app that would show the error
  /// is, by definition, the one that just closed).
  String? get lastUpdateLogPath {
    final String? local = Platform.environment['LOCALAPPDATA'];
    if (local == null || local.isEmpty) return null;
    return '$local${Platform.pathSeparator}Vintage Pomodoro${Platform.pathSeparator}last_self_update.log';
  }

  Future<String?> readLastUpdateLogTail({int maxLines = 20}) async {
    final String? path = lastUpdateLogPath;
    if (path == null) return null;
    final File f = File(path);
    if (!await f.exists()) return null;
    try {
      final List<String> lines = await f.readAsLines();
      final int start = (lines.length - maxLines).clamp(0, lines.length);
      return lines.sublist(start).join('\n');
    } catch (e) {
      AppLogger.instance.warn('self_update: failed to read log: $e');
      return null;
    }
  }

  /// Walks up from the running exe's folder looking for `pubspec.yaml` +
  /// `scripts/` — avoids hardcoding "5 parents up from Release" (fragile if
  /// the build output layout ever changes), same self-verifying spirit as
  /// this repo's other diagnose_*.ps1 scripts (auto-detect, don't assume).
  String? _findRepoRoot() {
    Directory dir = File(Platform.resolvedExecutable).parent;
    for (int i = 0; i < 8; i++) {
      final bool hasPubspec = File('${dir.path}${Platform.pathSeparator}pubspec.yaml').existsSync();
      final bool hasScripts = Directory('${dir.path}${Platform.pathSeparator}scripts').existsSync();
      if (hasPubspec && hasScripts) return dir.path;
      final Directory parent = dir.parent;
      if (parent.path == dir.path) break; // reached filesystem root
      dir = parent;
    }
    return null;
  }

  /// Spawns the detached self-update helper and exits this process. Returns
  /// false (without exiting) if the helper couldn't even be spawned — e.g.
  /// not on Windows, or running from a location with no sibling repo
  /// checkout (a plain installed copy with no `scripts/` folder). On
  /// success this function never returns (the process exits).
  Future<bool> triggerSelfRebuild() async {
    if (!Platform.isWindows) {
      AppLogger.instance.warn('self_update: not supported outside Windows');
      return false;
    }
    final String? repoRoot = _findRepoRoot();
    if (repoRoot == null) {
      AppLogger.instance.warn('self_update: could not locate repo root (pubspec.yaml + scripts/) above ${Platform.resolvedExecutable}');
      return false;
    }
    final File script = File('$repoRoot${Platform.pathSeparator}scripts${Platform.pathSeparator}self_update_silent.ps1');
    if (!await script.exists()) {
      AppLogger.instance.warn('self_update: helper script not found at ${script.path}');
      return false;
    }

    final String sysRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final String psExe = '$sysRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';

    try {
      AppLogger.instance.info('self_update: spawning detached rebuild helper (waitPid=$pid, root=$repoRoot)');
      await Process.start(
        psExe,
        <String>[
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          script.path,
          '-WaitForPid',
          '$pid',
        ],
        workingDirectory: repoRoot,
        mode: ProcessStartMode.detached,
      );
      // Give the helper a moment to actually start (and start polling for
      // this PID) before we vanish — mirrors Delete Fix's own delay.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      // This is a planned handoff to the detached updater, so Windows' logon
      // task must not treat it as a crash and start a second old-build copy.
      exit(0);
    } catch (e) {
      AppLogger.instance.warn('self_update: spawn failed: $e');
      return false;
    }
  }
}
