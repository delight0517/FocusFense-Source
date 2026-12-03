// Developer usage panel (블루프린트 §2) — the actual point of the whole
// Adaptive Usage-Based UI feature, per the user's own framing: reordering
// the end-user UI is a side effect, this panel — a bar-chart-style view of
// what's actually being used, a dead-feature list (delete candidates), a
// cooling-feature list (re-expose/improve candidates), raw numbers, and a
// reset button — is the primary deliverable.

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/i18n_service.dart';
import '../services/ui_usage_service.dart';
import '../services/usage_tracker_engine.dart';
import '../theme/vintage_theme.dart';

class UsageScopeDeclaration {
  const UsageScopeDeclaration({required this.scope, required this.label, required this.liveIds});
  final String scope;
  final String label;
  final List<String> liveIds;
}

class UsageDevPanel extends StatefulWidget {
  const UsageDevPanel({super.key, required this.scopes});
  final List<UsageScopeDeclaration> scopes;

  @override
  State<UsageDevPanel> createState() => _UsageDevPanelState();
}

class _UsageDevPanelState extends State<UsageDevPanel> {
  final Map<String, DevPanelStats> _statsByScope = <String, DevPanelStats>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    for (final UsageScopeDeclaration decl in widget.scopes) {
      final UsageTrackerEngine engine =
          await UiUsageService.instance.engineFor(decl.scope, const AdaptiveScopeConfig());
      _statsByScope[decl.scope] = engine.devPanelStats(decl.liveIds);
    }
    if (!mounted) return;
    setState(() => _loading = false);
  }

  Future<void> _reset(String scope) async {
    final UsageTrackerEngine engine =
        await UiUsageService.instance.engineFor(scope, const AdaptiveScopeConfig());
    engine.resetStats();
    if (!mounted) return;
    setState(() => _statsByScope.remove(scope));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (final UsageScopeDeclaration decl in widget.scopes)
          _scopeCard(v, decl, _statsByScope[decl.scope]),
      ],
    );
  }

  Widget _scopeCard(VintageColors v, UsageScopeDeclaration decl, DevPanelStats? stats) {
    if (stats == null || stats.rows.isEmpty) return const SizedBox.shrink();
    final double maxScore = stats.rows.map((DevPanelRow r) => r.score).fold(0.0, math.max);

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Container(
        padding: const EdgeInsets.all(12),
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
                  child: Text(decl.label, style: TextStyle(fontWeight: FontWeight.bold, color: v.ink, fontSize: 13)),
                ),
                TextButton.icon(
                  onPressed: () => _reset(decl.scope),
                  icon: const Icon(Icons.restart_alt, size: 14),
                  label: Text(t('통계 초기화', 'Reset stats'), style: const TextStyle(fontSize: 11)),
                ),
              ],
            ),
            // §1.5 개정 (2026-08-20) — 탐색(navigation) 클릭 총합과 실사용
            // (outcome) 총합을 절대 합치지 않고 별도 숫자로 보여준다.
            Text(
              t(
                '탐색 클릭 ${stats.navigationTotal}회 · 진짜 사용(outcome) ${stats.outcomeTotal}회',
                'Navigation clicks ${stats.navigationTotal} · Real usage (outcome) ${stats.outcomeTotal}',
              ),
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: v.brass2),
            ),
            const SizedBox(height: 6),
            // 부품 C 항목 1: 막대 차트 — 요소별 점수 내림차순, 한눈에 상위/하위.
            for (final DevPanelRow row in stats.rows) _barRow(v, row, maxScore),
            if (stats.deadRows.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              Text(t('죽은 기능 (삭제 후보) — ${stats.deadRows.length}개',
                  'Dead features (delete candidates) — ${stats.deadRows.length}'),
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: v.breakRed)),
              Text(stats.deadRows.map((DevPanelRow r) => r.id).join(', '),
                  style: TextStyle(fontSize: 11, color: v.inkSoft)),
            ],
            if (stats.coolingRows.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text(t('식은 기능 (재노출/개선 후보) — ${stats.coolingRows.length}개',
                  'Cooling features (re-expose/improve candidates) — ${stats.coolingRows.length}'),
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: v.brass2)),
              Text(stats.coolingRows.map((DevPanelRow r) => r.id).join(', '),
                  style: TextStyle(fontSize: 11, color: v.inkSoft)),
            ],
          ],
        ),
      ),
    );
  }

  // 부품 B 개정 (2026-08-18b) — 개발자 패널 요구사항 6번째 항목: 추세 라벨.
  String _trendEmoji(UsageTrend trend) {
    switch (trend) {
      case UsageTrend.rising:
        return '🔥';
      case UsageTrend.declining:
        return '📉';
      case UsageTrend.dormant:
        return '🌱';
      case UsageTrend.dead:
        return '💀';
      case UsageTrend.steady:
        return '⭐';
    }
  }

  Widget _barRow(VintageColors v, DevPanelRow row, double maxScore) {
    final double frac = maxScore <= 0 ? 0.0 : (row.score / maxScore).clamp(0.0, 1.0);
    final String lastAt = row.lastVisitedAt == null
        ? '-'
        : DateTime.fromMillisecondsSinceEpoch(row.lastVisitedAt!).toString().substring(0, 16);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: <Widget>[
          SizedBox(width: 18, child: Text(_trendEmoji(row.trend), style: const TextStyle(fontSize: 12))),
          SizedBox(width: 90, child: Text(row.id, style: TextStyle(fontSize: 11, color: v.ink))),
          Expanded(
            child: Stack(
              children: <Widget>[
                Container(height: 10, decoration: BoxDecoration(color: v.rule, borderRadius: BorderRadius.circular(4))),
                FractionallySizedBox(
                  widthFactor: frac,
                  child: Container(
                    height: 10,
                    decoration: BoxDecoration(
                      color: row.isDead ? v.breakRed.withValues(alpha: 0.5) : v.brass,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 190,
            child: Text(
              t(
                '[${row.kind.name}] count=${row.count} outcome=${row.outcomeCount} '
                'score=${row.score.toStringAsFixed(1)} 마지막=$lastAt',
                '[${row.kind.name}] count=${row.count} outcome=${row.outcomeCount} '
                'score=${row.score.toStringAsFixed(1)} last=$lastAt',
              ),
              style: TextStyle(fontSize: 10, color: v.inkSoft),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
