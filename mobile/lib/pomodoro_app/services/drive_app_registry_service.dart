import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'icloud_sync_service.dart';

/// "새로 만들어지는 앱도 자동으로 등록되도록" (2026-08-01 user request): a
/// zero-config, zip-free registry of every app sharing this Drive account —
/// each app writes a small heartbeat file describing itself, and any app
/// (or a human/Claude session) can list `AppRegistry/apps/*.json` to see
/// what else is out there, without anyone manually zipping and handing
/// files back and forth (the `PomodoroSync/requests/open|done` convention
/// this replaces the manual-handoff need for, though that specific folder
/// is left alone — see APP_REGISTRY_SPEC.md).
///
/// Layout, at the shared Drive root (sibling to `PomodoroSync/`,
/// `LaunchPadSync/`, etc — NOT inside this app's own subfolder):
/// ```
/// AppRegistry/
///   SPEC.md                 <- convention doc, human/Claude-readable
///   apps/
///     vintage_pomodoro_windows.json   <- this app writes ONLY this file
///     launchpad_windows.json          <- LaunchPad would write only this
///     <future-app-id>.json            <- any new app, once it adopts the spec
///   requests/
///     <target-app-id>/
///       open/*.md            <- pending cross-app asks
///       done/*.md            <- resolved ones (mover renames/moves file)
/// ```
///
/// Design choice: one file PER APP, each app the sole writer of its own
/// file — never a single shared registry.json with read-modify-write,
/// which would race the moment two apps heartbeat around the same time.
/// Same reasoning as [IcloudSyncService]'s per-device `state_*.json` files.
class DriveAppRegistryService {
  DriveAppRegistryService._();
  static final DriveAppRegistryService instance = DriveAppRegistryService._();

  /// Stable across reinstalls/rebuilds — other apps/sessions key off this,
  /// not the display name (which can change).
  static const String kThisAppId = 'vintage_pomodoro_windows';
  static const String kRegistryFolderName = 'AppRegistry';
  static const Duration kHeartbeatInterval = Duration(minutes: 2);

  Timer? _timer;

  void start() {
    _timer?.cancel();
    unawaited(_heartbeatOnce());
    _timer = Timer.periodic(kHeartbeatInterval, (_) => unawaited(_heartbeatOnce()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<Directory?> _appsDir() async {
    final String? root = await IcloudSyncService.instance.resolveDriveRootPath();
    if (root == null) return null;
    try {
      final Directory dir = Directory(p.join(root, kRegistryFolderName, 'apps'));
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } catch (e) {
      AppLogger.instance.warn('app_registry: apps dir unavailable: $e');
      return null;
    }
  }

  Future<void> _heartbeatOnce() async {
    final Directory? dir = await _appsDir();
    if (dir == null) return;
    try {
      await _ensureSpecDoc(dir.parent);
      final PackageInfo info = await PackageInfo.fromPlatform();
      final Map<String, Object?> entry = <String, Object?>{
        'appId': kThisAppId,
        'displayName': 'Vintage Pomodoro (Windows)',
        'platform': 'windows',
        'purpose': '포모도로 타이머 — Mac/Windows 상태 동기화 + 크로스앱 요청 교환',
        'version': '${info.version}+${info.buildNumber}',
        'syncSubfolder': IcloudSyncService.kSyncFolderName,
        'lastSeenAt': DateTime.now().toIso8601String(),
      };
      final File out = File(p.join(dir.path, '$kThisAppId.json'));
      final File tmp = File('${out.path}.tmp');
      await tmp.writeAsString(jsonEncode(entry));
      await tmp.rename(out.path);
    } catch (e) {
      AppLogger.instance.warn('app_registry: heartbeat failed: $e');
    }
  }

  /// Every OTHER app's registry entry currently on the shared drive (this
  /// app's own entry is excluded) — lets 설정/진단 UI show "지금 이 드라이브에
  /// 등록된 다른 앱들" without needing to know their names in advance.
  Future<List<Map<String, Object?>>> listOtherApps() async {
    final Directory? dir = await _appsDir();
    if (dir == null) return const <Map<String, Object?>>[];
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    try {
      await for (final FileSystemEntity entity in dir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        if (p.basenameWithoutExtension(entity.path) == kThisAppId) continue;
        try {
          final Object? decoded = jsonDecode(await entity.readAsString());
          if (decoded is Map<String, Object?>) out.add(decoded);
        } catch (_) {
          continue; // one corrupted heartbeat file shouldn't hide the rest
        }
      }
    } catch (e) {
      AppLogger.instance.warn('app_registry: listOtherApps failed: $e');
    }
    return out;
  }

  /// Writes the convention doc once (never overwrites — the first app to
  /// arrive on a fresh Drive account seeds it; every app after that just
  /// reads it). Any Claude session working on a NEW app can read this file
  /// and copy the ~30-line heartbeat pattern instead of asking the user to
  /// hand-carry a zip.
  Future<void> _ensureSpecDoc(Directory registryRoot) async {
    final File spec = File(p.join(registryRoot.path, 'SPEC.md'));
    if (await spec.exists()) return;
    await spec.writeAsString('''
# AppRegistry — 이 드라이브를 공유하는 앱들의 자동 등록 규약

이 폴더는 같은 클라우드 드라이브(Google Drive/OneDrive/iCloud Drive/Dropbox)를 쓰는
여러 앱이 **서로를 자동으로 발견**하고, **zip 파일을 수동으로 주고받지 않고도** 피드백/요청을
교환하기 위한 공용 규약입니다. 최초 구현: Vintage Pomodoro(Windows), 2026-08-01.

## 1. 자동 등록 (하트비트)

각 앱은 시작 시 + 2분마다 `apps/<자기_appId>.json` 딱 하나만 씁니다 — 다른 앱 파일은
절대 건드리지 않습니다 (동시 쓰기 충돌 방지, 공용 registry.json 하나를 여럿이 같이
고치는 방식이 아님).

```json
{
  "appId": "고유_안정_id (예: vintage_pomodoro_windows)",
  "displayName": "사람이 보는 이름",
  "platform": "windows | macos | ios | web 등",
  "purpose": "이 앱이 뭘 하는지 한 줄",
  "version": "1.2.3+45",
  "syncSubfolder": "이 앱 전용 동기화 폴더 이름 (있다면)",
  "lastSeenAt": "ISO8601 timestamp — 매 하트비트마다 갱신"
}
```

다른 앱이 이미 등록돼 있는지 확인하려면 `apps/*.json`을 나열해서 읽으면 됩니다.
`lastSeenAt`이 오래됐으면(예: 30분+) 그 앱이 지금 꺼져있다고 판단해도 됩니다 — 파일
자체는 지우지 않습니다(마지막으로 알려진 정보를 보존).

## 2. 앱 간 요청 교환 (zip 없이)

`requests/<대상_appId>/open/*.md`에 마크다운 파일 하나 = 요청 하나. 처리한 쪽이
`## 응답` 섹션을 추가하고 파일을 `requests/<대상_appId>/done/`으로 옮깁니다.
(Pomodoro↔Mac 기존 `PomodoroSync/requests/`는 별개로 계속 그대로 씁니다 — 이 새
`AppRegistry/requests/`는 앞으로 등록될 새 앱들을 위한 것입니다.)

## 3. 새 앱을 이 규약에 합류시키려면

1. 앱 시작 시 위 1번 JSON 형태로 `AppRegistry/apps/<앱ID>.json`을 몇 분마다 갱신하는
   코드를 추가 (Vintage Pomodoro의 `DriveAppRegistryService`가 참고 구현, ~100줄).
2. 필요하면 `AppRegistry/requests/<자기_appId>/open/`을 주기적으로 확인해서 새 요청에
   응답.

이게 다입니다 — 별도 서버도, API 키도 필요 없고, 사용자가 매번 zip을 만들어서 전달할
필요도 없어집니다.
''');
    AppLogger.instance.info('app_registry: seeded SPEC.md at ${spec.path}');
  }
}
