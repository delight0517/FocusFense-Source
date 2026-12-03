import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/session.dart';
import '../../services/app_settings_controller.dart';
import '../../services/app_tag_heuristics.dart';
import '../../services/app_usage_tracking_service.dart';
import '../../services/i18n_service.dart';
import '../../services/icon_extraction_service.dart';
import '../../services/session_repository.dart';
import '../../services/settings_service.dart';
import '../../services/ui_usage_service.dart';
import '../../services/usage_tracker_engine.dart';
import '../../theme/adaptive_emphasis.dart';
import '../../theme/vintage_theme.dart';
import '../../utils/time_format.dart';
import '../../widgets/adaptive_tier_wrapper.dart';

// Adaptive Usage-Based UI (23_app_Releaser/files/Adaptive_UI_Usage_Blueprint.md)
// — 이 탭의 유일한 "조작 가능한" 블록은 "오늘 많이 쓴 앱" 스트립(아이콘 탭 =
// 태그 지정 진입) 뿐이라 AdaptiveInlinePanel로 감싼다: 항상 로그 맨 위라는
// 위치는 고정하되(날짜별 세션 로그는 시간순이 핵심이라 재배치 대상이 아님),
// 안 쓰면 그 자리에서 접혀 줄어든다. 가상화된 ListView.builder(최대 300개
// 세션) 구조는 건드리지 않음 — 재배치 필요·성능 이유 둘 다 없음.
// §1.5 개정 — 스트립을 탭하는 것은 태그 지정 다이얼로그를 "여는" 행위일 뿐,
// 그 안에서 실제로 태그를 저장해야 진짜 변화(outcome)다. 다이얼로그 내부
// 저장 흐름은 아직 이 스코프로 계측되지 않으므로(§1.5 판정 기준: 애매하면
// 기본은 navigation) action(탐색)으로 남긴다.
const AdaptiveScopeConfig _kLogControlsConfig = AdaptiveScopeConfig(kind: UsageKind.action);
const ScopeSpec _kLogControlsScope = ScopeSpec('log_controls', _kLogControlsConfig);

/// 오늘/로그 tab: recent focus sessions, newest first, with tag chip
/// editing + autocomplete sourced from `tags` ordered by last_used_at.
class LogTab extends ConsumerStatefulWidget {
  const LogTab({super.key});

  @override
  ConsumerState<LogTab> createState() => _LogTabState();
}

class _LogTabState extends ConsumerState<LogTab> {
  final SessionRepository _repo = SessionRepository.instance;
  List<Session> _sessions = <Session>[];
  List<String> _allTags = <String>[];
  Map<String, int> _todayAppUsage = <String, int>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final DateTime now = DateTime.now();
    final DateTime todayStart = DateTime(now.year, now.month, now.day);
    final List<Session> sessions = await _repo.recentSessions(limit: 300);
    final List<String> tags = await _repo.allTags();
    final Map<String, int> rawTodayAppUsage = await _repo.appUsageTotalsSince(todayStart);
    final Set<String> ignored = parseAppTagsCsv(await SettingsService.instance.getString(SettingsService.kIgnoredAppsCsv))
        .map((String s) => s.toLowerCase())
        .toSet();
    // "explorer 같이 앱으로 카운팅하기 어려운 것들" (2026-08-04) — default system-
    // shell processes are always filtered, on top of whatever the user has
    // chosen to hide via the icon's "이 앱 숨기기" action (see _AppUsageIcon).
    final Map<String, int> todayAppUsage = <String, int>{
      for (final MapEntry<String, int> e in rawTodayAppUsage.entries)
        if (!kDefaultIgnoredSystemApps.contains(e.key.toLowerCase()) && !ignored.contains(e.key.toLowerCase()))
          e.key: e.value,
    };
    if (!mounted) return;
    setState(() {
      // Both focus AND break sessions — breaks were being recorded all
      // along but silently filtered out here, so anything going wrong
      // with a break (skipped early, work-through timing, lock-computer
      // mode, etc.) was invisible in-app; only in the raw app.log file.
      _sessions = sessions;
      _allTags = tags;
      _todayAppUsage = todayAppUsage;
      _loading = false;
    });
  }

  Map<String, List<Session>> _groupByDay() {
    final Map<String, List<Session>> out = <String, List<Session>>{};
    for (final Session s in _sessions) {
      final String key = '${s.startedAt.year}-${s.startedAt.month.toString().padLeft(2, '0')}-${s.startedAt.day.toString().padLeft(2, '0')}';
      out.putIfAbsent(key, () => <Session>[]).add(s);
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_sessions.isEmpty) {
      return Center(
        child: Text(t('아직 기록된 세션이 없습니다', 'No sessions recorded yet'), style: TextStyle(color: v.inkSoft)),
      );
    }
    final Map<String, List<Session>> grouped = _groupByDay();
    final List<String> days = grouped.keys.toList()..sort((a, b) => b.compareTo(a));

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: days.length + (_todayAppUsage.isEmpty ? 0 : 1),
        itemBuilder: (BuildContext context, int rawIndex) {
          if (_todayAppUsage.isNotEmpty && rawIndex == 0) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: AdaptiveInlinePanel(
                scope: _kLogControlsScope.scope,
                config: _kLogControlsConfig,
                items: <AdaptiveItem>[
                  AdaptiveItem(
                    id: 'today_app_usage',
                    builder: (BuildContext context, int step) => Opacity(
                      opacity: VintageEmphasis.fadedOpacity(step),
                      child: _TodayAppUsageStrip(
                        usage: _todayAppUsage,
                        onTagChanged: _load,
                        onVisit: () => ref
                            .read(usageScopeProviderFamily(_kLogControlsScope).notifier)
                            .recordVisit('today_app_usage'),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }
          final int i = _todayAppUsage.isEmpty ? rawIndex : rawIndex - 1;
          final String day = days[i];
          final List<Session> daySessions = grouped[day]!;
          return Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  day,
                  style: TextStyle(
                    fontFamily: context.vintageSerifFont,
                    fontFamilyFallback: kSerifFallback,
                    fontWeight: FontWeight.bold,
                    color: v.brass2,
                    fontSize: 15,
                  ),
                ),
                Divider(color: v.rule, height: 16),
                ...daySessions.map((Session s) => _LogRow(
                      session: s,
                      allTags: _allTags,
                      onTagsChanged: _load,
                    )),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LogRow extends ConsumerStatefulWidget {
  const _LogRow({required this.session, required this.allTags, required this.onTagsChanged});

  final Session session;
  final List<String> allTags;
  final VoidCallback onTagsChanged;

  @override
  ConsumerState<_LogRow> createState() => _LogRowState();
}

class _LogRowState extends ConsumerState<_LogRow> {
  final TextEditingController _tagController = TextEditingController();
  final SessionRepository _repo = SessionRepository.instance;
  bool _editing = false;

  @override
  void dispose() {
    _tagController.dispose();
    super.dispose();
  }

  Future<void> _addTag(String name) async {
    if (name.trim().isEmpty) return;
    await _repo.addWeightedTagsToSession(widget.session.id, <String, double>{name.trim(): 100.0});
    _tagController.clear();
    widget.onTagsChanged();
  }

  Future<void> _removeTag(String name) async {
    await _repo.removeTagFromSession(widget.session.id, name);
    widget.onTagsChanged();
  }

  String _statusLabel(SessionStatus s) {
    switch (s) {
      case SessionStatus.completed:
        return t('완료', 'Completed');
      case SessionStatus.interrupted:
        return t('중단', 'Interrupted');
      case SessionStatus.inProgress:
        return t('진행 중', 'In progress');
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    final Session s = widget.session;
    final String time =
        '${s.startedAt.hour.toString().padLeft(2, '0')}:${s.startedAt.minute.toString().padLeft(2, '0')}';

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: v.paper,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: (s.type == SessionType.focus ? v.focusGreen : v.breakRed).withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  s.type == SessionType.focus ? t('집중', 'Focus') : t('휴식', 'Break'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: s.type == SessionType.focus ? v.focusGreen : v.breakRed,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(time, style: TextStyle(fontFamily: context.vintageMonoFont, color: v.ink, fontWeight: FontWeight.bold)),
              const SizedBox(width: 12),
              Text(formatHm(s.actualDurationSec), style: TextStyle(color: v.inkSoft)),
              const SizedBox(width: 12),
              Text(
                s.wasSkipped ? t('건너뜀', 'Skipped') : _statusLabel(s.status),
                style: TextStyle(color: s.status == SessionStatus.completed ? v.focusGreen : v.breakRed, fontSize: 12),
              ),
              const Spacer(),
              IconButton(
                icon: Icon(Icons.local_offer_outlined, size: 18, color: v.brass),
                tooltip: t('태그 추가', 'Add tag'),
                onPressed: () => setState(() => _editing = !_editing),
              ),
            ],
          ),
          if (s.sixVpnDistractionSec != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                t(
                  '${formatHm(s.actualDurationSec)} 집중 · 6VPN 감지 사용 ${formatHm(s.sixVpnDistractionSec!)}',
                  '${formatHm(s.actualDurationSec)} focus · 6VPN detected usage ${formatHm(s.sixVpnDistractionSec!)}',
                ),
                style: TextStyle(fontSize: 11, color: v.inkSoft, fontStyle: FontStyle.italic),
              ),
            ),
          if (s.tags.isNotEmpty || _editing)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  ...s.tags.map((String t) {
                    final double? w = s.tagWeights[t];
                    final String label = (w != null && s.tags.length > 1) ? '$t ${w.round()}%' : t;
                    return Chip(
                        label: Text(label, style: const TextStyle(fontSize: 12)),
                        backgroundColor: v.bg2,
                        deleteIcon: _editing ? const Icon(Icons.close, size: 14) : null,
                        onDeleted: _editing ? () => _removeTag(t) : null,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      );
                  }),
                ],
              ),
            ),
          if (_editing)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Autocomplete<String>(
                optionsBuilder: (TextEditingValue tv) {
                  if (tv.text.isEmpty) return const Iterable<String>.empty();
                  return widget.allTags.where(
                      (String t) => t.toLowerCase().contains(tv.text.toLowerCase()) && !s.tags.contains(t));
                },
                onSelected: _addTag,
                fieldViewBuilder: (BuildContext context, TextEditingController controller, FocusNode focusNode, VoidCallback onSubmit) {
                  return TextField(
                    controller: controller,
                    focusNode: focusNode,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: t('태그 입력 후 Enter', 'Type a tag, then Enter'),
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (String v) {
                      _addTag(v);
                      controller.clear();
                    },
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// "오늘 로그에서 주로 사용한 앱" strip — each icon is the app 6VPN reported the
/// foreground window belonged to during a 3-minute sample today. Tapping
/// one opens the same app -> tag mapping used by 설정's "앱 자동 태그" section,
/// so "이 앱은 이 태그로 해달라" can be done straight from what you actually
/// see you used, not just from a settings list of exe names.
class _TodayAppUsageStrip extends StatelessWidget {
  const _TodayAppUsageStrip({required this.usage, required this.onTagChanged, required this.onVisit});

  final Map<String, int> usage;
  final VoidCallback onTagChanged;
  final VoidCallback onVisit;

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final List<MapEntry<String, int>> sorted = usage.entries.toList()
      ..sort((MapEntry<String, int> a, MapEntry<String, int> b) => b.value.compareTo(a.value));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(t('오늘 많이 쓴 앱', 'Most-used apps today'),
            style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
        const SizedBox(height: 4),
        Text(t('아이콘을 누르면 그 앱을 어떤 태그로 자동 분류할지 정할 수 있어요', 'Tap an icon to choose which tag that app is auto-classified under'), style: TextStyle(fontSize: 11, color: v.inkSoft)),
        const SizedBox(height: 10),
        SizedBox(
          height: 84,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: sorted.length,
            separatorBuilder: (BuildContext _, int _) => const SizedBox(width: 12),
            itemBuilder: (BuildContext context, int i) {
              final String appExe = sorted[i].key;
              final int seconds = sorted[i].value;
              return _AppUsageIcon(appExe: appExe, seconds: seconds, onTagChanged: onTagChanged, onVisit: onVisit);
            },
          ),
        ),
      ],
    );
  }
}

class _AppUsageIcon extends StatefulWidget {
  const _AppUsageIcon({required this.appExe, required this.seconds, required this.onTagChanged, required this.onVisit});

  final String appExe;
  final int seconds;
  final VoidCallback onTagChanged;
  final VoidCallback onVisit;

  @override
  State<_AppUsageIcon> createState() => _AppUsageIconState();
}

class _AppUsageIconState extends State<_AppUsageIcon> {
  String? _iconPath;

  @override
  void initState() {
    super.initState();
    _loadIcon();
  }

  Future<void> _loadIcon() async {
    // Falls back to the persisted DB copy when this app wasn't sampled in
    // THIS run yet (see AppUsageTrackingService.pathForExeAsync's doc —
    // 2026-08-04, "대부분의 앱이 안 보여").
    final String? exePath = await AppUsageTrackingService.instance.pathForExeAsync(widget.appExe);
    if (exePath == null) return;
    final String? png = await IconExtractionService.instance.iconPngPathFor(exePath);
    if (mounted && png != null) setState(() => _iconPath = png);
  }

  /// "이거 목록에서 없애게 해줄 수 있을까" (2026-08-04) — adds this app to the
  /// user's own ignore list (on top of the always-filtered
  /// kDefaultIgnoredSystemApps) and refreshes the parent list immediately.
  Future<void> _hideFromList() async {
    final String raw = await SettingsService.instance.getString(SettingsService.kIgnoredAppsCsv) ?? '';
    final Set<String> ignored = parseAppTagsCsv(raw).toSet()..add(widget.appExe);
    await SettingsService.instance.setString(SettingsService.kIgnoredAppsCsv, joinAppTagsCsv(ignored.toList()));
    widget.onTagChanged();
  }

  /// "이미 있던 태그는 타이핑이 아니라 탭해서" + "한 앱에 여러 태그" (2026-08-04) —
  /// settings_tab.dart의 `_editAppTagRuleTag`와 같은 칩 선택 패턴.
  Future<void> _openTagPicker() async {
    final Map<String, Object?>? rule = await SessionRepository.instance.getAppTagRule(widget.appExe);
    final Set<String> selected = parseAppTagsCsv(rule?['tag'] as String?).toSet();
    final bool enabled = rule == null || (rule['enabled'] as int) == 1;
    final List<String> allTags = await SessionRepository.instance.allTags();
    final TextEditingController newTagController = TextEditingController();
    if (!mounted) return;
    final VintageColors v = context.vintage;
    final Set<String>? result = await showDialog<Set<String>>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) => AlertDialog(
          title: Text(widget.appExe),
          content: SizedBox(
            width: 320,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(t('탭해서 태그 선택 (여러 개 가능)', 'Tap to select tags (multiple allowed)'), style: TextStyle(fontSize: 12, color: v.inkSoft)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    ...allTags.map((String t) => FilterChip(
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
                        )),
                    SizedBox(
                      width: 140,
                      child: TextField(
                        controller: newTagController,
                        style: TextStyle(fontSize: 12, color: v.ink),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: t('+ 새 태그', '+ New tag'),
                          border: const OutlineInputBorder(),
                        ),
                        onSubmitted: (String text) {
                          final String trimmed = text.trim();
                          if (trimmed.isEmpty) return;
                          setDialogState(() {
                            selected.add(trimmed);
                            if (!allTags.contains(trimmed)) allTags.add(trimmed);
                          });
                          newTagController.clear();
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () async {
                Navigator.of(context).pop();
                await _hideFromList();
              },
              child: Text(t('이 앱 숨기기', 'Hide this app'), style: TextStyle(color: v.breakRed)),
            ),
            TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('취소', 'Cancel'))),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(selected),
              child: Text(t('저장', 'Save')),
            ),
          ],
        ),
      ),
    );
    newTagController.dispose();
    if (result == null) return;
    await SessionRepository.instance.setAppTagRule(
      appExe: widget.appExe,
      tag: result.isEmpty ? null : joinAppTagsCsv(result.toList()),
      enabled: enabled,
    );
    widget.onTagChanged();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final String? iconPath = _iconPath;
    return InkWell(
      onTap: () {
        widget.onVisit();
        _openTagPicker();
      },
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 64,
        child: Column(
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: v.bg2,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: v.rule),
              ),
              clipBehavior: Clip.antiAlias,
              child: iconPath != null
                  ? Image.file(File(iconPath), fit: BoxFit.contain)
                  : Icon(Icons.apps, size: 20, color: v.inkSoft),
            ),
            const SizedBox(height: 4),
            Text(formatHm(widget.seconds), style: TextStyle(fontSize: 10, color: v.inkSoft)),
          ],
        ),
      ),
    );
  }
}
