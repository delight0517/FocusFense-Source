import 'dart:async';

import 'package:flutter/material.dart';

import '../services/rolling_reward_mode_service.dart';
import '../theme/app_colors.dart';

/// Visualizes and configures Weekly Study-Linked Rolling Reward Mode inside FocusFence.
class RollingRewardModeCard extends StatefulWidget {
  const RollingRewardModeCard({super.key});

  @override
  State<RollingRewardModeCard> createState() => _RollingRewardModeCardState();
}

class _RollingRewardModeCardState extends State<RollingRewardModeCard> {
  RollingRewardStatus? _status;
  bool _enabled = true;
  final TextEditingController _weeklyMaxCtrl =
      TextEditingController(text: '140');
  final TextEditingController _targetHoursCtrl =
      TextEditingController(text: '15');
  final TextEditingController _addAppCtrl = TextEditingController();
  List<String> _studyApps =
      List<String>.from(RollingRewardModeService.defaultStudyApps);
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  @override
  void dispose() {
    _weeklyMaxCtrl.dispose();
    _targetHoursCtrl.dispose();
    _addAppCtrl.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final RollingRewardStatus st =
        await RollingRewardModeService.instance.status();
    if (!mounted) return;
    setState(() {
      _status = st;
      _enabled = st.enabled;
      _weeklyMaxCtrl.text = '${st.weeklyMaxGameMinutes}';
      _targetHoursCtrl.text =
          st.weeklyTargetStudyHours.toStringAsFixed(st.weeklyTargetStudyHours % 1 == 0 ? 0 : 1);
      _studyApps = List<String>.from(st.studyApps);
    });
  }

  Future<void> _save({bool? overrideEnabled}) async {
    setState(() {
      _busy = true;
      _notice = null;
    });
    final int maxMin = int.tryParse(_weeklyMaxCtrl.text.trim()) ?? 140;
    final double targetHrs =
        double.tryParse(_targetHoursCtrl.text.trim()) ?? 15.0;
    final RollingRewardStatus st =
        await RollingRewardModeService.instance.saveConfig(
      enabled: overrideEnabled ?? _enabled,
      weeklyMaxGameMinutes: maxMin,
      weeklyTargetStudyHours: targetHrs,
      studyApps: _studyApps,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = st;
      _enabled = st.enabled;
      _studyApps = List<String>.from(st.studyApps);
      _notice = st.enabled
          ? '보상 모드 저장 완료! 공부 달성률 ${(st.studyProgress * 100).round()}% → 이번 주 ${st.earnedWeeklyGameMinutes}분 해금됨'
          : '보상 모드가 꺼졌습니다 (고정 주간 총량 ${st.weeklyMaxGameMinutes}분 적용)';
    });
  }

  String _fmtDuration(int seconds) {
    final int h = seconds ~/ 3600;
    final int m = (seconds % 3600) ~/ 60;
    if (h > 0) return '$h시간 $m분';
    return '$m분';
  }

  @override
  Widget build(BuildContext context) {
    final RollingRewardStatus? st = _status;
    final int pct = st == null ? 0 : (st.studyProgress * 100).round();
    final int usedMin = st == null ? 0 : (st.weeklyGameUsedSeconds ~/ 60);

    return Card(
      elevation: 0,
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: _enabled
              ? const Color(0xFFD4884E).withValues(alpha: 0.65)
              : AppColors.hairline,
          width: 1.4,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Text('🏆', style: TextStyle(fontSize: 20)),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '주간 공부 연동 보상 모드',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: AppColors.ink,
                            ),
                      ),
                      Text(
                        _enabled
                            ? '현재 사용 중 · 지정한 공부 앱 시간만큼 이번 주 게임 총량이 열립니다'
                            : '꺼짐 · 공부 시간과 무관하게 주간 최대 총량이 고정됩니다',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.muted,
                            ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: _enabled,
                  onChanged: _busy
                      ? null
                      : (bool val) {
                          setState(() => _enabled = val);
                          unawaited(_save(overrideEnabled: val));
                        },
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (st != null) ...<Widget>[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.surfaceAlt,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.hairline),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: <Widget>[
                        Text(
                          '이번 주 공부: ${_fmtDuration(st.weeklyStudySeconds)} / 목표 ${st.weeklyTargetStudyHours.toStringAsFixed(0)}시간 ($pct%)',
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          '해금: ${st.earnedWeeklyGameMinutes}분 / ${st.weeklyMaxGameMinutes}분',
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: const Color(0xFFD4884E),
                              ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: st.studyProgress,
                      minHeight: 8,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '🎮 이번 주 남은 보상 게임 시간: ${st.remainingWeeklyGameMinutes}분 (사용 $usedMin분 / 해금 ${st.earnedWeeklyGameMinutes}분)',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: AppColors.ink,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            Wrap(
              spacing: 12,
              runSpacing: 10,
              children: <Widget>[
                SizedBox(
                  width: 190,
                  child: TextField(
                    controller: _weeklyMaxCtrl,
                    enabled: !_busy,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: '주간 최대 게임 총량 (분)',
                      isDense: true,
                    ),
                  ),
                ),
                SizedBox(
                  width: 190,
                  child: TextField(
                    controller: _targetHoursCtrl,
                    enabled: !_busy,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      labelText: '주간 공부 목표 (시간)',
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              '공부로 인정되는 앱 (${_studyApps.length}개)',
              style: Theme.of(context).textTheme.labelMedium,
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final String app in _studyApps)
                  InputChip(
                    label: Text(app),
                    onDeleted: _busy
                        ? null
                        : () => setState(() => _studyApps.remove(app)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _addAppCtrl,
                    enabled: !_busy,
                    decoration: const InputDecoration(
                      hintText: '예: photoshop.exe, blender.exe, cursor.exe',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () {
                          final String v = _addAppCtrl.text.trim().toLowerCase();
                          if (v.isNotEmpty && !_studyApps.contains(v)) {
                            setState(() {
                              _studyApps.add(v);
                              _addAppCtrl.clear();
                            });
                          }
                        },
                  child: const Text('공부 앱 추가'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _busy ? null : () => _save(),
                  child: const Text('저장'),
                ),
              ],
            ),
            if (_notice != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _notice!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: const Color(0xFFD4884E),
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
