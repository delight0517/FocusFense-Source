import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/lock_exception_intent.dart';
import '../../widgets/class_lock_preparation_editor.dart';
import '../../modules/focus_rest/focus_rest_module_host.dart';
import '../../services/app_settings_controller.dart';
import '../../services/autostart_service.dart';
import '../../services/cloud_account_service.dart';
import '../../services/daily_goal_controller.dart';
import '../../services/game_reward_service.dart';
import '../../services/i18n_service.dart';
import '../../services/icloud_sync_service.dart';
import '../../services/idle_hide_controller.dart';
import '../../services/lock_exception_service.dart';
import '../../services/mac_sync_service.dart';
import '../../services/release_update_check_service.dart';
import '../../services/session_duration_controller.dart';
import '../../services/session_repository.dart';
import '../../services/app_update_service.dart';
import '../../services/archived_settings_restore_service.dart';
import '../uninstall_sheet.dart';
import '../../services/settings_navigation_controller.dart';
import '../../services/settings_service.dart';
import '../../services/six_vpn_bridge_service.dart';
import '../../services/ui_friction_service.dart';
import '../../services/ui_usage_service.dart';
import '../../services/usage_tracker_engine.dart';
import '../../services/wifi_sync_service.dart';
import '../../theme/adaptive_emphasis.dart';
import '../../theme/vintage_theme.dart';
import '../../utils/time_format.dart';
import '../../widgets/adaptive_tier_wrapper.dart';
import '../../widgets/duration_override_editor.dart';
import '../../widgets/no_lock_schedule_editor.dart';
import '../../widgets/pomodoro_schedule_overview.dart';
import '../../widgets/scheduled_break_editor.dart';
import '../../widgets/wake_lock_editor.dart';
import '../../widgets/study_mode_presets_editor.dart';
import '../running_apps_picker_screen.dart';
import '../feedback_dialog.dart';

enum _WifiSyncStatus { idle, scanning, found, failed }

// Adaptive Usage-Based UI (23_app_Releaser/files/Adaptive_UI_Usage_Blueprint.md)
// — 최상위 그룹 6개는 'settings_sections' 스코프, "공부 집중 모드" 섹션 내부
// 컨트롤은 'study_mode_controls' 스코프로 재귀 적용해 패턴을 증명한다.
const AdaptiveScopeConfig _kSettingsSectionsConfig = AdaptiveScopeConfig(
  kind: UsageKind.section,
);
const ScopeSpec _kSettingsSectionsScope = ScopeSpec(
  'settings_sections',
  _kSettingsSectionsConfig,
);

// §1.5 개정 — 이 스코프의 대부분은 단순 조작(action)이지만, 실제로 값을
// 바꿔 저장하는 3개 id(study_mode_toggle/study_mode_focus_slider/
// study_mode_break_slider)는 _recordStudyModeOutcome에서 개별적으로
// UsageKind.outcome으로 승격된다(engine.recordOutcome이 그 id만 덮어씀).
const AdaptiveScopeConfig _kStudyModeConfig = AdaptiveScopeConfig(
  kind: UsageKind.action,
);
const ScopeSpec _kStudyModeScope = ScopeSpec(
  'study_mode_controls',
  _kStudyModeConfig,
);

// §1.7 개정 (2026-08-20) — 감사 결과: 이 6개 그룹은 원래 한글 제목(title) 그
// 자체를 usage-tracking key로 썼다(예: recordVisit('타이머 & 목표')). 이건
// 부품 A의 "키는 의미 기반, 라벨 기반 아님" 규칙 위반 — 문구가 바뀌면 그
// 그룹의 누적 통계가 고아가 된다. title은 계속 로컬 UI 상태(펼침 여부,
// GlobalKey, 스크롤 이동)의 키로 쓰되, usage 엔진에는 이 안정적 id로만
// 기록한다.
const Map<String, String> _kSectionUsageIdByTitle = <String, String>{
  '타이머 & 목표': 'sec.timer_goals',
  '휴식 & 잠금': 'sec.break_lock',
  '태그 자동 분류': 'sec.tag_autoclassify',
  '외형 & 창': 'sec.appearance_window',
  '시스템 연동': 'sec.system_integration',
  '기기 간 동기화': 'sec.device_sync',
};
String _sectionUsageId(String title) => _kSectionUsageIdByTitle[title] ?? title;

// ---------------------------------------------------------------------------
// 설정 검색 (2026-08-20) — 이름으로 설정 항목을 찾는 검색창. 한글 동의어 매칭을
// 지원한다("세팅"으로 검색해도 "설정"이라고 적힌 항목이 걸리도록) — 무거운
// fuzzy-search 라이브러리 없이, 로컬 동의어 그룹 + 부분 문자열 매칭만으로
// 충분하다는 판단(설정 항목 수가 수십 개 규모라 정교한 랭킹이 필요 없음).
// 항목은 실제 화면에 있는 라벨을 그대로 등록해 유지보수 시 라벨이 바뀌면 여기도
// 같이 고치면 된다는 게 명확하도록 했다(자동 추출 대신 수동 목록).
class _SettingSearchEntry {
  const _SettingSearchEntry(this.label, this.group);
  final String label;
  final String group;
}

final List<_SettingSearchEntry> _kSettingSearchEntries = <_SettingSearchEntry>[
  // 그룹 제목 자체도 검색 대상 — 그룹 이름만 알아도 바로 이동 가능하게.
  _SettingSearchEntry('타이머 & 목표', '타이머 & 목표'),
  _SettingSearchEntry('휴식 & 잠금', '휴식 & 잠금'),
  _SettingSearchEntry('수업 전·수업 중 잠금 면제 준비 시간', '휴식 & 잠금'),
  _SettingSearchEntry('태그 자동 분류', '태그 자동 분류'),
  _SettingSearchEntry('외형 & 창', '외형 & 창'),
  _SettingSearchEntry('시스템 연동', '시스템 연동'),
  _SettingSearchEntry('기기 간 동기화', '기기 간 동기화'),
  // 개별 항목 (settings_tab.dart의 실제 title: Text(...) 라벨과 동일).
  _SettingSearchEntry('앱 감지 자동 연장 켜기', '타이머 & 목표'),
  _SettingSearchEntry('작업 시작하면 자동으로 집중 타이머 시작', '타이머 & 목표'),
  _SettingSearchEntry('자리비움 표시와 휴식 시간 인정', '타이머 & 목표'),
  _SettingSearchEntry('저장 허용 시간 (기기 간 동기화)', '타이머 & 목표'),
  _SettingSearchEntry('잠금 기능 전체 일시 중지', '휴식 & 잠금'),
  _SettingSearchEntry('휴식 중 일시정지 허용', '휴식 & 잠금'),
  _SettingSearchEntry('마우스 흔들어서 일시정지', '휴식 & 잠금'),
  _SettingSearchEntry('휴식 중 실제 잠금 (키보드·마우스 차단)', '휴식 & 잠금'),
  _SettingSearchEntry('마지막 2분 동결 (색 고정 + 수정 방지)', '휴식 & 잠금'),
  _SettingSearchEntry('휴식 시간에 화면 잠금 (Win+L과 동일, 로그아웃 아님)', '휴식 & 잠금'),
  _SettingSearchEntry('통화 중 강제 잠금 해제 사용', '휴식 & 잠금'),
  _SettingSearchEntry('휴식 음악 재생', '휴식 & 잠금'),
  _SettingSearchEntry('사용 안 할 때 위젯 자동 숨김', '외형 & 창'),
  _SettingSearchEntry('항상 켜놓기', '외형 & 창'),
  _SettingSearchEntry('부팅 시 자동 실행', '시스템 연동'),
  _SettingSearchEntry('Mac/Windows 설정 동기화', '기기 간 동기화'),
  _SettingSearchEntry('원격 기기 상태를 자동으로 따라가기', '기기 간 동기화'),
  _SettingSearchEntry('클라우드 동기화 사용', '기기 간 동기화'),
  _SettingSearchEntry('게임 보상 모드 사용', '기기 간 동기화'),
  _SettingSearchEntry('기상 이후 컴퓨터 차단', '휴식 & 잠금'),
  _SettingSearchEntry('기상 후 차단 시간', '휴식 & 잠금'),
  _SettingSearchEntry('야간 안전모드', '휴식 & 잠금'),
  _SettingSearchEntry('정기 쉬는 시간', '휴식 & 잠금'),
  _SettingSearchEntry('시간대별 커스텀 집중/휴식 시간', '타이머 & 목표'),
];

/// 이 앱의 설정 라벨에 실제로 등장하는 용어를 기준으로 뽑은 동의어 클러스터.
/// 사용자가 어느 쪽 단어로 검색하든 같은 그룹 안의 모든 변형이 검색어에 함께
/// 포함된다(양방향).
final List<Set<String>> _kSettingSynonymGroups = <Set<String>>[
  <String>{'설정', '세팅', '옵션'},
  <String>{'휴식', '쉬는시간', '쉬는 시간', '브레이크', '브레이크타임'},
  <String>{'잠금', '락', 'lock', '잠구기', '잠기'},
  <String>{'동기화', '싱크', 'sync', '연동'},
  <String>{'자동 실행', '자동시작', '부팅', '오토스타트', '시작프로그램'},
  <String>{'외형', '테마', '스킨', '디자인', '창', '윈도우'},
  <String>{'태그', '분류', '카테고리', '자동분류'},
  <String>{'음악', '뮤직', '사운드', '소리', 'bgm'},
  <String>{'위젯', '미니창', '작은창'},
  <String>{'클라우드', '드라이브', 'icloud', '구글드라이브'},
  <String>{'통화', '전화'},
  <String>{'자리비움', '이석', '자리를 비움', 'afk'},
  <String>{'집중', '포커스', 'focus'},
  <String>{'타이머', '뽀모도로', 'pomodoro'},
  <String>{'저장 유예', '저장 시간', 'save grace'},
  <String>{'게임', '보상'},
  <String>{'마우스', '흔들기', 'shake'},
  <String>{'키보드 차단', '키보드잠금', '마우스 차단', '마우스잠금', '입력차단'},
  <String>{'기기', '디바이스', 'device', 'mac', '맥'},
];

String _normalizeSearchTerm(String s) =>
    s.trim().toLowerCase().replaceAll(' ', '');

Set<String> _expandSettingQuery(String raw) {
  final String q = _normalizeSearchTerm(raw);
  if (q.isEmpty) return <String>{};
  final Set<String> variants = <String>{q};
  for (final Set<String> group in _kSettingSynonymGroups) {
    final bool hit = group.any((String t) {
      final String norm = _normalizeSearchTerm(t);
      return norm.contains(q) || q.contains(norm);
    });
    if (hit) {
      variants.addAll(group.map(_normalizeSearchTerm));
    }
  }
  return variants;
}

List<_SettingSearchEntry> _matchSettingEntries(String query) {
  final Set<String> variants = _expandSettingQuery(query);
  if (variants.isEmpty) return <_SettingSearchEntry>[];
  final List<_SettingSearchEntry> out = <_SettingSearchEntry>[];
  final Set<String> seenLabels = <String>{};
  for (final _SettingSearchEntry e in _kSettingSearchEntries) {
    final String blob = _normalizeSearchTerm('${e.label} ${e.group}');
    if (variants.any((String v) => blob.contains(v)) &&
        seenLabels.add(e.label)) {
      out.add(e);
    }
  }
  return out;
}

/// 설정 tab: focus/break duration, widget opacity, break music, theme,
/// Windows autostart toggle, 6VPN integration status.
class SettingsTab extends ConsumerStatefulWidget {
  const SettingsTab({super.key});

  @override
  ConsumerState<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends ConsumerState<SettingsTab> {
  final SettingsService _settings = SettingsService.instance;

  double _idleOpacity = 0.2;
  double _hoverOpacity = 0.85;
  bool _musicEnabled = false;
  double _musicVolume = 0.6;
  String? _musicPath;
  String _musicSource = 'local';
  String _youtubePlaylist = '';
  String _spotifyUrl = '';
  bool _autostart = true;
  String? _autostartError;
  bool _idleAutoHideEnabled = false;
  bool _alwaysRunInBackground = true;
  bool _lockFeatureDisabled = false;
  bool _breakPauseEnabled = true;
  bool _breakShakePauseEnabled = true;
  bool _breakStrictLockEnabled = false;
  bool _freezeLastTwoMinutesEnabled = false;
  bool _callExemptionEnabled = true;
  List<String> _callExemptionAppsList = <String>[];
  final TextEditingController _callExemptionAppsController =
      TextEditingController();
  bool _loading = true;
  bool _selfUpdating = false;
  String? _selfUpdateError;

  // 설정 탭 그룹 접기/펼치기 (2026-07-28 UX 재설계 — 사용자 피드백: "설정이 전부 다
  // 보여주는 형식이어서 너무 쭉 내려야 함"). 기본은 첫 그룹("타이머 & 목표", 공부
  // 집중 모드가 포함된 곳)만 펼쳐두고 나머지는 접어서, 스크롤 없이 자주 쓰는 설정에
  // 바로 닿을 수 있게 함. 세션 동안만 기억(설정 DB에 영속화하지 않음 — 탭을 나갔다
  // 오면 다시 기본 상태로, 오래된 상태가 "숨겨진 설정"처럼 느껴지는 걸 방지).
  final Set<String> _expandedGroups = <String>{'타이머 & 목표'};
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  String? _handledSectionRequest;
  bool _showScheduleOverview = false;
  // 그룹 헤더별 GlobalKey — 타이머 탭의 잠금-설명 팝오버에서 "설정으로 이동" 탭 시
  // 해당 그룹까지 실제로 스크롤해서 보여주기 위함 (settingsSectionRequestProvider).
  final Map<String, GlobalKey> _groupKeys = <String, GlobalKey>{};

  GlobalKey _keyFor(String title) =>
      _groupKeys.putIfAbsent(title, () => GlobalKey());

  bool _isGroupExpanded(String title) => _expandedGroups.contains(title);

  /// Expands [title]'s group if collapsed, then scrolls it into view — the
  /// landing action for [settingsSectionRequestProvider] (설정 탭으로 이동해서
  /// 그 섹션을 바로 보여주는 것, 타이머 탭 잠금-설명 팝오버의 "설정 열기" 탭 요청).
  void _openAndScrollToGroup(String title) {
    setState(() => _expandedGroups.add(title));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final GlobalKey? key = _groupKeys[title];
      final BuildContext? ctx = key?.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeInOut,
        alignment: 0.05,
      );
    });
  }

  /// 설정 검색창 + 검색 결과 목록. 항목을 탭하면 [_openAndScrollToGroup]으로
  /// 해당 그룹을 펼쳐서 스크롤 이동한다 (설정 항목이 어느 그룹에 있는지 몰라도
  /// 이름만 알면 찾을 수 있게 하는 게 목적 — 동의어 매칭은
  /// [_matchSettingEntries] 참고).
  Widget _buildSettingsSearchBox(
    VintageColors v,
    List<_SettingSearchEntry> matches,
  ) {
    final String query = _searchQuery.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        TextField(
          controller: _searchController,
          onChanged: (String val) => setState(() => _searchQuery = val),
          style: TextStyle(color: v.ink, fontSize: 13),
          decoration: InputDecoration(
            isDense: true,
            hintText: '설정 검색 (예: 세팅, 휴식, 잠금, 동기화...)',
            hintStyle: TextStyle(color: v.inkSoft, fontSize: 12),
            prefixIcon: Icon(Icons.search, size: 18, color: v.inkSoft),
            suffixIcon: query.isEmpty
                ? null
                : IconButton(
                    icon: Icon(Icons.close, size: 16, color: v.inkSoft),
                    onPressed: () {
                      _searchController.clear();
                      setState(() => _searchQuery = '');
                    },
                  ),
            filled: true,
            fillColor: v.paper,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide(color: v.rule),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
          ),
        ),
        if (query.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: v.paper,
              border: Border.all(color: v.rule),
              borderRadius: BorderRadius.circular(8),
            ),
            child: matches.isEmpty
                ? Text(
                    '"$query"와(과) 일치하는 설정을 찾지 못했습니다',
                    style: TextStyle(fontSize: 12, color: v.inkSoft),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '검색 결과 ${matches.length}건 · 탭하면 해당 설정으로 이동',
                        style: TextStyle(fontSize: 11, color: v.inkSoft),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          for (final _SettingSearchEntry e in matches)
                            ActionChip(
                              label: Text(
                                e.label,
                                style: const TextStyle(fontSize: 12),
                              ),
                              backgroundColor: v.brass.withValues(alpha: 0.14),
                              side: BorderSide(
                                color: v.brass.withValues(alpha: 0.4),
                              ),
                              onPressed: () => _openAndScrollToGroup(e.group),
                            ),
                        ],
                      ),
                    ],
                  ),
          ),
      ],
    );
  }

  /// Generic emphasis wrapper for [AdaptiveInlinePanel] items whose internal
  /// widgets we don't control the Text/Icon of directly (a whole editor
  /// widget, a composed slider row) — see VintageEmphasis.scale/fadedOpacity.
  Widget _emphasized(VintageColors v, int step, Widget child) {
    return Opacity(
      opacity: VintageEmphasis.fadedOpacity(step),
      child: Transform.scale(
        scale: VintageEmphasis.scale(step),
        alignment: Alignment.centerLeft,
        child: child,
      ),
    );
  }

  void _toggleGroup(String title) {
    setState(() {
      if (!_expandedGroups.add(title)) _expandedGroups.remove(title);
    });
    // 그룹 단위 "방문" — 실제 개별 컨트롤 조작까지 버블업하는 재귀 계측은
    // "공부 집중 모드" 섹션에서만 시범 구현(_recordStudyModeVisit 참고, 그
    // 안에서도 이 그룹 title로 버블업함) — 나머지 그룹은 펼침 자체를 신호로
    // 인정하는 더 단순한 버전(TODO.md에 남긴 다음 단계 참고).
    ref
        .read(usageScopeProviderFamily(_kSettingsSectionsScope).notifier)
        .recordVisit(_sectionUsageId(title));
    // UI friction Phase 1 — group-level granularity for now (see TODO.md):
    // opening a group by tapping its header is this app's clearest "found
    // and used it" moment for the 6 top-level groups that aren't otherwise
    // instrumented per-control.
    _recordFriction(_sectionUsageId(title));
  }

  /// "공부 집중 모드" 섹션 내부 개별 컨트롤(스위치/슬라이더/프리셋 에디터)의
  /// 재귀 계측 — 실제 조작될 때만 호출되고, 상위 '타이머 & 목표' 그룹
  /// 점수로도 버블업된다. 탐색(navigation) 신호만 남긴다 — 실제 값 변경까지
  /// 기록하려면 [_recordStudyModeOutcome]을 쓸 것.
  void _recordStudyModeVisit(String controlId) {
    ref
        .read(usageScopeProviderFamily(_kStudyModeScope).notifier)
        .recordVisit(controlId);
    ref
        .read(usageScopeProviderFamily(_kSettingsSectionsScope).notifier)
        .recordVisit(_sectionUsageId('타이머 & 목표'));
  }

  /// §1.5 개정 (2026-08-20) — [controlId]가 실제로 값을 바꿔 저장한 경우에만
  /// 호출: study_mode_toggle(켜기/끄기 실제 반영), study_mode_focus_slider/
  /// study_mode_break_slider(슬라이더 값이 실제로 저장됨). 판정 기준(§1.5):
  /// "되돌릴 필요 없는 유의미한 변화가 남았는가?" — 이 세 id는 그렇다(설정이
  /// 실제로 바뀌어 SettingsService에 저장됨). study_mode_presets(프리셋
  /// 에디터를 "여는" 것)는 여기 포함하지 않는다 — 여는 것 자체는 아직 아무
  /// 변화도 안 남겼으므로 [_recordStudyModeVisit]만 쓴다.
  void _recordStudyModeOutcome(String controlId) {
    _recordStudyModeVisit(controlId);
    ref
        .read(usageScopeProviderFamily(_kStudyModeScope).notifier)
        .recordOutcome(controlId);
    // UI friction Phase 1 — this is the one place in the screen with
    // real per-control (not just per-group) instrumentation already wired
    // up, so it doubles as the finer-grained friction signal too.
    _recordFriction(controlId);
  }

  final TextEditingController _lockExceptionController =
      TextEditingController();
  List<LockExceptionIntent> _lockExceptions = <LockExceptionIntent>[];
  String? _lockExceptionFeedback;
  bool _lockExceptionFeedbackIsError = false;
  bool _lockExceptionAllDevices = true;

  String? _syncApiBaseUrl;
  final TextEditingController _syncApiTokenController = TextEditingController();
  _WifiSyncStatus _wifiSyncStatus = _WifiSyncStatus.idle;
  bool _syncMirrorRemote = true;
  bool _syncSettingsSyncEnabled = false;
  bool _archivedSettingsRestoreBusy = false;
  // Last remote update timestamp (epoch ms) either sync channel has
  // actually applied — shared key ([SettingsService.kSyncLastAppliedRemoteUpdatedAt])
  // as of the 2026-08-12 cross-channel dedup fix, so this reflects whichever
  // channel (Wi-Fi or iCloud) heard from the Mac most recently. Drives the
  // "마지막 동기화" status line below; null = never synced this session/install.
  int? _lastRemoteSyncAtMs;
  Timer? _syncStatusTicker;
  bool _icloudSyncEnabled = true;
  String? _icloudSyncFolderPath;
  bool _icloudSyncChecking = false;
  List<CloudCandidate> _icloudSyncCandidates = <CloudCandidate>[];
  String? _icloudSyncManualOverride;
  bool _autoTimerEnabled = false;
  int _autoTimerThresholdMin = 5;
  bool _focusAutoPauseEnabled = true;
  int _focusAutoPauseThresholdMin = 5;
  final TextEditingController _focusPresenceExcludedAppsController =
      TextEditingController();
  bool _studyModeEnabled = false;
  int _studyModeExtendedFocusMin = 50;
  int _studyModeExtendedBreakMin = 10;
  List<String> _allTags = <String>[];

  List<Map<String, Object?>> _appTagRules = <Map<String, Object?>>[];
  Map<String, int> _appUsageTotals = <String, int>{};

  @override
  void initState() {
    super.initState();
    _load();
    _refreshLockExceptions();
    _refreshAppTagRules();
    // Re-renders the "마지막 동기화 ~분 전" label every 30s purely from the
    // already-tracked [_lastRemoteSyncAtMs] — no new network/poll activity,
    // just keeps the relative-time text (and the "연결 끊김" hint) fresh
    // while this tab is open.
    _syncStatusTicker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
    // UI friction detection Phase 1 (2026-08-20, ui_friction_service.dart) —
    // accumulate how far the user scrolls on this screen so an interaction
    // right after a lot of scrolling can be logged as a friction signal.
    // Deliberately only wired on THIS tab (a menu/settings screen), never on
    // any video/content-consumption screen — scrolling there is normal
    // browsing, not a sign anything is buried.
    _scrollController.addListener(_onFrictionScroll);
  }

  double _scrollPxSinceLastInteraction = 0.0;
  double? _lastFrictionScrollOffset;
  final DateTime _frictionScreenEnteredAt = DateTime.now();

  void _onFrictionScroll() {
    final double offset = _scrollController.offset;
    final double? last = _lastFrictionScrollOffset;
    if (last != null) {
      _scrollPxSinceLastInteraction += (offset - last).abs();
    }
    _lastFrictionScrollOffset = offset;
  }

  /// Call from any real setting interaction (toggle/tap/value change) —
  /// logs a friction event if the user scrolled a lot just before this, then
  /// resets the accumulator so the NEXT interaction is measured
  /// independently (otherwise one big scroll would get blamed on every
  /// subsequent tap for the rest of the session).
  void _recordFriction(String settingId) {
    final double scrolled = _scrollPxSinceLastInteraction;
    final Duration sinceEntered = DateTime.now().difference(
      _frictionScreenEnteredAt,
    );
    _scrollPxSinceLastInteraction = 0.0;
    unawaited(
      UiFrictionService.instance.recordInteraction(
        settingId: settingId,
        scrollPixelsBefore: scrolled,
        sinceScreenEntered: sinceEntered,
      ),
    );
  }

  @override
  void dispose() {
    _syncStatusTicker?.cancel();
    _lockExceptionController.dispose();
    _callExemptionAppsController.dispose();
    _focusPresenceExcludedAppsController.dispose();
    _syncApiTokenController.dispose();
    _scrollController.removeListener(_onFrictionScroll);
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _refreshLockExceptions() async {
    final List<LockExceptionIntent> all = await LockExceptionService.instance
        .activeAndUpcoming();
    if (mounted) setState(() => _lockExceptions = all);
  }

  Future<void> _refreshAppTagRules() async {
    final List<Map<String, Object?>> rules = await SessionRepository.instance
        .allAppTagRules();
    final Map<String, int> totals = await SessionRepository.instance
        .appUsageTotals();
    if (!mounted) return;
    setState(() {
      _appTagRules = rules;
      _appUsageTotals = totals;
    });
  }

  /// "이미 있던 태그는 타이핑이 아니라 탭해서 고를 수 있게" + "한 앱에 여러 태그"
  /// (2026-08-04 사용자 요청) — 기존 태그 목록을 칩으로 보여주고 여러 개 동시 선택
  /// 가능, 새 태그가 필요할 때만 옆의 작은 입력칸에 타이핑(게임 보상 모드/공부 모드
  /// 설정에서 이미 쓰던 패턴과 동일).
  Future<void> _editAppTagRuleTag(
    String appExe,
    String? currentTag,
    bool enabled,
  ) async {
    final Set<String> selected = parseAppTagsCsv(currentTag).toSet();
    final TextEditingController newTagController = TextEditingController();
    final VintageColors v = context.vintage;
    final Set<String>? result = await showDialog<Set<String>>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
              title: Text(appExe),
              content: SizedBox(
                width: 320,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '탭해서 태그 선택 (여러 개 가능)',
                      style: TextStyle(fontSize: 12, color: v.inkSoft),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        ..._allTags.map(
                          (String t) => FilterChip(
                            label: Text(t),
                            selected: selected.contains(t),
                            selectedColor: v.brass.withValues(alpha: 0.35),
                            backgroundColor: v.bg2,
                            onSelected: (bool sel) => setDialogState(() {
                              if (sel) {
                                selected.add(t);
                              } else {
                                selected.remove(t);
                              }
                            }),
                          ),
                        ),
                        SizedBox(
                          width: 140,
                          child: TextField(
                            controller: newTagController,
                            style: TextStyle(fontSize: 12, color: v.ink),
                            decoration: const InputDecoration(
                              isDense: true,
                              hintText: '+ 새 태그',
                              border: OutlineInputBorder(),
                            ),
                            onSubmitted: (String text) {
                              final String trimmed = text.trim();
                              if (trimmed.isEmpty) return;
                              setDialogState(() {
                                selected.add(trimmed);
                                if (!_allTags.contains(trimmed))
                                  _allTags.add(trimmed);
                              });
                              newTagController.clear();
                            },
                          ),
                        ),
                      ],
                    ),
                    if (selected.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '선택 안 하면 자동 태그 안 함',
                          style: TextStyle(fontSize: 11, color: v.inkSoft),
                        ),
                      ),
                  ],
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('취소'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(selected),
                  child: const Text('저장'),
                ),
              ],
            ),
      ),
    );
    newTagController.dispose();
    if (result == null) return;
    await SessionRepository.instance.setAppTagRule(
      appExe: appExe,
      tag: result.isEmpty ? null : joinAppTagsCsv(result.toList()),
      enabled: enabled,
    );
    await _refreshAppTagRules();
  }

  Future<void> _toggleAppTagRuleEnabled(
    String appExe,
    String? tag,
    bool enabled,
  ) async {
    await SessionRepository.instance.setAppTagRule(
      appExe: appExe,
      tag: tag,
      enabled: enabled,
    );
    await _refreshAppTagRules();
  }

  Future<void> _removeAppTagRule(String appExe) async {
    await SessionRepository.instance.removeAppTagRule(appExe);
    await _refreshAppTagRules();
  }

  // ---- 실제 잠금(키보드·마우스 차단) 최초 활성화 경고 (2026-07-31, MVP_LAUNCH_CHECKLIST.md Q4-1) ----

  /// Sets the strict-lock toggle AND bumps its own updatedAt + pushes to
  /// both sync channels immediately — see @incident 2026-08-04 ("윈도우
  /// 쪽에 강제 lock 모드를 해도 맥 쪽에는 자동으로 적용이 안돼"): the setting used
  /// to be pushed as part of the periodic snapshot but had no updatedAt of
  /// its own, so mac_sync_service had nothing safe to gate an incoming
  /// value on and never applied one back — this toggle only changed the
  /// LOCAL value forever. Every call site that flips this setting must go
  /// through here, not a raw `_settings.setBool`, or it silently reopens
  /// that gap for that one path.
  Future<void> _setStrictLockEnabledSynced(bool value) async {
    await _settings.setBool(SettingsService.kBreakStrictLockEnabled, value);
    await _settings.setInt(
      SettingsService.kBreakStrictLockUpdatedAt,
      DateTime.now().millisecondsSinceEpoch,
    );
    CloudAccountService.instance.schedulePush();
  }

  Future<void> _handleBreakStrictLockToggle(bool val) async {
    if (!val) {
      setState(() => _breakStrictLockEnabled = false);
      await _setStrictLockEnabledSynced(false);
      return;
    }

    final bool acknowledged = await _settings.getBool(
      SettingsService.kBreakStrictLockWarningAcknowledged,
      false,
    );
    if (acknowledged) {
      if (!mounted) return;
      setState(() => _breakStrictLockEnabled = true);
      await _setStrictLockEnabledSynced(true);
      return;
    }

    if (!mounted) return;
    final VintageColors v = context.vintage;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: v.paper,
        title: Text('정말 켤까요?', style: TextStyle(color: v.ink)),
        content: Text(
          '이 모드가 켜진 채로 휴식이 시작되면, 휴식이 끝나기 전까지 키보드로는 스스로 빠져나올 '
          '방법이 없습니다(건너뛰기/일시정지/단축키 전부 비활성화). 급할 때는 트레이 아이콘의 '
          '"비상 해제" 메뉴로 풀 수 있지만, 확인 절차와 대기 시간이 있습니다. 이 의미를 이해하고 '
          '계속 켤까요?',
          style: TextStyle(fontSize: 13, color: v.inkSoft),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: v.brass),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('이해했고, 켭니다'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    await _settings.setBool(
      SettingsService.kBreakStrictLockWarningAcknowledged,
      true,
    );
    setState(() => _breakStrictLockEnabled = true);
    await _setStrictLockEnabledSynced(true);
  }

  // ---- 앱 자체 업데이트 (2026-07-29, Delete Fix 앱의 안전한 셀프 업데이트 패턴 이식) ----
  Future<void> _confirmAndTriggerSelfRebuild() async {
    final VintageColors v = context.vintage;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: v.paper,
        title: Text('새 버전을 적용할까요?', style: TextStyle(color: v.ink)),
        content: Text(
          '검증된 새 버전으로 업데이트합니다. 앱이 종료됐다가 자동으로 다시 켜집니다. '
          '진행 중인 세션을 저장하고 복원합니다.',
          style: TextStyle(fontSize: 13, color: v.inkSoft),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: v.brass),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('업데이트'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _selfUpdating = true;
      _selfUpdateError = null;
    });
    await AppUpdateService.instance.checkNow(autoApply: false);
    final result = await AppUpdateService.instance.applyUpdateAndRestart(
      timerIsIdle: true,
    );
    if (!mounted) return;
    setState(() {
      _selfUpdating = false;
      if (!result.ok)
        _selfUpdateError = '적용 가능한 새 버전이 없거나 업데이트 검증에 실패했습니다. 현재 앱은 계속 실행됩니다.';
    });
  }

  // ---- 배포 버전 새 버전 알림 (2026-08-18, MVP_LAUNCH_CHECKLIST.md Q1-5) ----
  // See ReleaseUpdateCheckService's doc for why this only notifies + links
  // out, and never auto-downloads/installs: MSIX/Store distribution owns
  // the actual update mechanism once this app is on the Store.
  Widget _buildReleaseUpdateBanner(VintageColors v) {
    final ReleaseUpdateState update = ref.watch(releaseUpdateProvider);
    if (!update.updateAvailable) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: v.brass.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.brass),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.new_releases_outlined, size: 18, color: v.brass),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '새 버전이 있어요 (${update.currentVersion ?? "?"} → ${update.latestVersion ?? "?"})',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: v.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Microsoft Store에서 업데이트하면 자동으로 최신 버전이 설치됩니다.',
                  style: TextStyle(fontSize: 11, color: v.inkSoft),
                ),
                if (update.storeUrl != null ||
                    update.releaseNotesUrl != null) ...<Widget>[
                  const SizedBox(height: 6),
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 0),
                    ),
                    onPressed: () async {
                      final String? url =
                          update.storeUrl ?? update.releaseNotesUrl;
                      if (url == null) return;
                      final Uri? uri = Uri.tryParse(url);
                      if (uri != null) {
                        await launchUrl(
                          uri,
                          mode: LaunchMode.externalApplication,
                        );
                      }
                    },
                    child: Text(
                      update.storeUrl != null ? 'Store에서 열기' : '릴리스 노트 보기',
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _onSubmitLockException() async {
    final String message = _lockExceptionController.text.trim();
    if (message.isEmpty) return;
    final LockExceptionIntent? intent = await LockExceptionService.instance
        .applyFromMessage(
          message,
          source: 'chat',
          scope: _lockExceptionAllDevices
              ? LockExceptionScope.allDevices
              : LockExceptionScope.deviceOnly,
        );
    if (!mounted) return;
    if (intent == null) {
      setState(() {
        _lockExceptionFeedback = '이해하지 못했어요. 예: "오늘 오후 2시부터 4시까지 수업"';
        _lockExceptionFeedbackIsError = true;
      });
      return;
    }
    _lockExceptionController.clear();
    setState(() {
      _lockExceptionFeedback =
          '${intent.reasonLabel} — ${_fmtRange(intent)} 동안 잠금이 걸리지 않습니다'
          '${intent.scope == LockExceptionScope.allDevices ? ' · 연결 기기 공유' : ' · 이 기기만'}';
      _lockExceptionFeedbackIsError = false;
    });
    await _refreshLockExceptions();
  }

  String _fmtRange(LockExceptionIntent e) {
    final DateTime s = DateTime.fromMillisecondsSinceEpoch(e.startAtMs);
    final DateTime en = DateTime.fromMillisecondsSinceEpoch(e.endAtMs);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${s.month}/${s.day} ${two(s.hour)}:${two(s.minute)} ~ ${en.month}/${en.day} ${two(en.hour)}:${two(en.minute)}';
  }

  Future<void> _load() async {
    final double idle = await _settings.getDouble(
      SettingsService.kWidgetOpacityIdle,
      0.2,
    );
    final double hover = await _settings.getDouble(
      SettingsService.kWidgetOpacityHover,
      0.85,
    );
    final bool musicOn = await _settings.getBool(
      SettingsService.kBreakMusicEnabled,
      false,
    );
    final double vol = await _settings.getDouble(
      SettingsService.kBreakMusicVolume,
      0.6,
    );
    final String? path = await _settings.getString(
      SettingsService.kBreakMusicPath,
    );
    final String source =
        await _settings.getString(SettingsService.kBreakMusicSource, 'local') ??
        'local';
    final String ytPlaylist =
        await _settings.getString(
          SettingsService.kBreakMusicYoutubePlaylist,
          '',
        ) ??
        '';
    final String spotifyUrl =
        await _settings.getString(SettingsService.kBreakMusicSpotifyUrl, '') ??
        '';
    final bool autostart = await _settings.getBool(
      SettingsService.kAutostartEnabled,
      true,
    );
    final bool idleAutoHideEnabled = await _settings.getBool(
      SettingsService.kIdleAutoHideEnabled,
      false,
    );
    final bool alwaysRunInBackground = await _settings.getBool(
      SettingsService.kAlwaysRunInBackground,
      true,
    );
    final bool lockFeatureDisabled = await _settings.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    );
    final bool breakPauseOn = await _settings.getBool(
      SettingsService.kBreakPauseEnabled,
      true,
    );
    final bool breakShakeOn = await _settings.getBool(
      SettingsService.kBreakShakePauseEnabled,
      true,
    );
    final bool breakStrictLockOn = await _settings.getBool(
      SettingsService.kBreakStrictLockEnabled,
      false,
    );
    final bool freezeLastTwoMinOn = await _settings.getBool(
      SettingsService.kFreezeLastTwoMinutesEnabled,
      false,
    );
    final bool callExemptionOn = await _settings.getBool(
      SettingsService.kCallExemptionEnabled,
      true,
    );
    final String callExemptionApps =
        await _settings.getString(
          SettingsService.kCallExemptionApps,
          'Discord.exe,Zoom.exe,Teams.exe,ms-teams.exe,Skype.exe',
        ) ??
        'Discord.exe,Zoom.exe,Teams.exe,ms-teams.exe,Skype.exe';
    final int lastRemoteSyncAtMs = await _settings.getInt(
      SettingsService.kSyncLastAppliedRemoteUpdatedAt,
      0,
    );
    final bool settingsSyncEnabled = await _settings.getBool(
      SettingsService.kSyncSettingsSyncEnabled,
      true,
    );
    final bool mirrorRemote = await _settings.getBool(
      SettingsService.kSyncMirrorRemoteEnabled,
      true,
    );
    final bool icloudSyncEnabled = await _settings.getBool(
      SettingsService.kIcloudSyncEnabled,
      true,
    );
    final bool autoTimerOn = await _settings.getBool(
      SettingsService.kAutoTimerEnabled,
      true,
    );
    final int autoTimerThreshold = await _settings.getInt(
      SettingsService.kAutoTimerThresholdMin,
      5,
    );
    final bool focusAutoPauseOn = await _settings.getBool(
      SettingsService.kFocusAutoPauseEnabled,
      true,
    );
    final int focusAutoPauseThreshold = 5;
    final String focusPresenceExcludedApps =
        await _settings.getString(
          SettingsService.kFocusPresenceExcludedApps,
          'claude.exe',
        ) ??
        'claude.exe';
    final bool studyModeOn = await _settings.getBool(
      SettingsService.kStudyModeEnabled,
      false,
    );
    final int studyModeExtendedFocus = await _settings.getInt(
      SettingsService.kStudyModeExtendedFocusMin,
      50,
    );
    final int studyModeExtendedBreak = await _settings.getInt(
      SettingsService.kStudyModeExtendedBreakMin,
      10,
    );
    final List<String> allTags = await SessionRepository.instance.allTags();
    if (!mounted) return;
    setState(() {
      _idleOpacity = idle;
      _hoverOpacity = hover;
      _musicEnabled = musicOn;
      _musicVolume = vol;
      _musicPath = path;
      _musicSource = source;
      _youtubePlaylist = ytPlaylist;
      _spotifyUrl = spotifyUrl;
      _autostart = autostart;
      _idleAutoHideEnabled = idleAutoHideEnabled;
      _alwaysRunInBackground = alwaysRunInBackground;
      _lockFeatureDisabled = lockFeatureDisabled;
      _breakPauseEnabled = breakPauseOn;
      _breakShakePauseEnabled = breakShakeOn;
      _breakStrictLockEnabled = breakStrictLockOn;
      _freezeLastTwoMinutesEnabled = freezeLastTwoMinOn;
      _callExemptionEnabled = callExemptionOn;
      _callExemptionAppsList = callExemptionApps
          .split(',')
          .map((String s) => s.trim())
          .where((String s) => s.isNotEmpty)
          .toList();
      _lastRemoteSyncAtMs = lastRemoteSyncAtMs > 0 ? lastRemoteSyncAtMs : null;
      _syncSettingsSyncEnabled = settingsSyncEnabled;
      _syncMirrorRemote = mirrorRemote;
      _icloudSyncEnabled = icloudSyncEnabled;
      _autoTimerEnabled = autoTimerOn;
      _autoTimerThresholdMin = autoTimerThreshold;
      _focusAutoPauseEnabled = focusAutoPauseOn;
      _focusAutoPauseThresholdMin = focusAutoPauseThreshold;
      _focusPresenceExcludedAppsController.text = focusPresenceExcludedApps;
      _studyModeEnabled = studyModeOn;
      _studyModeExtendedFocusMin = studyModeExtendedFocus;
      _studyModeExtendedBreakMin = studyModeExtendedBreak;
      _allTags = allTags;
      _loading = false;
    });
  }

  Future<void> _onUseCurrentWifiPressed() async {
    setState(() => _wifiSyncStatus = _WifiSyncStatus.scanning);
    final String? found = await WifiSyncService.instance.discoverAndSave();
    if (!mounted) return;
    setState(() {
      _syncApiBaseUrl = found;
      _wifiSyncStatus = found != null
          ? _WifiSyncStatus.found
          : _WifiSyncStatus.failed;
    });
  }

  Future<void> _showSettingsSyncConflictHistory() async {
    final List<Map<String, Object?>> history = await _settings
        .getSharedSettingConflictHistory();
    if (!mounted) return;
    final VintageColors v = context.vintage;
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('기기 간 설정 충돌 기록'),
        content: SizedBox(
          width: 420,
          child: history.isEmpty
              ? const Text('기록된 충돌이 없습니다.')
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: history.reversed.map((Map<String, Object?> item) {
                      final int detectedAt =
                          (item['detectedAt'] as num?)?.toInt() ?? 0;
                      final DateTime? date = detectedAt > 0
                          ? DateTime.fromMillisecondsSinceEpoch(
                              detectedAt,
                            ).toLocal()
                          : null;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '${item['key'] ?? '설정'} · '
                              '${date == null ? '시간 미상' : date.toString()} ',
                              style: TextStyle(
                                color: v.ink,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text('PC에 보관된 값: ${item['localValue'] ?? '-'}'),
                            Text(
                              '다른 기기에서 온 값: ${item['incomingValue'] ?? '-'}',
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('닫기'),
          ),
        ],
      ),
    );
  }

  Future<void> _restoreArchivedTimerSettings() async {
    if (_archivedSettingsRestoreBusy) return;
    setState(() => _archivedSettingsRestoreBusy = true);
    try {
      final ArchivedTimerSettings? candidate =
          await ArchivedSettingsRestoreService.instance.findLatest();
      if (!mounted) return;
      if (candidate == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('복원할 수 있는 타이머 설정 백업을 찾지 못했습니다.')),
        );
        return;
      }

      final Map<String, Object> values = candidate.values;
      String duration(String key) {
        final Object? value = values[key];
        return value is int ? '${value ~/ 60}분' : '백업에 없음';
      }

      String enabled(String key) {
        final Object? value = values[key];
        return value is bool ? (value ? '켜짐' : '꺼짐') : '백업에 없음';
      }

      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: const Text('이전 타이머 설정 복원'),
          content: Text(
            '백업 날짜: ${candidate.archivedAt.toLocal()}\n'
            '집중 시간: ${duration(SettingsService.kFocusDurationSec)}\n'
            '휴식 시간: ${duration(SettingsService.kBreakDurationSec)}\n'
            '휴식 중 컴퓨터 잠금: '
            '${enabled(SettingsService.kBreakLockComputerEnabled)}\n'
            '휴식 중 일시정지 허용: '
            '${enabled(SettingsService.kBreakPauseEnabled)}\n\n'
            '현재 이 PC에 값이 없는 항목만 복원합니다. 이미 설정된 값과 진행 중인 타이머는 유지됩니다. '
            '복원 후 계정 동기화가 켜져 있고 로그인되어 있으면 이 설정을 계정에 올립니다.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('복원'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;

      final Map<String, Object> restored = await ArchivedSettingsRestoreService
          .instance
          .restoreMissing(candidate);
      if (restored.containsKey(SettingsService.kFocusDurationSec) ||
          restored.containsKey(SettingsService.kBreakDurationSec)) {
        ref.invalidate(sessionDurationsProvider);
      }
      final bool shouldSync =
          CloudAccountService.instance.isLoggedIn && _syncSettingsSyncEnabled;
      if (restored.isNotEmpty && shouldSync) {
        CloudAccountService.instance.schedulePush(immediate: true, force: true);
      }
      if (!mounted) return;
      final String result = restored.isEmpty
          ? '복원된 항목이 없습니다. 현재 설정을 그대로 유지했습니다.'
          : shouldSync
          ? '${restored.length}개 설정을 복원했고 계정 동기화를 요청했습니다.'
          : '${restored.length}개 설정을 이 PC에 복원했습니다. 계정 동기화는 꺼져 있거나 로그아웃 상태입니다.';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result)));
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('백업을 안전하게 읽지 못했습니다. 백업 파일은 변경하지 않았습니다.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _archivedSettingsRestoreBusy = false);
    }
  }

  Future<void> _onIcloudSyncToggled(bool val) async {
    setState(() {
      _icloudSyncEnabled = val;
      _icloudSyncChecking = val;
    });
    await _settings.setBool(SettingsService.kIcloudSyncEnabled, val);
    if (val) {
      await _refreshIcloudDetection();
      if (_icloudSyncFolderPath != null) {
        unawaited(IcloudSyncService.instance.syncOnce());
      }
    }
  }

  Future<void> _refreshIcloudDetection() async {
    setState(() => _icloudSyncChecking = true);
    final List<CloudCandidate> candidates = await IcloudSyncService.instance
        .detectCandidates();
    final Directory? folder = await IcloudSyncService.instance
        .resolveSyncFolder();
    if (!mounted) return;
    setState(() {
      _icloudSyncCandidates = candidates;
      _icloudSyncFolderPath = folder?.path;
      _icloudSyncChecking = false;
    });
  }

  Future<void> _onIcloudCandidateChosen(String root) async {
    await IcloudSyncService.instance.setManualFolder(root);
    if (!mounted) return;
    setState(() => _icloudSyncManualOverride = root);
    await _refreshIcloudDetection();
  }

  Future<void> _onIcloudResetToAuto() async {
    await IcloudSyncService.instance.setManualFolder(null);
    if (!mounted) return;
    setState(() => _icloudSyncManualOverride = null);
    await _refreshIcloudDetection();
  }

  Future<void> _onIcloudPickFolderManually() async {
    final String? picked = await FilePicker.getDirectoryPath(
      dialogTitle: '파일 경로 찾기 - 동기화에 쓸 폴더 선택',
    );
    if (picked == null) return;
    await _onIcloudCandidateChosen(picked);
  }

  Future<void> _openFolderInExplorer(String path) async {
    if (!await Directory(path).exists()) return;
    await Process.start('explorer.exe', <String>[path]);
  }

  @override
  Widget build(BuildContext context) {
    final v = context.vintage;
    if (_loading) return const Center(child: CircularProgressIndicator());
    final AppSettingsState appSettings = ref.watch(appSettingsProvider);
    final SixVpnBridgeService bridge = SixVpnBridgeService.instance;
    final SessionDurations durations = ref.watch(sessionDurationsProvider);

    // Watch the request as state instead of only listening for transitions:
    // TabBarView can create SettingsTab lazily after the schedule button has
    // already published its request. In that case ref.listen would miss the
    // initial value and leave the user at the top of Settings.
    final String? sectionRequest = ref.watch(settingsSectionRequestProvider);
    if (sectionRequest == null) {
      _handledSectionRequest = null;
    } else if (sectionRequest != _handledSectionRequest) {
      _handledSectionRequest = sectionRequest;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (sectionRequest == '타이머 & 목표') {
          setState(() => _showScheduleOverview = true);
        } else {
          _openAndScrollToGroup(sectionRequest);
        }
        if (ref.read(settingsSectionRequestProvider) == sectionRequest) {
          ref.read(settingsSectionRequestProvider.notifier).state = null;
        }
      });
    }

    if (_showScheduleOverview) {
      return PomodoroScheduleOverview(
        onShowAllSettings: () {
          setState(() => _showScheduleOverview = false);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _openAndScrollToGroup('타이머 & 목표');
          });
        },
      );
    }

    final List<_SettingSearchEntry> searchMatches = _matchSettingEntries(
      _searchQuery,
    );

    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: _buildSettingsSearchBox(v, searchMatches),
        ),
        Expanded(
          child: ListView(
            controller: _scrollController,
            padding: const EdgeInsets.all(20),
            children: <Widget>[
              AdaptiveTierList(
                scope: _kSettingsSectionsScope.scope,
                config: _kSettingsSectionsConfig,
                collapsedLabel: '안 쓰는 설정',
                items: <AdaptiveItem>[
                  // ============ 그룹 1: 타이머 & 목표 ============
                  AdaptiveItem(
                    id: _sectionUsageId('타이머 & 목표'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '타이머 & 목표',
                        first: true,
                        children: <Widget>[
                          _section(v, '타이머 (일반 모드)'),
                          Text(
                            '시간대별 설정이 없는 평소 시간에는 이 값이 쓰입니다. 타이머 탭에서도 같은 값을 빠르게 바꿀 수 있습니다',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 6),
                          _sliderRow(
                            v,
                            '집중 시간',
                            '${durations.focusMin}분',
                            durations.focusMin.toDouble(),
                            5,
                            90,
                            (double x) {
                              ref
                                  .read(sessionDurationsProvider.notifier)
                                  .setFocusMinutes(x.round());
                            },
                          ),
                          _sliderRow(
                            v,
                            '휴식 시간',
                            '${durations.breakMin}분',
                            durations.breakMin.toDouble(),
                            1,
                            30,
                            (double x) {
                              ref
                                  .read(sessionDurationsProvider.notifier)
                                  .setBreakMinutes(x.round());
                            },
                          ),
                          Text(
                            '잠금 휴식 중 저장 허용은 2분이며, 이 PC에서 하루 3회 사용할 수 있습니다.',
                            style: TextStyle(fontSize: 13, color: v.ink),
                          ),
                          Text(
                            '사용 횟수는 이 기기에만 저장되며 다른 기기나 계정 서버와 공유되지 않습니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 20),
                          _section(v, '시간대별 커스텀 집중/휴식 시간'),
                          Text(
                            '특정 요일·시간대에는 위 일반 모드 대신 다른 집중/휴식 시간을 쓰고 싶을 때 설정합니다 '
                            '(예: 저녁 8시~11시엔 50분 집중/10분 휴식). 겹치지 않는 시간은 계속 일반 모드를 따릅니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          const DurationOverrideEditor(),
                          const SizedBox(height: 10),
                          const MacTimeOverridesReadOnlyList(),
                          const SizedBox(height: 20),
                          _section(v, '공부 집중 모드 (앱 감지 시 자동 연장)'),
                          Text(
                            '공부모드를 여러 개 만들 수 있고, 각 모드마다 태그를 여러 개 지정할 수 있습니다. '
                            '그중 어느 모드든 대상 태그가 붙은 앱을 연달아 계속 쓰고 있으면(기본 2번 연속 감지, '
                            '~6분) 진행 중인 집중 세션을 자동으로 늘려줍니다(기본 25→50분, 다음 휴식도 5→10분). '
                            '짧게 켰다가 다른 앱으로 바꾸면 그냥 무시됩니다. 시간대별 커스텀 설정(위 항목)이 '
                            '활성 중인 시간대에는 이 기능이 관여하지 않습니다 — 안전장치가 항상 우선.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          // Adaptive Usage-Based UI 재귀 적용 시범 지점 — 사용자가 스크린샷으로
                          // 직접 예시로 든 섹션. "앱 감지 자동 연장 켜기" 스위치만 계속 조작되면
                          // 그 스위치는 커지고, 프리셋 에디터·슬라이더 2개는 (별도 서랍으로
                          // 빼지 않고) 그 자리에서 그대로 축소된다 — "맥락상 분리할 수 없다면
                          // minimize" 요구사항.
                          AdaptiveInlinePanel(
                            scope: _kStudyModeScope.scope,
                            config: _kStudyModeConfig,
                            items: <AdaptiveItem>[
                              AdaptiveItem(
                                id: 'study_mode_toggle',
                                builder: (BuildContext context, int step) =>
                                    SwitchListTile(
                                      title: Text(
                                        '앱 감지 자동 연장 켜기',
                                        style: TextStyle(color: v.ink),
                                      ),
                                      value: _studyModeEnabled,
                                      onChanged: (bool val) {
                                        setState(() => _studyModeEnabled = val);
                                        _settings.setBool(
                                          SettingsService.kStudyModeEnabled,
                                          val,
                                        );
                                        _recordStudyModeOutcome(
                                          'study_mode_toggle',
                                        );
                                      },
                                    ),
                              ),
                              if (_studyModeEnabled) ...<AdaptiveItem>[
                                AdaptiveItem(
                                  id: 'study_mode_presets',
                                  builder: (BuildContext context, int step) =>
                                      _emphasized(
                                        v,
                                        step,
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                          ),
                                          child: GestureDetector(
                                            behavior:
                                                HitTestBehavior.translucent,
                                            onTap: () => _recordStudyModeVisit(
                                              'study_mode_presets',
                                            ),
                                            child:
                                                const StudyModePresetsEditor(),
                                          ),
                                        ),
                                      ),
                                ),
                                AdaptiveItem(
                                  id: 'study_mode_focus_slider',
                                  builder: (BuildContext context, int step) =>
                                      _emphasized(
                                        v,
                                        step,
                                        _sliderRow(
                                          v,
                                          '연장 집중 시간',
                                          '$_studyModeExtendedFocusMin분',
                                          _studyModeExtendedFocusMin.toDouble(),
                                          30,
                                          120,
                                          (double x) {
                                            setState(
                                              () => _studyModeExtendedFocusMin =
                                                  x.round(),
                                            );
                                            _settings.setInt(
                                              SettingsService
                                                  .kStudyModeExtendedFocusMin,
                                              x.round(),
                                            );
                                            _recordStudyModeOutcome(
                                              'study_mode_focus_slider',
                                            );
                                          },
                                        ),
                                      ),
                                ),
                                AdaptiveItem(
                                  id: 'study_mode_break_slider',
                                  builder: (BuildContext context, int step) =>
                                      _emphasized(
                                        v,
                                        step,
                                        _sliderRow(
                                          v,
                                          '연장 휴식 시간',
                                          '$_studyModeExtendedBreakMin분',
                                          _studyModeExtendedBreakMin.toDouble(),
                                          5,
                                          30,
                                          (double x) {
                                            setState(
                                              () => _studyModeExtendedBreakMin =
                                                  x.round(),
                                            );
                                            _settings.setInt(
                                              SettingsService
                                                  .kStudyModeExtendedBreakMin,
                                              x.round(),
                                            );
                                            _recordStudyModeOutcome(
                                              'study_mode_break_slider',
                                            );
                                          },
                                        ),
                                      ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 20),
                          _section(v, '오늘의 목표'),
                          Text(
                            '특정 태그로 하루 목표 시간을 정하면, 타이머 탭에서 오늘 얼마나 더 해야 하는지 보여줍니다',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          const _DailyGoalEditor(),
                          const SizedBox(height: 20),
                          _section(v, '게임 보상 모드 ("살아있는 PC방")'),
                          Text(
                            '위 "오늘의 목표"를 달성하면 지정한 게임 앱을 쓸 수 있는 이용권(분)이 적립됩니다. '
                            '이용권은 다음 날로 이월되지만 최대 보유량이 있고, 하루에 쓸 수 있는 양도 따로 제한됩니다. '
                            '오늘 목표를 채우지 못한 날은 이용권이 있어도 게임을 쓸 수 없습니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          const _GameRewardEditor(),
                          const SizedBox(height: 20),
                          _section(v, '자동 타이머'),
                          SwitchListTile(
                            title: Text(
                              '작업 시작하면 자동으로 집중 타이머 시작',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '대기 중일 때 실제 마우스/키보드 입력이 아래 설정한 시간만큼 계속되면 자동으로 '
                              '집중을 시작합니다 (기본 켜짐, 6VPN 실행 여부와 무관하게 동작)',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _autoTimerEnabled,
                            onChanged: (bool val) async {
                              setState(() => _autoTimerEnabled = val);
                              await _settings.setBool(
                                SettingsService.kAutoTimerEnabled,
                                val,
                              );
                              CloudAccountService.instance.schedulePush(
                                immediate: true,
                                force: true,
                              );
                              MacSyncService.instance.schedulePush();
                              IcloudSyncService.instance.schedulePush();
                            },
                          ),
                          if (_autoTimerEnabled)
                            _sliderRow(
                              v,
                              '활동 지속 시간',
                              '$_autoTimerThresholdMin분',
                              _autoTimerThresholdMin.toDouble(),
                              1,
                              30,
                              (double x) async {
                                final int minutes = x.round();
                                setState(
                                  () => _autoTimerThresholdMin = minutes,
                                );
                                await _settings.setInt(
                                  SettingsService.kAutoTimerThresholdMin,
                                  minutes,
                                );
                                CloudAccountService.instance.schedulePush(
                                  immediate: true,
                                  force: true,
                                );
                                MacSyncService.instance.schedulePush();
                                IcloudSyncService.instance.schedulePush();
                              },
                            ),
                          if (_autoTimerEnabled)
                            Text(
                              '실제 키보드/마우스 입력이 이 시간만큼 이어지면 자동 시작됩니다. '
                              '앉아 있는지만 감지하는 기능은 아닙니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                          const SizedBox(height: 20),
                          _section(v, '자리비움 감지와 휴식 인정'),
                          SwitchListTile(
                            title: Text(
                              '자리비움 표시와 휴식 시간 인정',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '타이머는 자리비움 중에도 계속 흐릅니다. 마지막 실제 입력 후 5분부터 자리비움으로 표시하고, 설정된 휴식 시간 이상 쉬었다면 돌아올 때 이미 쉰 것으로 처리합니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _focusAutoPauseEnabled,
                            onChanged: (bool val) {
                              setState(() => _focusAutoPauseEnabled = val);
                              _settings.setBool(
                                SettingsService.kFocusAutoPauseEnabled,
                                val,
                              );
                            },
                          ),
                          if (_focusAutoPauseEnabled)
                            Padding(
                              padding: const EdgeInsets.only(top: 8, bottom: 8),
                              child: Text(
                                '자리비움 표시 기준: $_focusAutoPauseThresholdMin분',
                                style: TextStyle(color: v.inkSoft),
                              ),
                            ),
                          if (_focusAutoPauseEnabled)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                '직접 일시정지했거나 정해진 잠금 시간이면 그대로 유지됩니다.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: v.inkSoft,
                                ),
                              ),
                            ),
                          if (_focusAutoPauseEnabled)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    '이 앱들이 활성화된 상태의 입력은 "내가 돌아옴"으로 안 침 (6VPN 연동 시에만 적용, 쉼표로 구분)',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: v.inkSoft,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  TextField(
                                    controller:
                                        _focusPresenceExcludedAppsController,
                                    style: TextStyle(
                                      color: v.ink,
                                      fontSize: 13,
                                    ),
                                    decoration: const InputDecoration(
                                      hintText: 'claude.exe, powershell.exe',
                                    ),
                                    onChanged: (String val) {
                                      _settings.setString(
                                        SettingsService
                                            .kFocusPresenceExcludedApps,
                                        val,
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  // ============ 그룹 2: 휴식 & 잠금 ============
                  AdaptiveItem(
                    id: _sectionUsageId('휴식 & 잠금'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '휴식 & 잠금',
                        children: <Widget>[
                          _section(v, '야간·수면 잠금 시간표'),
                          Text(
                            '요일과 시작 시각을 지정해 야간 잠금 시간을 확인·수정하세요. 아래 기상 후 차단은 RiseSync 또는 사용자가 확인한 기상 시각을 기준으로 별도 적용됩니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 8),
                          const ScheduledBreakEditor(),
                          const SizedBox(height: 12),
                          _section(v, '기상 후 잠금'),
                          const WakeLockEditor(),
                          const SizedBox(height: 16),
                          Container(
                            margin: const EdgeInsets.only(bottom: 16),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: v.breakRed.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: v.breakRed.withValues(alpha: 0.35),
                              ),
                            ),
                            child: SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                '잠금 기능 전체 일시 중지',
                                style: TextStyle(
                                  color: v.ink,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              subtitle: Text(
                                '켜면 실제 잠금(키보드·마우스 차단)과 모든 정기/예약 잠금(야간 안전모드 등)이 완전히 멈춥니다 — '
                                '일반 뽀모도로 휴식(최대 1시간)은 평소대로 동작합니다. 진행 중이던 잠금도 즉시 해제됩니다. '
                                '차단 시간 관련 버그가 안정화됐다고 판단되면 다시 꺼주세요.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: v.inkSoft,
                                ),
                              ),
                              value: _lockFeatureDisabled,
                              onChanged: (bool val) {
                                setState(() => _lockFeatureDisabled = val);
                                _settings.setBool(
                                  SettingsService.kLockFeatureDisabled,
                                  val,
                                );
                              },
                            ),
                          ),
                          _section(v, '휴식 화면'),
                          SwitchListTile(
                            title: Text(
                              '휴식 중 일시정지 허용',
                              style: TextStyle(color: v.ink),
                            ),
                            value: _breakPauseEnabled,
                            onChanged: (bool val) {
                              setState(() => _breakPauseEnabled = val);
                              _settings.setBool(
                                SettingsService.kBreakPauseEnabled,
                                val,
                              );
                            },
                          ),
                          if (_breakPauseEnabled)
                            SwitchListTile(
                              title: Text(
                                '마우스 흔들어서 일시정지',
                                style: TextStyle(color: v.ink),
                              ),
                              value: _breakShakePauseEnabled,
                              onChanged: (bool val) {
                                setState(() => _breakShakePauseEnabled = val);
                                _settings.setBool(
                                  SettingsService.kBreakShakePauseEnabled,
                                  val,
                                );
                              },
                            ),
                          SwitchListTile(
                            title: Text(
                              '휴식 중 실제 잠금 (키보드·마우스 차단)',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '켜면 휴식 화면이 불투명하게 남은 시간을 계속 보여주고, 실제 키보드 입력과 화면 바깥 마우스 입력이 다른 앱에 전달되지 않습니다. '
                              '화면 안의 비상 작업 관리자 버튼은 계속 사용할 수 있습니다. 건너뛰기/일시정지 버튼과 Ctrl+Alt+S 단축키는 '
                              '이 모드에서 꺼집니다. 휴식이 끝나면 자동으로 풀리고, 앱에 문제가 생겨도 안전 타이머와 오류 처리로 자동 해제됩니다 '
                              '(Ctrl+Alt+Delete는 Windows 자체 기능이라 별개로 작동합니다).',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _breakStrictLockEnabled,
                            onChanged: (bool val) {
                              unawaited(_handleBreakStrictLockToggle(val));
                            },
                          ),
                          SwitchListTile(
                            title: Text(
                              '마지막 2분 동결 (색 고정 + 수정 방지)',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '켜면 집중/휴식이 2분 이하로 남았을 때 타이머 다이얼 색이 그 시점 색으로 고정되고, '
                              '"+25분 연장" 버튼도 한 번 더 눌러야 실제로 실행됩니다 — 마지막 순간에 실수로 '
                              '타이머를 건드리는 걸 막기 위한 마찰입니다. 위 "실제 잠금(키보드·마우스 차단)"과는 별개로 '
                              '켤 수 있습니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _freezeLastTwoMinutesEnabled,
                            onChanged: (bool val) {
                              setState(
                                () => _freezeLastTwoMinutesEnabled = val,
                              );
                              _settings.setBool(
                                SettingsService.kFreezeLastTwoMinutesEnabled,
                                val,
                              );
                            },
                          ),
                          ListTile(
                            leading: Icon(Icons.lock_open, color: v.breakRed),
                            title: Text(
                              '휴식 중 Windows 잠금 화면 사용 안 함',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              'Windows 로그인 화면으로 전환하지 않고 앱의 붉은 휴식 화면을 표시합니다. '
                              '로그아웃이나 세션 잠금 없이 타이머와 현재 작업을 유지합니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                          ),
                          const MacLockWindowsReadOnlyList(),
                          const SizedBox(height: 20),
                          // @incident 2026-08-03 ("디코 통화 중인데 컴터를 잠갔다"): 위 화면 잠금과
                          // "실제 잠금"(키보드·마우스 차단) 둘 다, 사전에 챗/스케줄로 예외를 설정해두지
                          // 않으면 통화 중이어도 그냥 잠갔음. 이 토글은 잠금이 걸리는 그 순간의
                          // 포그라운드 앱을 직접 확인해서 통화 앱이면 자동으로 건너뜀 — 미리
                          // 설정할 필요 없이 항상 적용됨. See CallExemptionService.
                          _section(v, '통화 중 강제 잠금 해제'),
                          Text(
                            '위 화면 잠금/"실제 잠금" 둘 다, 아래 목록의 앱이 실행 중이면 자동으로 건너뜁니다 — 미리 '
                            '예외를 설정해둘 필요 없이 지금 통화 중이면 바로 적용됩니다. 포그라운드/백그라운드 여부와 '
                            '무관하게 확인하고, "실제 잠금" 중에는 5초 간격으로 계속 재확인합니다 — 휴식 도중에 통화가 '
                            '시작돼도 자동으로 풀리고, 통화가 끝나면 남은 시간만큼 다시 잠깁니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 6),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              '통화 중 강제 잠금 해제 사용',
                              style: TextStyle(color: v.ink),
                            ),
                            value: _callExemptionEnabled,
                            onChanged: (bool val) {
                              setState(() => _callExemptionEnabled = val);
                              _settings.setBool(
                                SettingsService.kCallExemptionEnabled,
                                val,
                              );
                            },
                          ),
                          if (_callExemptionEnabled) ...<Widget>[
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: <Widget>[
                                for (final String app in _callExemptionAppsList)
                                  Chip(
                                    label: Text(
                                      app,
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                    backgroundColor: v.bg2,
                                    deleteIcon: const Icon(
                                      Icons.close,
                                      size: 14,
                                    ),
                                    onDeleted: () =>
                                        _removeCallExemptionApp(app),
                                    visualDensity: VisualDensity.compact,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: <Widget>[
                                Expanded(
                                  child: TextField(
                                    controller: _callExemptionAppsController,
                                    decoration: const InputDecoration(
                                      isDense: true,
                                      labelText: '통화 앱 실행파일 추가',
                                      hintText: '예: Slack.exe',
                                      border: OutlineInputBorder(),
                                    ),
                                    onSubmitted: (_) => _addCallExemptionApp(),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                IconButton(
                                  icon: const Icon(Icons.add_circle_outline),
                                  tooltip: '추가',
                                  onPressed: _addCallExemptionApp,
                                ),
                              ],
                            ),
                          ],
                          const SizedBox(height: 20),
                          _section(v, '잠금 예외 스케줄'),
                          Text(
                            '요일·시간대를 지정하면, 그 시간에는 휴식이 평소대로 진행되지만 "실제 잠금"(키보드·마우스 차단)과 '
                            '컴퓨터 잠금 둘 다 걸리지 않습니다. 2026-07-27: 이전에는 실제 잠금이 이 스케줄을 전혀 확인하지 '
                            '않는 버그가 있어서 예외 시간에도 잠겨버렸던 문제를 고쳤습니다 — 이제 두 잠금 방식 모두 이 '
                            '스케줄을 확인합니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),

                          const ClassLockPreparationEditor(),
                          const SizedBox(height: 12),
                          const NoLockScheduleEditor(),
                          const SizedBox(height: 12),
                          _lockExceptionChat(v),
                          const SizedBox(height: 20),
                          const SizedBox(height: 20),
                          _section(v, '휴식 배경음악'),
                          SwitchListTile(
                            title: Text(
                              '휴식 음악 재생',
                              style: TextStyle(color: v.ink),
                            ),
                            value: _musicEnabled,
                            onChanged: (bool val) {
                              setState(() => _musicEnabled = val);
                              _settings.setBool(
                                SettingsService.kBreakMusicEnabled,
                                val,
                              );
                            },
                          ),
                          const SizedBox(height: 4),
                          SegmentedButton<String>(
                            segments: const <ButtonSegment<String>>[
                              ButtonSegment<String>(
                                value: 'local',
                                label: Text('로컬 파일'),
                              ),
                              ButtonSegment<String>(
                                value: 'youtube',
                                label: Text('YouTube'),
                              ),
                              ButtonSegment<String>(
                                value: 'spotify',
                                label: Text('Spotify'),
                              ),
                            ],
                            selected: <String>{_musicSource},
                            onSelectionChanged: (Set<String> s) {
                              setState(() => _musicSource = s.first);
                              _settings.setString(
                                SettingsService.kBreakMusicSource,
                                s.first,
                              );
                            },
                          ),
                          const SizedBox(height: 8),
                          if (_musicSource == 'youtube') ...<Widget>[
                            TextFormField(
                              initialValue: _youtubePlaylist,
                              decoration: const InputDecoration(
                                labelText: 'YouTube 플레이리스트 URL 또는 ID',
                                hintText:
                                    'https://www.youtube.com/playlist?list=PL...',
                                isDense: true,
                              ),
                              onChanged: (String val) {
                                _youtubePlaylist = val;
                                _settings.setString(
                                  SettingsService.kBreakMusicYoutubePlaylist,
                                  val,
                                );
                              },
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '휴식 시작 시 브라우저에서 셔플로 재생됩니다 (매번 다른 곡)',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                          ] else if (_musicSource == 'spotify') ...<Widget>[
                            TextFormField(
                              initialValue: _spotifyUrl,
                              decoration: const InputDecoration(
                                labelText: 'Spotify 플레이리스트 URL',
                                hintText:
                                    'https://open.spotify.com/playlist/...',
                                isDense: true,
                              ),
                              onChanged: (String val) {
                                _spotifyUrl = val;
                                _settings.setString(
                                  SettingsService.kBreakMusicSpotifyUrl,
                                  val,
                                );
                              },
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '휴식 시작 시 Spotify가 열립니다 (자동재생은 Spotify 설정에 따라 다를 수 있음)',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                          ],
                          if (_musicSource == 'local')
                            _sliderRow(
                              v,
                              '볼륨',
                              '${(_musicVolume * 100).round()}%',
                              _musicVolume,
                              0,
                              1,
                              (double x) {
                                setState(() => _musicVolume = x);
                                _settings.setDouble(
                                  SettingsService.kBreakMusicVolume,
                                  x,
                                );
                              },
                            ),
                          if (_musicSource == 'local')
                            Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    _musicPath == null || _musicPath!.isEmpty
                                        ? '선택된 파일 없음'
                                        : _musicPath!,
                                    style: TextStyle(
                                      color: v.inkSoft,
                                      fontSize: 12,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                TextButton(
                                  onPressed: () async {
                                    final FilePickerResult? result =
                                        await FilePicker.pickFiles(
                                          type: FileType.custom,
                                          allowedExtensions: <String>[
                                            'mp3',
                                            'wav',
                                            'ogg',
                                            'm4a',
                                          ],
                                        );
                                    final String? path =
                                        result?.files.single.path;
                                    if (path != null) {
                                      setState(() => _musicPath = path);
                                      await _settings.setString(
                                        SettingsService.kBreakMusicPath,
                                        path,
                                      );
                                    }
                                  },
                                  child: const Text('파일 선택'),
                                ),
                              ],
                            ),
                          if (_musicSource == 'local')
                            Text(
                              'mp3/wav 파일을 직접 골라 사용하세요 (기본 제공 음원 없음)',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                        ],
                      ),
                    ),
                  ),
                  // ============ 그룹 3: 태그 자동 분류 ============
                  AdaptiveItem(
                    id: _sectionUsageId('태그 자동 분류'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '태그 자동 분류',
                        children: <Widget>[
                          _section(v, '앱 자동 태그'),
                          Text(
                            '집중 세션 중 6VPN을 통해 3분마다 사용 중인 앱을 확인해, 많이 쓰는 앱을 자동으로 태그와 매칭합니다. '
                            '태그를 직접 수정하거나, 껐다 켜거나, 매칭을 완전히 지울 수 있습니다',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          _appTagRulesSection(v),
                        ],
                      ),
                    ),
                  ),
                  // ============ 그룹 4: 외형 & 창 ============
                  AdaptiveItem(
                    id: _sectionUsageId('외형 & 창'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '외형 & 창',
                        children: <Widget>[
                          _section(v, t('테마', 'Theme')),
                          SegmentedButton<ThemeMode>(
                            segments: <ButtonSegment<ThemeMode>>[
                              ButtonSegment<ThemeMode>(
                                value: ThemeMode.system,
                                label: Text(t('시스템', 'System')),
                              ),
                              ButtonSegment<ThemeMode>(
                                value: ThemeMode.light,
                                label: Text(t('라이트', 'Light')),
                              ),
                              ButtonSegment<ThemeMode>(
                                value: ThemeMode.dark,
                                label: Text(t('다크', 'Dark')),
                              ),
                            ],
                            selected: <ThemeMode>{appSettings.themeMode},
                            onSelectionChanged: (Set<ThemeMode> s) {
                              ref
                                  .read(appSettingsProvider.notifier)
                                  .setThemeMode(s.first);
                            },
                          ),
                          const SizedBox(height: 20),
                          // "language" 검색으로 찾을 수 있게 이름 그대로 둠 — 앱 내부 언어 전환
                          // (2026-09-01, 사용자 기본 요청: KR/EN 둘 다 지원 + 앱 내에서 전환 가능해야 함).
                          _section(v, t('언어 (Language)', 'Language (언어)')),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: AppLanguage.values.map((AppLanguage lang) {
                              final bool selected = appSettings.language == lang;
                              return ChoiceChip(
                                label: Text(lang.nativeLabel),
                                selected: selected,
                                onSelected: (_) {
                                  ref
                                      .read(appSettingsProvider.notifier)
                                      .setLanguage(lang);
                                },
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 20),
                          _section(v, '위젯 투명도'),
                          _sliderRow(
                            v,
                            '평소',
                            '${(_idleOpacity * 100).round()}%',
                            _idleOpacity,
                            0.05,
                            0.6,
                            (double x) {
                              setState(() => _idleOpacity = x);
                              _settings.setDouble(
                                SettingsService.kWidgetOpacityIdle,
                                x,
                              );
                            },
                          ),
                          _sliderRow(
                            v,
                            '호버 시',
                            '${(_hoverOpacity * 100).round()}%',
                            _hoverOpacity,
                            0.4,
                            1.0,
                            (double x) {
                              setState(() => _hoverOpacity = x);
                              _settings.setDouble(
                                SettingsService.kWidgetOpacityHover,
                                x,
                              );
                            },
                          ),
                          const SizedBox(height: 20),
                          _section(v, '창 동작'),
                          SwitchListTile(
                            title: Text(
                              '사용 안 할 때 위젯 자동 숨김',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '끄면(기본값) 위젯이 항상 화면에 떠 있습니다. 켜면 5분간 조작이 없을 때 자동으로 숨겨집니다',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _idleAutoHideEnabled,
                            onChanged: (bool val) {
                              setState(() => _idleAutoHideEnabled = val);
                              _settings.setBool(
                                SettingsService.kIdleAutoHideEnabled,
                                val,
                              );
                              IdleHideController.instance.setEnabled(val);
                            },
                          ),
                          SwitchListTile(
                            title: Text(
                              '항상 켜놓기',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '6VPN처럼 항상 백그라운드에서 대기합니다(기본값). 창을 최소화하거나 닫아도 절대 종료되지 않고 '
                              '위젯/트레이로만 내려갑니다. 끄면, 대기 중이고 자동 타이머도 꺼져 있을 때 최소화/닫기가 앱을 '
                              '실제로 종료합니다',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _alwaysRunInBackground,
                            onChanged: (bool val) {
                              setState(() => _alwaysRunInBackground = val);
                              _settings.setBool(
                                SettingsService.kAlwaysRunInBackground,
                                val,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  // ============ 그룹 5: 시스템 연동 ============
                  AdaptiveItem(
                    id: _sectionUsageId('시스템 연동'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '시스템 연동',
                        children: <Widget>[
                          _section(v, 'Windows 자동 시작'),
                          SwitchListTile(
                            title: Text(
                              '부팅 시 자동 실행',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              _autostartError ??
                                  '컴퓨터를 켜면 이 앱이 자동으로 열려 트레이에 대기합니다',
                              style: TextStyle(
                                fontSize: 11,
                                color: _autostartError == null
                                    ? v.inkSoft
                                    : Theme.of(context).colorScheme.error,
                              ),
                            ),
                            value: _autostart,
                            onChanged: (bool val) async {
                              final bool previous = _autostart;
                              setState(() {
                                _autostart = val;
                                _autostartError = null;
                              });
                              final bool applied = val
                                  ? await AutostartService.instance.enable()
                                  : await AutostartService.instance.disable();
                              if (!mounted) return;
                              setState(() {
                                _autostart = applied ? val : previous;
                                _autostartError = applied
                                    ? null
                                    : 'Windows 자동 시작 설정을 확인하지 못했습니다. 기존 설정을 유지했습니다.';
                              });
                            },
                          ),
                          const SizedBox(height: 20),
                          FocusRestModuleHost.instance.buildSettingsCard(),
                          const SizedBox(height: 20),
                          _section(v, '6VPN 연동'),
                          Row(
                            children: <Widget>[
                              Container(
                                width: 10,
                                height: 10,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: bridge.isConnected
                                      ? v.focusGreen
                                      : v.inkSoft,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                bridge.isConnected
                                    ? '6VPN 연동됨 (포트 ${bridge.connectedPort})'
                                    : '연동 안 됨 (6VPN 미실행)',
                                style: TextStyle(color: v.inkSoft),
                              ),
                            ],
                          ),
                          const SizedBox(height: 20),
                          _section(v, '앱 자체 업데이트'),
                          if (Platform.isWindows) ...<Widget>[
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.delete_outline, size: 17),
                              label: const Text('Vintage Pomodoro 제거'),
                              onPressed: () => showUninstallSheet(context),
                            ),
                          ],
                          FutureBuilder<bool>(
                            future: AppUpdateService.instance
                                .automaticEnabled(),
                            builder: (context, snapshot) => SwitchListTile(
                              title: const Text('새 버전 자동 적용'),
                              subtitle: const Text(
                                '매분 새 버전을 확인하고 타이머가 쉬는 동안 적용합니다.',
                              ),
                              value: snapshot.data ?? true,
                              onChanged: (value) async {
                                await AppUpdateService.instance.setAutomatic(
                                  value,
                                );
                                if (mounted) setState(() {});
                              },
                            ),
                          ),
                          Text(
                            '새 버전의 전체 파일을 검증한 뒤 앱이 스스로 종료하고 다시 시작합니다. '
                            '꺼졌다가 자동으로 다시 켜져요 — 진행 중인 세션은 정상적으로 복원됩니다.',
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: <Widget>[
                              OutlinedButton.icon(
                                icon: _selfUpdating
                                    ? SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: v.brass,
                                        ),
                                      )
                                    : const Icon(Icons.refresh, size: 16),
                                label: Text(
                                  _selfUpdating
                                      ? '업데이트 준비 중...'
                                      : '지금 새 버전 확인 및 적용',
                                ),
                                onPressed: _selfUpdating
                                    ? null
                                    : _confirmAndTriggerSelfRebuild,
                              ),
                            ],
                          ),
                          if (_selfUpdateError != null) ...<Widget>[
                            const SizedBox(height: 8),
                            Text(
                              _selfUpdateError!,
                              style: TextStyle(fontSize: 11, color: v.breakRed),
                            ),
                          ],
                          const SizedBox(height: 16),
                          _buildReleaseUpdateBanner(v),
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            onPressed: () =>
                                showPomodoroFeedbackDialog(context),
                            icon: const Icon(Icons.feedback_outlined),
                            label: const Text('피드백 보내기 · 사진 첨부 가능'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // ============ 그룹 6: 기기 간 동기화 ============
                  AdaptiveItem(
                    id: _sectionUsageId('기기 간 동기화'),
                    builder: (BuildContext context, int step) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _collapsibleGroup(
                        v,
                        '기기 간 동기화',
                        children: <Widget>[
                          Text(
                            CloudAccountService.instance.isLoggedIn
                                ? 'Blue Cloud 계정 연결됨'
                                : 'Blue Cloud 계정 로그인 필요',
                            style: TextStyle(
                              fontSize: 12,
                              color: CloudAccountService.instance.isLoggedIn
                                  ? v.focusGreen
                                  : v.breakRed,
                            ),
                          ),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              'Mac/Windows 설정 동기화',
                              style: TextStyle(color: v.ink),
                            ),
                            subtitle: Text(
                              '로그인한 계정의 타이머 설정을 이 PC에 가져오고 변경을 동기화합니다. '
                              '같은 설정이 양쪽에서 바뀌면 최신 변경을 적용하고, 대체된 PC 값은 복구 기록에 보관합니다. '
                              '끄면 이 PC에는 계정 설정을 적용하지 않습니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            value: _syncSettingsSyncEnabled,
                            onChanged: (bool value) async {
                              await _settings.setBool(
                                SettingsService.kSyncSettingsSyncEnabled,
                                value,
                              );
                              if (!mounted) return;
                              setState(() => _syncSettingsSyncEnabled = value);
                            },
                          ),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: _archivedSettingsRestoreBusy
                                  ? null
                                  : _restoreArchivedTimerSettings,
                              icon: _archivedSettingsRestoreBusy
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.restore, size: 16),
                              label: const Text('이전 설치 백업에서 타이머 설정 복원'),
                            ),
                          ),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: _showSettingsSyncConflictHistory,
                              icon: const Icon(Icons.history, size: 16),
                              label: const Text('설정 충돌 기록 보기'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (false)
                    AdaptiveItem(
                      id: _sectionUsageId('기기 간 동기화'),
                      builder: (BuildContext context, int step) => Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: _collapsibleGroup(
                          v,
                          '기기 간 동기화',
                          children: <Widget>[
                            _buildSyncStatusLine(v),
                            const SizedBox(height: 12),
                            _section(v, 'Mac/iPhone과 동기화'),
                            Text(
                              '같은 와이파이에 있는 Mac/iPhone 앱과 타이머·설정을 동기화합니다',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            const SizedBox(height: 8),
                            SwitchListTile(
                              title: Text(
                                'Mac/Windows 설정 동기화',
                                style: TextStyle(color: v.ink),
                              ),
                              subtitle: Text(
                                '꺼두면(기본값) 이 PC 설정을 Mac 쪽으로 보내기만 합니다(안전). 켜면 강제 잠금 '
                                'on/off, 잠금 스케줄(몇시~몇시)처럼 원격 기기에서 바뀐 값도 이 PC에 자동으로 '
                                '반영됩니다 — 위의 "원격 기기 상태를 자동으로 따라가기"(타이머 시작/정지)와는 '
                                '별개 스위치입니다.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: v.inkSoft,
                                ),
                              ),
                              value: _syncSettingsSyncEnabled,
                              onChanged: (bool val) {
                                setState(() => _syncSettingsSyncEnabled = val);
                                _settings.setBool(
                                  SettingsService.kSyncSettingsSyncEnabled,
                                  val,
                                );
                              },
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: <Widget>[
                                OutlinedButton(
                                  onPressed:
                                      _wifiSyncStatus ==
                                          _WifiSyncStatus.scanning
                                      ? null
                                      : _onUseCurrentWifiPressed,
                                  child: Text(
                                    _wifiSyncStatus == _WifiSyncStatus.scanning
                                        ? '현재 와이파이에서 서버 찾는 중...'
                                        : '현재 와이파이 사용하기',
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            if (_wifiSyncStatus == _WifiSyncStatus.found &&
                                _syncApiBaseUrl != null)
                              Text(
                                '연결됨: $_syncApiBaseUrl',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: v.focusGreen,
                                ),
                              )
                            else if (_wifiSyncStatus == _WifiSyncStatus.failed)
                              Text(
                                '같은 와이파이에서 서버를 찾지 못했어요.',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: v.breakRed,
                                ),
                              ),
                            if (_wifiSyncStatus ==
                                _WifiSyncStatus.found) ...<Widget>[
                              const SizedBox(height: 10),
                              SwitchListTile(
                                title: Text(
                                  '원격 기기 상태를 자동으로 따라가기',
                                  style: TextStyle(color: v.ink),
                                ),
                                subtitle: Text(
                                  '꺼두면 이 PC의 상태를 Mac/iPhone 쪽으로 보내기만 합니다(안전). 켜면 반대로, '
                                  'Mac에서 집중을 시작하면 여기서도 자동으로 시작됩니다(대기 중일 때만 — 진행 중인 '
                                  '세션을 끊지는 않음)',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: v.inkSoft,
                                  ),
                                ),
                                value: _syncMirrorRemote,
                                onChanged: (bool val) {
                                  setState(() => _syncMirrorRemote = val);
                                  _settings.setBool(
                                    SettingsService.kSyncMirrorRemoteEnabled,
                                    val,
                                  );
                                },
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 12,
                                  right: 12,
                                  top: 4,
                                ),
                                child: TextField(
                                  controller: _syncApiTokenController,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  decoration: const InputDecoration(
                                    labelText: 'Mac 토큰',
                                    hintText: '선택사항',
                                    isDense: true,
                                  ),
                                  onChanged: (String val) {
                                    _settings.setString(
                                      SettingsService.kSyncApiToken,
                                      val.trim(),
                                    );
                                  },
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 12,
                                  right: 12,
                                  top: 4,
                                ),
                                child: Text(
                                  'Mac 서버에서 `POMODORO_TOKEN`을 켠 경우에만 입력하세요. 비워두면 토큰 없이 연결합니다.',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: v.inkSoft,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: 20),
                            _section(v, '클라우드 폴더로 동기화 (같은 와이파이가 아니어도 가능)'),
                            Text(
                              '공유 클라우드 폴더에 파일을 주고받는 방식이라, 서로 다른 네트워크에서도 동기화되고 '
                              'Mac에서 보낸 명령(집중 시작 등)도 받을 수 있습니다. iCloud Drive / OneDrive / '
                              'Google Drive / Dropbox 중 설치된 걸 자동으로 찾고, 없으면 폴더를 직접 지정할 수 '
                              '있습니다. iCloud가 없어도 Windows에서 계속 동작합니다.',
                              style: TextStyle(fontSize: 11, color: v.inkSoft),
                            ),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton.icon(
                                icon: const Icon(Icons.help_outline, size: 16),
                                label: const Text('설정 방법 / 자주 하는 실수 보기'),
                                onPressed: () =>
                                    _showCloudSyncGuideDialog(context, v),
                              ),
                            ),
                            const SizedBox(height: 8),
                            SwitchListTile(
                              title: Text(
                                '클라우드 동기화 사용',
                                style: TextStyle(color: v.ink),
                              ),
                              subtitle: _icloudSyncChecking
                                  ? Text(
                                      '동기화 폴더 확인 중...',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: v.inkSoft,
                                      ),
                                    )
                                  : _icloudSyncEnabled
                                  ? Text(
                                      _icloudSyncFolderPath != null
                                          ? '감지됨: $_icloudSyncFolderPath'
                                          : '어떤 클라우드 폴더도 찾지 못했어요 — 아래에서 폴더를 직접 선택하세요',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: _icloudSyncFolderPath != null
                                            ? v.focusGreen
                                            : v.breakRed,
                                      ),
                                    )
                                  : null,
                              value: _icloudSyncEnabled,
                              onChanged: _onIcloudSyncToggled,
                            ),
                            if (_icloudSyncEnabled) ...<Widget>[
                              const SizedBox(height: 6),
                              if (_icloudSyncFolderPath != null)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    left: 12,
                                    bottom: 6,
                                  ),
                                  child: Row(
                                    children: <Widget>[
                                      TextButton(
                                        onPressed: () => _openFolderInExplorer(
                                          _icloudSyncFolderPath!,
                                        ),
                                        child: const Text('현재 폴더 열기'),
                                      ),
                                    ],
                                  ),
                                ),
                              if (_icloudSyncCandidates.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    left: 12,
                                    bottom: 6,
                                  ),
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: _icloudSyncCandidates
                                        .map(
                                          (CloudCandidate c) => ChoiceChip(
                                            label: Text(c.label),
                                            selected:
                                                _icloudSyncManualOverride ==
                                                    c.root ||
                                                (_icloudSyncManualOverride ==
                                                        null &&
                                                    _icloudSyncFolderPath
                                                            ?.startsWith(
                                                              c.root,
                                                            ) ==
                                                        true),
                                            selectedColor: v.brass.withValues(
                                              alpha: 0.35,
                                            ),
                                            backgroundColor: v.bg2,
                                            onSelected: (bool _) =>
                                                _onIcloudCandidateChosen(
                                                  c.root,
                                                ),
                                          ),
                                        )
                                        .toList(),
                                  ),
                                ),
                              Padding(
                                padding: const EdgeInsets.only(left: 12),
                                child: Row(
                                  children: <Widget>[
                                    TextButton(
                                      onPressed: _onIcloudPickFolderManually,
                                      child: const Text('파일 경로 찾기...'),
                                    ),
                                    if (_icloudSyncManualOverride != null)
                                      TextButton(
                                        onPressed: _onIcloudResetToAuto,
                                        child: const Text('이 경로로 하기 취소'),
                                      ),
                                    if (_icloudSyncManualOverride != null)
                                      TextButton(
                                        onPressed: () =>
                                            _onIcloudCandidateChosen(
                                              _icloudSyncManualOverride!,
                                            ),
                                        child: const Text('이 경로로 하기'),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// @incident 2026-07-29: 이 설정에서 자동/수동으로 고른 폴더가 이름만 클라우드
  /// 서비스처럼 보일 뿐 실제로는 한 번도 업로드된 적 없는 평범한 로컬 폴더였던 사고가
  /// 두 번(iCloud로 착각한 로컬 폴더, "gdrive"라는 이름의 새로 만든 빈 로컬 폴더) 있었음
  /// — 자동 감지가 실제 클라우드 클라이언트의 마운트/설치 경로를 보고 찾긴 하지만,
  /// 수동으로 "파일 경로 찾기"를 눌러 아무 폴더나 고르면 이런 실수가 재현될 수 있어서
  /// 사용자가 직접 확인할 수 있는 절차를 안내에 넣어둠.
  void _showCloudSyncGuideDialog(BuildContext context, VintageColors v) {
    showDialog<void>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('클라우드 폴더 동기화 — 설정 방법'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '1. 준비',
                style: TextStyle(fontWeight: FontWeight.bold, color: v.ink),
              ),
              Text(
                'Mac과 이 Windows PC 양쪽에 같은 클라우드 서비스(iCloud Drive / OneDrive / '
                'Google Drive / Dropbox 중 아무거나)가 설치돼 있고, 같은 계정으로 로그인돼 '
                '있어야 합니다. 둘 중 하나에만 설치돼 있으면 동기화가 안 됩니다.',
                style: TextStyle(fontSize: 12, color: v.inkSoft),
              ),
              const SizedBox(height: 10),
              Text(
                '2. 폴더 선택',
                style: TextStyle(fontWeight: FontWeight.bold, color: v.ink),
              ),
              Text(
                '위 목록에서 감지된 서비스를 선택하거나, "파일 경로 찾기"로 직접 고르세요. '
                '보통 앱 시작 메뉴에서 그 서비스 아이콘을 눌러 열리는 폴더(예: Google Drive는 '
                '탐색기 사이드바의 "Google Drive" 항목, 또는 File Stream이면 G: 같은 드라이브 '
                '문자) 안쪽을 골라야 합니다.',
                style: TextStyle(fontSize: 12, color: v.inkSoft),
              ),
              const SizedBox(height: 10),
              Text(
                '3. ⚠️ 가장 흔한 실수 — 이름만 비슷한 로컬 폴더',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: v.breakRed,
                ),
              ),
              Text(
                '바탕화면이나 다른 곳에 "iCloud", "gdrive"처럼 이름만 그럴듯한 폴더가 있어도, '
                '그게 실제로 클라우드에 업로드되는 폴더라는 보장은 없습니다 — 그냥 평범한 '
                '로컬 폴더일 수 있습니다. 진짜 동기화 폴더인지 확인하는 방법: 탐색기에서 그 '
                '폴더를 열었을 때 파일 옆에 구름/체크 아이콘이 보이는지, 또는 그 서비스의 '
                '공식 앱(트레이 아이콘)에서 "이 폴더 열기" 메뉴로 들어간 폴더가 맞는지 '
                '확인하세요. 이름만 보고 고르면 동기화가 조용히 실패합니다(에러 없이 그냥 '
                '아무 데도 안 감).',
                style: TextStyle(fontSize: 12, color: v.inkSoft),
              ),
              const SizedBox(height: 10),
              Text(
                '4. 확인',
                style: TextStyle(fontWeight: FontWeight.bold, color: v.ink),
              ),
              Text(
                '폴더를 고른 뒤 "현재 폴더 열기"로 실제 위치를 열어 state_windows.json이 '
                '생겼는지 확인하고, 몇 분 뒤 Mac에서도 같은 폴더에 그 파일이 보이는지 '
                '확인해보세요. Mac 쪽에도 똑같은 공유 폴더(PomodoroSync)를 가리키도록 맞춰야 '
                '서로 인식합니다.',
                style: TextStyle(fontSize: 12, color: v.inkSoft),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('닫기'),
          ),
        ],
      ),
    );
  }

  Widget _appTagRulesSection(VintageColors v) {
    if (_appTagRules.isEmpty) {
      return Text(
        '아직 감지된 앱이 없습니다 — 6VPN이 실행 중일 때 집중 세션을 진행하면 자동으로 채워집니다',
        style: TextStyle(fontSize: 12, color: v.inkSoft),
      );
    }
    return Column(
      children: _appTagRules.map((Map<String, Object?> rule) {
        final String appExe = rule['app_exe'] as String;
        final String? tag = rule['tag'] as String?;
        final bool enabled = (rule['enabled'] as int) == 1;
        final int usageSec = _appUsageTotals[appExe] ?? 0;
        return Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: v.paper,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: v.rule),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      appExe,
                      style: TextStyle(
                        color: v.ink,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${parseAppTagsCsv(tag).isEmpty ? '태그 없음' : parseAppTagsCsv(tag).join(', ')} · 누적 ${formatHm(usageSec)}',
                      style: TextStyle(fontSize: 11, color: v.inkSoft),
                    ),
                  ],
                ),
              ),
              Switch(
                value: enabled,
                onChanged: (bool val) =>
                    _toggleAppTagRuleEnabled(appExe, tag, val),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: () => _editAppTagRuleTag(appExe, tag, enabled),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: () => _removeAppTagRule(appExe),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  /// Chat-driven lock exceptions — scoped-down analog of 6VPN's chat
  /// schedule system (natural language -> parsed rule -> applied + logged),
  /// but here the only possible rule is "don't lock during this window".
  /// Also reachable via [LockExceptionApiServer] (POST /lock-exception) for
  /// the "API 방식" half of the request.
  Widget _lockExceptionChat(VintageColors v) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: v.bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '채팅으로 잠금 예외 만들기',
            style: TextStyle(
              fontFamily: context.vintageSerifFont,
              fontFamilyFallback: kSerifFallback,
              fontWeight: FontWeight.bold,
              color: v.brass2,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '수업/화상통화처럼 특정 시간에만 잠그지 않게 하고 싶을 때 여기에 적어주세요. '
            '예: "오늘 오후 2시부터 4시까지 수업", "지금부터 2시간 동안 화상통화"',
            style: TextStyle(fontSize: 11, color: v.inkSoft),
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('연결된 모든 기기에 적용'),
            subtitle: Text(
              _lockExceptionAllDevices
                  ? '기본값: 다른 연결 기기에도 같은 만료 시각으로 전달'
                  : '기기별 테스트용: 이 기기에만 적용하고 동기화하지 않음',
              style: TextStyle(fontSize: 11, color: v.inkSoft),
            ),
            value: _lockExceptionAllDevices,
            onChanged: (bool value) =>
                setState(() => _lockExceptionAllDevices = value),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _lockExceptionController,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _onSubmitLockException(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _onSubmitLockException,
                child: const Text('적용'),
              ),
            ],
          ),
          if (_lockExceptionFeedback != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _lockExceptionFeedback!,
                style: TextStyle(
                  fontSize: 12,
                  color: _lockExceptionFeedbackIsError
                      ? v.breakRed
                      : v.focusGreen,
                ),
              ),
            ),
          if (_lockExceptions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              '적용된 예외',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: v.ink,
              ),
            ),
            const SizedBox(height: 4),
            ..._lockExceptions.asMap().entries.map((
              MapEntry<int, LockExceptionIntent> entry,
            ) {
              final LockExceptionIntent e = entry.value;
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '${e.reasonLabel} · ${_fmtRange(e)}',
                        style: TextStyle(fontSize: 12, color: v.inkSoft),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.close, size: 16, color: v.inkSoft),
                      onPressed: () async {
                        await LockExceptionService.instance.cancelAt(entry.key);
                        await _refreshLockExceptions();
                      },
                    ),
                  ],
                ),
              );
            }),
          ],
          const SizedBox(height: 6),
          Text(
            'API 기본 범위는 모든 기기입니다. 기기 테스트만 하려면 scope를 deviceOnly로 지정하세요: '
            'POST http://127.0.0.1:${8790}/lock-exception {"message":"...","scope":"deviceOnly"}',
            style: TextStyle(
              fontSize: 10.5,
              color: v.inkSoft,
              fontStyle: FontStyle.italic,
            ),
          ),
        ],
      ),
    );
  }

  /// Top-level category — bigger than [_section], preceded by a divider,
  /// and now COLLAPSIBLE (2026-07-28 redesign, user feedback: "설정이 전부
  /// 다 보여주는 형식이어서 너무 쭉 내려야 함" — the previous version, per the
  /// 2026-07-27 feedback below, grouped things visually but still rendered
  /// every group's full contents at once). Tap the header (title or
  /// chevron) to toggle. [_section] remains the finer-grained heading used
  /// WITHIN a group. Returns a `List<Widget>` (header + body) meant to be
  /// spread (`...`) directly into the outer ListView's children.
  ///
  /// (2026-07-27 user feedback this replaces: "모든 게 다 때려박혀있고 순서가
  /// 엉망" — that pass added the visual grouping/dividers below; this pass
  /// makes the groups actually collapse instead of just being labeled.)
  List<Widget> _collapsibleGroup(
    VintageColors v,
    String title, {
    bool first = false,
    required List<Widget> children,
  }) {
    final bool expanded = _isGroupExpanded(title);
    return <Widget>[
      Padding(
        key: _keyFor(title),
        padding: EdgeInsets.only(
          top: first ? 0 : 28,
          bottom: expanded ? 14 : 4,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (!first) ...<Widget>[
              Divider(color: v.rule, thickness: 1),
              const SizedBox(height: 14),
            ],
            InkWell(
              onTap: () => _toggleGroup(title),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontFamily: context.vintageSerifFont,
                        fontFamilyFallback: kSerifFallback,
                        fontWeight: FontWeight.bold,
                        color: v.ink,
                        fontSize: 19,
                      ),
                    ),
                  ),
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    color: v.inkSoft,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      AnimatedCrossFade(
        firstChild: const SizedBox(width: double.infinity, height: 0),
        secondChild: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
        crossFadeState: expanded
            ? CrossFadeState.showSecond
            : CrossFadeState.showFirst,
        duration: const Duration(milliseconds: 180),
        sizeCurve: Curves.easeInOut,
      ),
    ];
  }

  void _addCallExemptionApp() {
    final String raw = _callExemptionAppsController.text.trim();
    if (raw.isEmpty) return;
    final String normalized = raw.toLowerCase().endsWith('.exe')
        ? raw
        : '$raw.exe';
    if (_callExemptionAppsList.any(
      (String a) => a.toLowerCase() == normalized.toLowerCase(),
    )) {
      _callExemptionAppsController.clear();
      return;
    }
    setState(() {
      _callExemptionAppsList = <String>[..._callExemptionAppsList, normalized];
      _callExemptionAppsController.clear();
    });
    _settings.setString(
      SettingsService.kCallExemptionApps,
      _callExemptionAppsList.join(','),
    );
  }

  void _removeCallExemptionApp(String app) {
    setState(() {
      _callExemptionAppsList = _callExemptionAppsList
          .where((String a) => a != app)
          .toList();
    });
    _settings.setString(
      SettingsService.kCallExemptionApps,
      _callExemptionAppsList.join(','),
    );
  }

  /// "Mac과 마지막으로 언제 동기화됐는지 화면에서 알 수 없다" (2026-08-12 gap found
  /// while fixing the cross-channel double-mirror bug) — both sync channels
  /// already track the last remote update they've seen/applied (now a
  /// single shared key, [SettingsService.kSyncLastAppliedRemoteUpdatedAt]);
  /// this just surfaces that existing value as a relative-time label plus a
  /// soft "연결 끊김" hint when it's gone stale, with zero new polling.
  static const Duration _kSyncStaleHint = Duration(minutes: 2);

  Widget _buildSyncStatusLine(VintageColors v) {
    final bool anySyncEnabled =
        _syncMirrorRemote || _icloudSyncEnabled || _syncSettingsSyncEnabled;
    final int? lastMs = _lastRemoteSyncAtMs;
    if (lastMs == null) {
      return Text(
        anySyncEnabled ? '마지막 동기화: 아직 없음' : '마지막 동기화: -',
        style: TextStyle(fontSize: 11, color: v.inkSoft),
      );
    }
    final Duration age = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(lastMs),
    );
    final bool stale = anySyncEnabled && age > _kSyncStaleHint;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Text(
          '마지막 동기화: ${_relativeTimeLabel(age)}',
          style: TextStyle(fontSize: 11, color: stale ? v.breakRed : v.inkSoft),
        ),
        if (stale) ...<Widget>[
          const SizedBox(width: 8),
          Text(
            '연결 끊김 — Mac 앱이 꺼져있을 수 있음',
            style: TextStyle(
              fontSize: 11,
              color: v.breakRed,
              fontStyle: FontStyle.italic,
            ),
          ),
        ],
      ],
    );
  }

  String _relativeTimeLabel(Duration age) {
    if (age.inSeconds < 60) return '방금';
    if (age.inMinutes < 60) return '${age.inMinutes}분 전';
    if (age.inHours < 24) return '${age.inHours}시간 전';
    return '${age.inDays}일 전';
  }

  Widget _section(VintageColors v, String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontFamily: context.vintageSerifFont,
          fontFamilyFallback: kSerifFallback,
          fontWeight: FontWeight.bold,
          color: v.brass2,
          fontSize: 15,
        ),
      ),
    );
  }

  Widget _sliderRow(
    VintageColors v,
    String label,
    String valueLabel,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged,
  ) {
    return Row(
      children: <Widget>[
        SizedBox(
          width: 80,
          child: Text(label, style: TextStyle(color: v.ink)),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            activeColor: v.brass,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 50,
          child: Text(
            valueLabel,
            style: TextStyle(color: v.inkSoft, fontSize: 12),
          ),
        ),
      ],
    );
  }
}

class _GameRewardEditor extends ConsumerStatefulWidget {
  const _GameRewardEditor();

  @override
  ConsumerState<_GameRewardEditor> createState() => _GameRewardEditorState();
}

class _GameRewardEditorState extends ConsumerState<_GameRewardEditor> {
  final TextEditingController _exeController = TextEditingController();
  bool _seeded = false;
  GameRewardWallet? _wallet;
  bool _pausingPreset = false;

  @override
  void initState() {
    super.initState();
    _refreshWallet();
  }

  @override
  void dispose() {
    _exeController.dispose();
    super.dispose();
  }

  Future<void> _refreshWallet() async {
    final GameRewardWallet w = await ref
        .read(gameRewardConfigProvider.notifier)
        .refresh();
    if (mounted) setState(() => _wallet = w);
  }

  /// 정확한 .exe 이름을 몰라도 되도록, 지금 실행 중인 앱/게임 목록에서 체크만 하면
  /// 되게 해주는 피커. 선택 결과는 기존 목록과 합쳐서(합집합) 저장 — 이미 등록해둔
  /// 게임이 새로 고를 때 사라지지 않게 함.
  Future<void> _openRunningAppsPicker() async {
    final GameRewardConfig config = ref.read(gameRewardConfigProvider);
    final List<String>? picked = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute<List<String>>(
        builder: (_) => RunningAppsPickerScreen(
          alreadyChosenExeNames: config.exeNames.toSet(),
        ),
      ),
    );
    if (picked == null || !mounted) return;

    final List<String> merged = <String>{...config.exeNames, ...picked}.toList()
      ..sort();
    await ref
        .read(gameRewardConfigProvider.notifier)
        .setExeList(merged.join(', '));
    setState(() {
      _exeController.text = merged.join(', ');
    });
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final GameRewardConfig config = ref.watch(gameRewardConfigProvider);
    if (!_seeded) {
      _exeController.text = config.exeNames.join(', ');
      _seeded = true;
    }
    final GameRewardWallet? w = _wallet;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('게임 보상 모드 사용', style: TextStyle(color: v.ink)),
          value: config.enabled,
          onChanged: (bool val) =>
              ref.read(gameRewardConfigProvider.notifier).setEnabled(val),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: _openRunningAppsPicker,
            icon: const Icon(Icons.checklist, size: 16),
            label: const Text('실행 중인 앱에서 고르기'),
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _exeController,
          decoration: const InputDecoration(
            isDense: true,
            labelText: '지정 게임 실행파일 (직접 입력도 가능)',
            hintText: '예: steam.exe, valorant.exe',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (String v) =>
              ref.read(gameRewardConfigProvider.notifier).setExeList(v),
          onEditingComplete: () => ref
              .read(gameRewardConfigProvider.notifier)
              .setExeList(_exeController.text),
        ),
        const SizedBox(height: 10),
        _sliderRow(
          v,
          '하루 목표 적립',
          '${config.dailyRewardMin}분',
          config.dailyRewardMin.toDouble(),
          0,
          240,
          (double x) {
            ref
                .read(gameRewardConfigProvider.notifier)
                .setRules(
                  dailyRewardMin: x.round(),
                  weeklyBonusMin: config.weeklyBonusMin,
                  maxBankMin: config.maxBankMin,
                  dailyCapMin: config.dailyCapMin,
                );
          },
        ),
        _sliderRow(
          v,
          '주간 목표 보너스',
          '${config.weeklyBonusMin}분',
          config.weeklyBonusMin.toDouble(),
          0,
          240,
          (double x) {
            ref
                .read(gameRewardConfigProvider.notifier)
                .setRules(
                  dailyRewardMin: config.dailyRewardMin,
                  weeklyBonusMin: x.round(),
                  maxBankMin: config.maxBankMin,
                  dailyCapMin: config.dailyCapMin,
                );
          },
        ),
        _sliderRow(
          v,
          '최대 이월 보유량',
          formatHm(config.maxBankMin * 60),
          config.maxBankMin.toDouble(),
          0,
          24 * 60,
          (double x) {
            ref
                .read(gameRewardConfigProvider.notifier)
                .setRules(
                  dailyRewardMin: config.dailyRewardMin,
                  weeklyBonusMin: config.weeklyBonusMin,
                  maxBankMin: x.round(),
                  dailyCapMin: config.dailyCapMin,
                );
          },
        ),
        _sliderRow(
          v,
          '하루 사용 한도',
          formatHm(config.dailyCapMin * 60),
          config.dailyCapMin.toDouble(),
          0,
          24 * 60,
          (double x) {
            ref
                .read(gameRewardConfigProvider.notifier)
                .setRules(
                  dailyRewardMin: config.dailyRewardMin,
                  weeklyBonusMin: config.weeklyBonusMin,
                  maxBankMin: config.maxBankMin,
                  dailyCapMin: x.round(),
                );
          },
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            OutlinedButton(
              onPressed: _refreshWallet,
              child: const Text('보유량 새로고침'),
            ),
            const SizedBox(width: 8),
            if (w != null)
              Expanded(
                child: Text(
                  '현재 보유 ${formatHm(w.bankSec)} · 오늘 사용 ${formatHm(w.usedTodaySec)}'
                  '${w.todayGoalMet ? '' : ' · 오늘 목표 미달성 — 게임 잠김'}',
                  style: TextStyle(fontSize: 11, color: v.inkSoft),
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            OutlinedButton.icon(
              icon: const Icon(Icons.pause_circle_outline, size: 16),
              label: const Text('게임 프리셋 전체 일시중지'),
              onPressed: _pausingPreset
                  ? null
                  : () async {
                      setState(() => _pausingPreset = true);
                      await SixVpnBridgeService.instance.gamePresetPause();
                      if (mounted) setState(() => _pausingPreset = false);
                    },
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.play_circle_outline, size: 16),
              label: const Text('재개'),
              onPressed: _pausingPreset
                  ? null
                  : () async {
                      setState(() => _pausingPreset = true);
                      await SixVpnBridgeService.instance.gamePresetResume();
                      if (mounted) setState(() => _pausingPreset = false);
                    },
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            '"전체 일시중지"는 6VPN에서 이름에 "게임"이 들어간 차단 스케줄 전체를 한 번에 풀어줍니다 '
            '(이용권 잔액과 무관한 수동 스위치).',
            style: TextStyle(fontSize: 11, color: v.inkSoft),
          ),
        ),
      ],
    );
  }

  Widget _sliderRow(
    VintageColors v,
    String label,
    String valueLabel,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged,
  ) {
    return Row(
      children: <Widget>[
        SizedBox(
          width: 100,
          child: Text(label, style: TextStyle(color: v.ink)),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            activeColor: v.brass,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 50,
          child: Text(
            valueLabel,
            style: TextStyle(color: v.inkSoft, fontSize: 12),
          ),
        ),
      ],
    );
  }
}

class _DailyGoalEditor extends ConsumerStatefulWidget {
  const _DailyGoalEditor();

  @override
  ConsumerState<_DailyGoalEditor> createState() => _DailyGoalEditorState();
}

class _DailyGoalEditorState extends ConsumerState<_DailyGoalEditor> {
  final TextEditingController _tagController = TextEditingController();
  bool _seeded = false;

  @override
  void dispose() {
    _tagController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final DailyGoal goal = ref.watch(dailyGoalProvider);
    if (!_seeded) {
      _tagController.text = goal.tag ?? '';
      _seeded = true;
    }
    final int targetMin = goal.targetMin == 0 ? 60 : goal.targetMin;
    // Sensible default weekly target when only a daily one has been set so
    // far: daily x 5 (a work-week pace), clamped to the slider's range.
    final int weeklyTargetMin = goal.weeklyTargetMin == 0
        ? (targetMin * 5).clamp(30, 7 * 24 * 60)
        : goal.weeklyTargetMin;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _tagController,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '목표 태그',
                  hintText: '예: 3D 작업',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _sliderRow(
          v,
          '하루 목표',
          formatHm(targetMin * 60),
          targetMin.toDouble(),
          15,
          16 * 60,
          (double x) {
            ref
                .read(dailyGoalProvider.notifier)
                .setGoal(
                  tag: _tagController.text,
                  targetMin: x.round(),
                  weeklyTargetMin: weeklyTargetMin,
                );
          },
        ),
        _sliderRow(
          v,
          '주간 목표',
          formatHm(weeklyTargetMin * 60),
          weeklyTargetMin.toDouble(),
          30,
          7 * 24 * 60,
          (double x) {
            ref
                .read(dailyGoalProvider.notifier)
                .setGoal(
                  tag: _tagController.text,
                  targetMin: targetMin,
                  weeklyTargetMin: x.round(),
                );
          },
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: v.brass),
              onPressed: () {
                final String tag = _tagController.text.trim();
                if (tag.isEmpty) return;
                ref
                    .read(dailyGoalProvider.notifier)
                    .setGoal(
                      tag: tag,
                      targetMin: targetMin,
                      weeklyTargetMin: weeklyTargetMin,
                    );
              },
              child: const Text('목표 설정'),
            ),
            if (goal.isSet) ...<Widget>[
              const SizedBox(width: 8),
              TextButton(
                onPressed: () {
                  ref.read(dailyGoalProvider.notifier).clearGoal();
                  setState(() => _tagController.clear());
                },
                child: const Text('목표 해제'),
              ),
            ],
          ],
        ),
        if (goal.isSet)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '현재 목표: "${goal.tag}" 태그로 하루 ${formatHm(goal.targetMin * 60)} + 주간 ${formatHm(goal.weeklyTargetMin * 60)}',
              style: TextStyle(fontSize: 11, color: v.inkSoft),
            ),
          ),
      ],
    );
  }

  Widget _sliderRow(
    VintageColors v,
    String label,
    String valueLabel,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged,
  ) {
    return Row(
      children: <Widget>[
        SizedBox(
          width: 80,
          child: Text(label, style: TextStyle(color: v.ink)),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            activeColor: v.brass,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 50,
          child: Text(
            valueLabel,
            style: TextStyle(color: v.inkSoft, fontSize: 12),
          ),
        ),
      ],
    );
  }
}
