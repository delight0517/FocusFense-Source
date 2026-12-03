import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/app_settings_controller.dart';
import '../../services/i18n_service.dart';
import '../../services/session_repository.dart';
import '../../services/ui_usage_service.dart';
import '../../services/usage_tracker_engine.dart';
import '../../theme/vintage_theme.dart';
import '../../utils/time_format.dart';
import '../../widgets/adaptive_tier_wrapper.dart';
import '../../widgets/pie_chart.dart';

const int kTenThousandHoursSec = 10000 * 3600;

// Adaptive Usage-Based UI — 통계 블록들. 조작 대상이 없는 순수 표시 위젯이라
// "컨테이너를 실제로 탭했는가"를 방문 신호로 인정한다 (블루프린트 §부품 A).
// §1.5 개정 — 블록을 탭해서 보는 것은 탐색(section)이지 실사용(outcome)이
// 아니다(값을 바꾸는 게 아니라 보기만 함).
const AdaptiveScopeConfig _kStatsBlocksConfig = AdaptiveScopeConfig(kind: UsageKind.section);
const ScopeSpec _kStatsBlocksScope = ScopeSpec('stats_blocks', _kStatsBlocksConfig);

/// 통계 tab: today/week/month/year totals + daily average + a hand-rolled
/// 7-bar weekly chart + per-tag breakdown. Plain SQL aggregates, no chart
/// package dependency.
class StatsTab extends ConsumerStatefulWidget {
  const StatsTab({super.key});

  @override
  ConsumerState<StatsTab> createState() => _StatsTabState();
}

class _StatsTabState extends ConsumerState<StatsTab> {
  final SessionRepository _repo = SessionRepository.instance;

  int _today = 0;
  int _week = 0;
  int _month = 0;
  int _year = 0;
  Map<DateTime, int> _weeklyDaily = <DateTime, int>{};
  Map<String, int> _tagTotals = <String, int>{};
  Map<String, int> _tagTotalsAllTime = <String, int>{};
  Map<String, DateTime?> _tagFirstSessionDate = <String, DateTime?>{};
  Map<String, Map<String, Object?>> _tagGoals = <String, Map<String, Object?>>{};
  int _allTime = 0;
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
    final DateTime weekStart = todayStart.subtract(Duration(days: now.weekday - 1));
    final DateTime monthStart = DateTime(now.year, now.month, 1);
    final DateTime yearStart = DateTime(now.year, 1, 1);

    final results = await Future.wait(<Future<Object?>>[
      _repo.totalFocusSecondsSince(todayStart),
      _repo.totalFocusSecondsSince(weekStart),
      _repo.totalFocusSecondsSince(monthStart),
      _repo.totalFocusSecondsSince(yearStart),
      _repo.dailyFocusSecondsForRange(weekStart, weekStart.add(const Duration(days: 7))),
      _repo.tagTotalsSince(monthStart),
      _repo.totalFocusSecondsAllTime(),
      _repo.tagTotalsSince(DateTime(1970)),
    ]);

    final Map<String, int> tagTotalsAllTime = results[7] as Map<String, int>;
    final List<MapEntry<String, DateTime?>> tagFirstDates = await Future.wait(
      tagTotalsAllTime.keys.map(
        (String tag) async => MapEntry<String, DateTime?>(tag, await _repo.firstFocusSessionDateForTag(tag)),
      ),
    );
    final List<MapEntry<String, Map<String, Object?>>> tagGoals = await Future.wait(
      tagTotalsAllTime.keys.map(
        (String tag) async => MapEntry<String, Map<String, Object?>>(tag, await _repo.getTagGoal(tag)),
      ),
    );

    if (!mounted) return;
    setState(() {
      _today = results[0] as int;
      _week = results[1] as int;
      _month = results[2] as int;
      _year = results[3] as int;
      _weeklyDaily = results[4] as Map<DateTime, int>;
      _tagTotals = results[5] as Map<String, int>;
      _allTime = results[6] as int;
      _tagTotalsAllTime = tagTotalsAllTime;
      _tagFirstSessionDate = <String, DateTime?>{for (final e in tagFirstDates) e.key: e.value};
      _tagGoals = <String, Map<String, Object?>>{for (final e in tagGoals) e.key: e.value};
      _loading = false;
    });
  }

  Future<void> _editGoal(String tag) async {
    final Map<String, Object?> current = _tagGoals[tag] ?? <String, Object?>{'targetHours': null, 'targetDate': null};
    final TextEditingController hoursController = TextEditingController(
      text: (current['targetHours'] as double?)?.toStringAsFixed(0) ?? '',
    );
    DateTime? targetDate = current['targetDate'] as DateTime?;

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) {
          final VintageColors v = context.vintage;
          return AlertDialog(
            backgroundColor: v.paper,
            title: Text(t('"$tag" 목표 설정', 'Set goal for "$tag"'), style: TextStyle(color: v.ink, fontSize: 16)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(t('비워두면 기본값인 1만 시간이 적용됩니다', 'Leave blank to use the default 10,000-hour goal'), style: TextStyle(fontSize: 11, color: v.inkSoft)),
                const SizedBox(height: 10),
                TextField(
                  controller: hoursController,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: t('목표 시간 (시간 단위)', 'Goal (in hours)'),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        targetDate == null
                            ? t('목표 달성일 미설정', 'No target date set')
                            : t(
                                '목표일: ${targetDate!.year}-${targetDate!.month.toString().padLeft(2, '0')}-${targetDate!.day.toString().padLeft(2, '0')}',
                                'Target date: ${targetDate!.year}-${targetDate!.month.toString().padLeft(2, '0')}-${targetDate!.day.toString().padLeft(2, '0')}',
                              ),
                        style: TextStyle(fontSize: 12, color: v.ink),
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        final DateTime? picked = await showDatePicker(
                          context: context,
                          initialDate: targetDate ?? DateTime.now().add(const Duration(days: 365)),
                          firstDate: DateTime.now(),
                          lastDate: DateTime(2100),
                        );
                        if (picked != null) setDialogState(() => targetDate = picked);
                      },
                      child: Text(t('날짜 선택', 'Pick date')),
                    ),
                    if (targetDate != null)
                      IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () => setDialogState(() => targetDate = null),
                      ),
                  ],
                ),
              ],
            ),
            actions: <Widget>[
              TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t('취소', 'Cancel'))),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: v.brass),
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(t('저장', 'Save')),
              ),
            ],
          );
        },
      ),
    );
    if (saved != true) return;
    final double? hours = double.tryParse(hoursController.text.trim());
    await _repo.setTagGoal(tag, targetHours: hours, targetDate: targetDate);
    await _load();
  }

  List<Color> _palette(VintageColors v) => <Color>[
        v.brass,
        v.focusGreen,
        v.breakRed,
        v.brass2,
        v.breakRed2,
        const Color(0xFF6E8FA8),
        const Color(0xFF8E6FA8),
        const Color(0xFFA8A06F),
      ];

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    if (_loading) return const Center(child: CircularProgressIndicator());

    final double weekAvg = _week / 7;

    final List<Color> palette = _palette(v);
    final List<MapEntry<String, int>> pieEntries = _tagTotalsAllTime.entries.toList();

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          AdaptiveTierList(
            scope: _kStatsBlocksScope.scope,
            config: _kStatsBlocksConfig,
            collapsedLabel: t('안 보는 통계', 'Hidden stats'),
            items: <AdaptiveItem>[
              AdaptiveItem(
                id: 'summary_cards',
                label: t('요약 카드', 'Summary cards'),
                builder: (BuildContext context, int step) => _statsBlock(
                  scopeId: 'summary_cards',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        children: <Widget>[
                          _statCard(v, t('오늘', 'Today'), _today),
                          _statCard(v, t('이번 주', 'This week'), _week),
                          _statCard(v, t('이번 달', 'This month'), _month),
                          _statCard(v, t('올해', 'This year'), _year),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(t('주간 하루 평균 · ${formatHm(weekAvg.round())}', 'Weekly daily average · ${formatHm(weekAvg.round())}'), style: TextStyle(color: v.inkSoft)),
                    ],
                  ),
                ),
              ),
              AdaptiveItem(
                id: 'tag_10000h',
                label: t('태그별 1만 시간의 법칙', '10,000-hour rule by tag'),
                builder: (BuildContext context, int step) => _statsBlock(
                  scopeId: 'tag_10000h',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(t('태그별 1만 시간의 법칙', '10,000-hour rule by tag'),
                          style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
                      const SizedBox(height: 4),
                      Text(t('단순 컴퓨터 이용 시간이 아니라, 태그를 지정한 세션만 그 태그의 숙련 시간으로 집계합니다',
                              'Not raw computer-usage time — only sessions tagged with that tag count toward its mastery time'),
                          style: TextStyle(color: v.inkSoft, fontSize: 11)),
                      const SizedBox(height: 12),
                      if (_tagTotalsAllTime.isEmpty)
                        Text(t('태그가 지정된 세션이 없습니다 — 집중 시작 시 태그를 골라보세요', 'No tagged sessions yet — pick a tag when you start a focus session'), style: TextStyle(color: v.inkSoft))
                      else
                        ..._tagTotalsAllTime.entries.map(
                          (MapEntry<String, int> e) => Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _tagGoalCard(v, e.key, e.value, _tagFirstSessionDate[e.key], _tagGoals[e.key]),
                          ),
                        ),
                      const SizedBox(height: 4),
                      Text(t('전체 누적 (모든 태그 포함, 참고용) · ${formatHm(_allTime)}', 'All-time total (all tags included, for reference) · ${formatHm(_allTime)}'), style: TextStyle(color: v.inkSoft, fontSize: 12)),
                    ],
                  ),
                ),
              ),
              AdaptiveItem(
                id: 'tag_pie',
                label: t('장르별 비율', 'Breakdown by genre'),
                builder: (BuildContext context, int step) => _statsBlock(
                  scopeId: 'tag_pie',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(t('장르별 비율 (전체)', 'Breakdown by genre (all time)'),
                          style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
                      const SizedBox(height: 12),
                      if (pieEntries.isEmpty)
                        Text(t('태그가 지정된 세션이 없습니다', 'No tagged sessions yet'), style: TextStyle(color: v.inkSoft))
                      else
                        _tagPieSection(v, palette, pieEntries),
                    ],
                  ),
                ),
              ),
              AdaptiveItem(
                id: 'week_bar',
                label: t('요일별', 'By day of week'),
                builder: (BuildContext context, int step) => _statsBlock(
                  scopeId: 'week_bar',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(t('요일별 (이번 주)', 'By day of week (this week)'),
                          style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
                      const SizedBox(height: 12),
                      _weekBarChart(v),
                    ],
                  ),
                ),
              ),
              AdaptiveItem(
                id: 'tag_monthly',
                label: t('태그별 누적 (이번 달)', 'Total by tag (this month)'),
                builder: (BuildContext context, int step) => _statsBlock(
                  scopeId: 'tag_monthly',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(t('태그별 누적 (이번 달)', 'Total by tag (this month)'),
                          style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
                      const SizedBox(height: 12),
                      if (_tagTotals.isEmpty)
                        Text(t('태그가 지정된 세션이 없습니다', 'No tagged sessions yet'), style: TextStyle(color: v.inkSoft))
                      else
                        ..._tagTotals.entries.map((MapEntry<String, int> e) => _tagBar(v, e.key, e.value)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 조작 대상이 없는 순수 표시 블록 — 블록 어디를 탭해도 "이 통계를 실제로
  /// 봤다"는 방문 신호로 기록한다.
  Widget _statsBlock({required String scopeId, required Widget child}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 28),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => ref.read(usageScopeProviderFamily(_kStatsBlocksScope).notifier).recordVisit(scopeId),
        child: child,
      ),
    );
  }

  /// Per-tag 10,000-hour card. Deliberately scoped to sessions tagged with
  /// [tag] only — the point of the 10,000-hour rule is mastery of one
  /// specific skill, so lumping every tag (or worse, raw computer-on time)
  /// into a single counter would make the goal meaningless. Pace/ETA are
  /// measured from [firstSessionDate], i.e. this tag's own start, not the
  /// account's overall first session.
  Widget _tagGoalCard(
    VintageColors v,
    String tag,
    int totalSec,
    DateTime? firstSessionDate,
    Map<String, Object?>? goal,
  ) {
    final double? customHours = goal?['targetHours'] as double?;
    final DateTime? targetDate = goal?['targetDate'] as DateTime?;
    final int goalSec = customHours != null ? (customHours * 3600).round() : kTenThousandHoursSec;

    final double totalHours = totalSec / 3600;
    final double goalProgress = (totalSec / goalSec).clamp(0.0, 1.0);
    final int daysSinceStart =
        firstSessionDate == null ? 0 : DateTime.now().difference(firstSessionDate).inDays + 1;
    final double allTimeAvg = daysSinceStart > 0 ? totalSec / daysSinceStart : 0;
    final int remainingToGoalSec = (goalSec - totalSec).clamp(0, goalSec);
    final int? daysToGoal = allTimeAvg > 0 ? (remainingToGoalSec / allTimeAvg).ceil() : null;

    final int? daysUntilTargetDate = targetDate?.difference(DateTime.now()).inDays.clamp(0, 1 << 30);
    final double? requiredDailyPaceSec =
        (targetDate != null && daysUntilTargetDate != null && daysUntilTargetDate > 0)
            ? remainingToGoalSec / daysUntilTargetDate
            : null;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: v.paper,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(tag,
                    style: TextStyle(fontFamily: context.vintageSerifFont, fontFamilyFallback: kSerifFallback, fontWeight: FontWeight.bold, color: v.brass2, fontSize: 15)),
              ),
              IconButton(
                icon: Icon(Icons.flag_outlined, size: 18, color: v.brass),
                tooltip: t('목표 설정', 'Set goal'),
                onPressed: () => _editGoal(tag),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: goalProgress.clamp(0.02, 1.0),
              minHeight: 10,
              backgroundColor: v.rule,
              valueColor: AlwaysStoppedAnimation<Color>(v.brass),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            t(
              '${totalHours.toStringAsFixed(1)}시간 / ${(goalSec / 3600).toStringAsFixed(0)}시간 목표 · ${(goalProgress * 100).toStringAsFixed(1)}%',
              '${totalHours.toStringAsFixed(1)}h / ${(goalSec / 3600).toStringAsFixed(0)}h goal · ${(goalProgress * 100).toStringAsFixed(1)}%',
            ),
            style: TextStyle(fontFamily: context.vintageMonoFont, color: v.ink, fontSize: 13),
          ),
          const SizedBox(height: 4),
          Text(
            daysSinceStart == 0
                ? t('기록이 아직 없습니다', 'No records yet')
                : t(
                    '하루 평균 ${formatHm(allTimeAvg.round())} · 지금 페이스라면 목표까지 약 ${daysToGoal ?? '-'}일',
                    'Daily average ${formatHm(allTimeAvg.round())} · at this pace, about ${daysToGoal ?? '-'} days to goal',
                  ),
            style: TextStyle(color: v.inkSoft, fontSize: 12),
          ),
          if (targetDate != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                requiredDailyPaceSec == null
                    ? t('목표일이 지났습니다', 'Target date has passed')
                    : t(
                        '목표일까지 $daysUntilTargetDate일 남음 · 하루 ${formatHm(requiredDailyPaceSec.round())}씩 필요',
                        '$daysUntilTargetDate days left until target · need ${formatHm(requiredDailyPaceSec.round())} per day',
                      ),
                style: TextStyle(color: v.brass2, fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tagPieSection(VintageColors v, List<Color> palette, List<MapEntry<String, int>> entries) {
    final List<double> values = entries.map((MapEntry<String, int> e) => e.value.toDouble()).toList();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        PieChart(values: values, colors: palette, size: 140),
        const SizedBox(width: 20),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: List<Widget>.generate(entries.length, (int i) {
              final MapEntry<String, int> e = entries[i];
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: palette[i % palette.length],
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text(e.key, style: TextStyle(color: v.ink, fontSize: 13))),
                    Text(formatHm(e.value), style: TextStyle(color: v.inkSoft, fontSize: 12)),
                  ],
                ),
              );
            }),
          ),
        ),
      ],
    );
  }

  Widget _statCard(VintageColors v, String label, int seconds) {
    return Container(
      width: 150,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: v.paper,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label, style: TextStyle(color: v.inkSoft, fontSize: 12)),
          const SizedBox(height: 6),
          Text(formatHm(seconds),
              style: TextStyle(fontFamily: context.vintageMonoFont, fontSize: 20, fontWeight: FontWeight.bold, color: v.ink)),
        ],
      ),
    );
  }

  Widget _weekBarChart(VintageColors v) {
    final DateTime now = DateTime.now();
    final DateTime weekStart = DateTime(now.year, now.month, now.day).subtract(Duration(days: now.weekday - 1));
    final List<String> labels = <String>[
      t('월', 'Mon'),
      t('화', 'Tue'),
      t('수', 'Wed'),
      t('목', 'Thu'),
      t('금', 'Fri'),
      t('토', 'Sat'),
      t('일', 'Sun'),
    ];
    final int maxSec = _weeklyDaily.values.isEmpty
        ? 1
        : _weeklyDaily.values.reduce((int a, int b) => a > b ? a : b).clamp(1, 1 << 30);

    return SizedBox(
      height: 140,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: List<Widget>.generate(7, (int i) {
          final DateTime day = weekStart.add(Duration(days: i));
          final int sec = _weeklyDaily[day] ?? 0;
          final double heightFrac = sec / maxSec;
          return Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  Text(sec > 0 ? formatHm(sec) : '', style: TextStyle(fontSize: 9, color: v.inkSoft)),
                  const SizedBox(height: 2),
                  Container(
                    height: 90 * heightFrac.clamp(0.02, 1.0),
                    decoration: BoxDecoration(
                      color: v.focusGreen,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(labels[i], style: TextStyle(fontSize: 11, color: v.ink)),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _tagBar(VintageColors v, String tag, int seconds) {
    final int maxSec = _tagTotals.values.reduce((int a, int b) => a > b ? a : b);
    final double frac = maxSec == 0 ? 0 : seconds / maxSec;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: Text(tag, style: TextStyle(color: v.ink))),
              Text(formatHm(seconds), style: TextStyle(color: v.inkSoft, fontSize: 12)),
            ],
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: frac.clamp(0.02, 1.0),
              minHeight: 8,
              backgroundColor: v.rule,
              valueColor: AlwaysStoppedAnimation<Color>(v.brass),
            ),
          ),
        ],
      ),
    );
  }
}
