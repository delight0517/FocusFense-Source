// Adaptive Usage-Based UI — §1.6 개정 (2026-08-20): "이 통계는 사용자에게
// 절대 안 보인다" 지시에 따라 진단 탭의 UsageDevPanel을 정상 내비게이션에서
// 뺐다(diagnostics_tab.dart 참고). 이 앱은 데스크톱 전용(ios/android 폴더가
// 저장소에 없음 — pubspec.yaml 확인됨)이므로 §1.6의 두 경로 중 "PC/웹 앱"
// 경로를 따른다: hub(git) 기반이 아닌 로컬 SQLite 앱이라
// `%LocalAppData%\LaunchPad\` 아래에 이 앱 slug(`usage_export_timer1.json`,
// LaunchPad WPF 쪽의 `task_queue.json`/`telegram.json`과 같은 평평한 명명
// 관례)로 파일 하나를 쓴다 — 새 UI 없이, 자연스러운 트리거(앱 실제 종료
// 시점)에서만.
//
// 이 파일이 곧 timer1의 "USAGE_REGISTRY" — 어떤 (scope, id)가 추적되고
// 있는지, 각각의 kind(§1.5)가 무엇인지 한곳에서 감사할 수 있는 목록이다.
// diagnostics_tab.dart가 예전에 UsageDevPanel에 넘기던 scope/liveIds
// 선언과 동일한 집합(설정 탭 그룹은 §1.7 감사로 새로 생긴 sec.* semantic id
// 사용)을 그대로 옮겨왔다 — 각 화면의 실제 등록 지점(main_view.dart,
// settings_tab.dart, stats_tab.dart, log_tab.dart)과 별개로 하나 더
// 유지하는 게 아니라, 그 화면들이 이미 만들어 둔 UsageTrackerEngine 인스턴스
// (scope 문자열 하나당 하나, UiUsageService가 싱글턴으로 캐싱)를 그대로
// 재사용해서 읽기만 한다.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'ui_usage_service.dart';
import 'usage_tracker_engine.dart';

class _UsageExportScope {
  const _UsageExportScope(this.scope, this.config, this.liveIds);
  final String scope;
  final AdaptiveScopeConfig config;
  final List<String> liveIds;
}

/// 이 앱의 LaunchPad 등록 slug와 일치시킨다 (23_app_Releaser/CLAUDE.md의
/// releasepilot-hub 슬러그 `launchpad`와는 별개 — 이건 timer1 자기 자신을
/// 가리키는 파일명이라 프로젝트 폴더명을 그대로 slug로 쓴다).
const String _kAppSlug = 'timer1';

final List<_UsageExportScope> _kExportScopes = <_UsageExportScope>[
  _UsageExportScope(
    'main_tabs',
    const AdaptiveScopeConfig(neverCollapseIds: <String>{'timer'}, kind: UsageKind.tab),
    const <String>['timer', 'log', 'stats', 'settings', 'diagnostics'],
  ),
  _UsageExportScope(
    'settings_sections',
    const AdaptiveScopeConfig(kind: UsageKind.section),
    const <String>[
      'sec.timer_goals',
      'sec.break_lock',
      'sec.tag_autoclassify',
      'sec.appearance_window',
      'sec.system_integration',
      'sec.device_sync',
    ],
  ),
  _UsageExportScope(
    'study_mode_controls',
    const AdaptiveScopeConfig(kind: UsageKind.action),
    const <String>['study_mode_toggle', 'study_mode_presets', 'study_mode_focus_slider', 'study_mode_break_slider'],
  ),
  _UsageExportScope(
    'stats_blocks',
    const AdaptiveScopeConfig(kind: UsageKind.section),
    const <String>['summary_cards', 'tag_10000h', 'tag_pie', 'week_bar', 'tag_monthly'],
  ),
  _UsageExportScope(
    'log_controls',
    const AdaptiveScopeConfig(kind: UsageKind.action),
    const <String>['today_app_usage'],
  ),
];

/// Writes a single JSON summary of every tracked usage scope to
/// `%LocalAppData%\LaunchPad\usage_export_timer1.json`. Best-effort and
/// entirely local — never throws, never blocks app shutdown; a failure here
/// must not be able to delay/break the real quit path in main.dart.
class UsageExportService {
  UsageExportService._();
  static final UsageExportService instance = UsageExportService._();

  Future<String?> exportToLaunchPad() async {
    try {
      final String? localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null || localAppData.isEmpty) return null;
      final Directory dir = Directory(p.join(localAppData, 'LaunchPad'));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final List<Map<String, Object?>> scopesOut = <Map<String, Object?>>[];
      for (final _UsageExportScope s in _kExportScopes) {
        final UsageTrackerEngine engine = await UiUsageService.instance.engineFor(s.scope, s.config);
        final DevPanelStats stats = engine.devPanelStats(s.liveIds);
        scopesOut.add(<String, Object?>{
          'scope': s.scope,
          // §1.5 — 절대 합산하지 않고 별도 필드로.
          'navigationTotal': stats.navigationTotal,
          'outcomeTotal': stats.outcomeTotal,
          'rows': <Map<String, Object?>>[
            for (final DevPanelRow r in stats.rows)
              <String, Object?>{
                'id': r.id,
                'kind': r.kind.name,
                'count': r.count,
                'outcomeCount': r.outcomeCount,
                'score': double.parse(r.score.toStringAsFixed(2)),
                'trend': r.trend.name,
                'isDead': r.isDead,
                'isCooling': r.isCooling,
                'lastVisitedAt': r.lastVisitedAt,
              },
          ],
        });
      }

      final Map<String, Object?> payload = <String, Object?>{
        'app': _kAppSlug,
        'exportedAtUtc': DateTime.now().toUtc().toIso8601String(),
        'scopes': scopesOut,
      };

      final File out = File(p.join(dir.path, 'usage_export_$_kAppSlug.json'));
      await out.writeAsString(const JsonEncoder.withIndent('  ').convert(payload));
      AppLogger.instance.info('usage_export: wrote ${out.path}');
      return out.path;
    } catch (e) {
      // Best-effort diagnostics-only feature — never let a write failure
      // (locked file, missing env var, disk full) surface to the caller.
      AppLogger.instance.info('usage_export: failed ($e) — ignored, best-effort only');
      return null;
    }
  }
}
