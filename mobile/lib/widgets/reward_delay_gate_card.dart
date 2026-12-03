import 'dart:async';

import 'package:flutter/material.dart';

import '../services/block_sync_service.dart';
import '../services/detox_slowdown_sync_service.dart';
import '../services/reward_delay_gate_service.dart';
import '../theme/app_colors.dart';

/// Displays and configures Daily Reward Delay Goals:
/// Games, General YouTube, and Webtoons stay restricted until all enabled
/// daily prerequisite conditions are completed.
class RewardDelayGateCard extends StatefulWidget {
  const RewardDelayGateCard({super.key});

  @override
  State<RewardDelayGateCard> createState() => _RewardDelayGateCardState();
}

class _RewardDelayGateCardState extends State<RewardDelayGateCard> {
  RewardDelayGateStatus? _status;
  Timer? _refreshTimer;
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
    _refreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(_reload());
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _reload() async {
    final RewardDelayGateStatus st =
        await RewardDelayGateService.instance.status();
    if (!mounted) return;
    setState(() {
      _status = st;
    });
  }

  Future<void> _applyUpdate({
    bool? enabled,
    bool? blockGames,
    bool? blockGeneralYoutube,
    bool? blockWebtoons,
    List<RewardDelayCondition>? conditions,
    String? notice,
  }) async {
    final RewardDelayGateStatus? cur = _status;
    if (cur == null || _busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    final List<RewardDelayCondition> nextConds =
        conditions ?? cur.conditions.map((e) => e.condition).toList();
    final RewardDelayGateStatus next =
        await RewardDelayGateService.instance.saveConfig(
      enabled: enabled ?? cur.enabled,
      blockGames: blockGames ?? cur.blockGames,
      blockGeneralYoutube: blockGeneralYoutube ?? cur.blockGeneralYoutube,
      blockWebtoons: blockWebtoons ?? cur.blockWebtoons,
      conditions: nextConds,
    );
    BlockSyncService.instance.syncAppTargetsNow();
    unawaited(BlockSyncService.instance.applyNow());
    DetoxSlowdownSyncService.instance.scheduleSync();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = next;
      _notice = notice ?? '보상 딜레이 목표가 저장되어 즉시 적용되었습니다.';
    });
  }

  String _fmtMinutes(int seconds) {
    final int mins = seconds ~/ 60;
    if (mins >= 60) {
      final int h = mins ~/ 60;
      final int m = mins % 60;
      return '$h시간 $m분';
    }
    return '$mins분';
  }

  @override
  Widget build(BuildContext context) {
    final RewardDelayGateStatus? st = _status;
    if (st == null) {
      return const SizedBox.shrink();
    }

    final Color accent = st.gateActive
        ? const Color(0xFFD9534F)
        : (st.enabled ? const Color(0xFF4EA86A) : AppColors.muted);

    return Card(
      elevation: 0,
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: accent.withValues(alpha: 0.65), width: 1.4),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Text(
                  st.gateActive ? '⏳' : '🔓',
                  style: const TextStyle(fontSize: 20),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        '일일 보상 딜레이 목표 (Reward Delay Gate)',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                        ),
                      ),
                      Text(
                        st.gateActive
                            ? '선행 목표 달성 전까지 일반 유튜브·게임·웹툰 제한 중'
                            : (st.enabled
                                  ? '오늘의 선행 목표를 모두 달성해 보상이 해금되었습니다!'
                                  : '보상 딜레이 목표가 꺼져 있습니다'),
                        style: TextStyle(
                          fontSize: 12,
                          color: accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.lock_outline, size: 19),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                const FilterChip(
                  label: Text('게임 제한', style: TextStyle(fontSize: 12)),
                  selected: true,
                  onSelected: null,
                ),
                FilterChip(
                  label: const Text('일반 유튜브 제한', style: TextStyle(fontSize: 12)),
                  selected: st.blockGeneralYoutube,
                  onSelected: _busy
                      ? null
                      : (bool v) => _applyUpdate(blockGeneralYoutube: v),
                ),
                FilterChip(
                  label: const Text('웹툰 감상 제한', style: TextStyle(fontSize: 12)),
                  selected: st.blockWebtoons,
                  onSelected: _busy
                      ? null
                      : (bool v) => _applyUpdate(blockWebtoons: v),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: accent.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '📊 객관적 달성 기준: ${st.metCount}/${st.totalEnabledCount}개 완료 (종합 ${(st.overallProgress * 100).round()}%)',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: (st.unlockedToday && st.enabled
                                  ? const Color(0xFF4EA86A)
                                  : const Color(0xFFD4884E))
                              .withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          st.unlockedToday
                              ? '오늘 게임 이용 조건 충족'
                              : '필수 학습 조건 달성 전 게임 잠금',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: st.unlockedToday
                                ? const Color(0xFF4EA86A)
                                : const Color(0xFFD4884E),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: st.overallProgress,
                    minHeight: 8,
                    borderRadius: BorderRadius.circular(4),
                    backgroundColor: AppColors.hairline,
                    valueColor: AlwaysStoppedAnimation<Color>(accent),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '매일 00:00 초기화 · 표시된 공부 앱의 실제 사용 시간과, 공부 앱을 사용한 뒤 다시 돌아오는 사이의 YouTube 실제 재생 시간만 공부 시간에 포함됩니다. 검색어·영상 제목은 사용하지 않습니다. 필수 조건 3개 달성 시 기본 게임 이용 한도가 열립니다.',
                    style: TextStyle(fontSize: 11, color: AppColors.muted),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
            const SizedBox(height: 12),
            for (final RewardDelayConditionProgress item in st.conditions) ...<Widget>[
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: item.met
                        ? const Color(0xFF4EA86A).withValues(alpha: 0.5)
                        : AppColors.hairline,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Text(
                          item.met ? '✅' : '🎯',
                          style: const TextStyle(fontSize: 14),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '${item.condition.label} · ${_fmtMinutes(item.usedSeconds)} / ${item.condition.requiredMinutes}분 (${item.met ? '달성 완료' : '남은 ${item.remainingMinutes}분'})',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value: item.progress,
                      minHeight: 7,
                      borderRadius: BorderRadius.circular(4),
                      backgroundColor: AppColors.hairline,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        item.met
                            ? const Color(0xFF4EA86A)
                            : const Color(0xFFD4884E),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '대상: ${item.condition.targets.join(', ')}',
                      style: TextStyle(fontSize: 11, color: AppColors.muted),
                    ),
                  ],
                ),
              ),
            ],
            if (_notice != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _notice!,
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFFD4884E),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
