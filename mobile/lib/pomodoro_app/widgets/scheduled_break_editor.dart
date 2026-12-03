import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/no_lock_slot.dart';
import '../models/scheduled_break_rule.dart';
import '../services/app_settings_controller.dart';
import '../services/i18n_service.dart';
import '../services/no_lock_schedule_service.dart';
import '../services/scheduled_break_service.dart';
import '../services/six_vpn_bridge_service.dart';
import '../theme/vintage_theme.dart';
import '../utils/schedule_conflict.dart';

const List<String> _kDayShort = <String>['월', '화', '수', '목', '금', '토', '일'];

/// "정기 쉬는 시간" editor — e.g. "1시부터 10분씩, 3시간마다 반복". Independent of
/// the normal focus/break Pomodoro cycle: at the scheduled time, a break
/// starts automatically (interrupting an in-progress focus session if
/// needed) — see [ScheduledBreakWatcher].
class ScheduledBreakEditor extends ConsumerWidget {
  const ScheduledBreakEditor({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    final List<ScheduledBreakRule> rules = ref.watch(scheduledBreakRulesProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (rules.isEmpty)
          Text(t('등록된 정기 쉬는 시간이 없습니다', 'No recurring breaks set up yet'), style: TextStyle(fontSize: 12, color: v.inkSoft))
        else
          ...rules.map((ScheduledBreakRule r) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: v.bg2,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                if (r.strictLock) Icon(Icons.lock, size: 13, color: v.breakRed),
                                if (r.strictLock) const SizedBox(width: 4),
                                if (r.silentBreak) Icon(Icons.notifications_off, size: 13, color: v.inkSoft),
                                if (r.silentBreak) const SizedBox(width: 4),
                                Flexible(child: Text(r.label ?? _describe(r), style: TextStyle(color: v.ink, fontSize: 13))),
                              ],
                            ),
                            if (r.label != null)
                              Text(_describe(r), style: TextStyle(color: v.inkSoft, fontSize: 11)),
                            const SizedBox(height: 2),
                            Row(
                              children: <Widget>[
                                Text(
                                  r.days.toList().map((int d) => _kDayShort[d]).join(' '),
                                  style: TextStyle(color: v.inkSoft, fontSize: 11),
                                ),
                                if (r.source == 'sixvpn') ...<Widget>[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: v.bg2,
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: v.inkSoft.withValues(alpha: 0.4)),
                                    ),
                                    child: Text(t('6VPN에서 생성됨', 'Created from 6VPN'), style: TextStyle(color: v.inkSoft, fontSize: 10)),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: r.enabled,
                        onChanged: r.source == 'sixvpn'
                            ? null
                            : (bool val) => ref.read(scheduledBreakRulesProvider.notifier).setEnabled(r.id, val),
                      ),
                      if (r.source != 'sixvpn')
                        IconButton(
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => ref.read(scheduledBreakRulesProvider.notifier).removeRule(r.id),
                        ),
                    ],
                  ),
                ),
              )),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _openAddDialog(context, ref),
          icon: const Icon(Icons.add_alarm, size: 16),
          label: Text(t('정기 쉬는 시간 추가', 'Add recurring break')),
        ),
      ],
    );
  }

  String _describe(ScheduledBreakRule r) {
    String fmt(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    final String base = t(
      '${fmt(r.startMinute)}부터 ${r.durationMin}분간',
      '${r.durationMin} min from ${fmt(r.startMinute)}',
    );
    if (r.repeatEveryMin <= 0) return base;
    final double hours = r.repeatEveryMin / 60;
    final String hoursLabel = hours == hours.roundToDouble() ? hours.round().toString() : hours.toStringAsFixed(1);
    return t('$base · $hoursLabel시간마다 반복', '$base · every $hoursLabel h');
  }

  Future<void> _openAddDialog(BuildContext context, WidgetRef ref) async {
    final _ScheduledBreakDialogResult? result = await showDialog<_ScheduledBreakDialogResult>(
      context: context,
      builder: (BuildContext context) => const _ScheduledBreakDialog(),
    );
    if (result == null) return;

    // "이용 거부하기로 한 시간대(잠금 예외)에도 컴퓨터 사용 금지가 조용히 무시하고
    // 걸리면 안 된다" (사용자 2026-08-01 결정: 예외를 자동으로 따르진 않되, 겹치면
    // 반드시 저장 전에 경고+확인). 겹쳐도 저장은 막지 않음 — 컴퓨터 사용 금지가
    // 의도적으로 예외 없이 항상 이기도록 설계된 기능이라, 사용자가 그걸 알면서
    // 계속 진행하는 것도 유효한 선택.
    if (result.mode == _RuleMode.exempt) {
      // "시간대 잠금 예외로 만들기" — this is the SAME underlying feature as
      // NoLockSlot (see no_lock_schedule_editor.dart), just reachable from
      // this dialog too so "학원/공부 스케줄" can be set up as either a lock
      // OR an exemption from one place (2026-08-05 user request: "스케줄의
      // 성격을 바꿀 수 있게 해줘"). No conflict check needed here — an
      // exemption can never itself force a lock, so there's nothing for it
      // to silently override.
      await ref.read(noLockScheduleProvider.notifier).addBulk(
            days: result.days.toList(),
            startMinute: result.startMinute,
            endMinute: (result.startMinute + result.durationMin).clamp(0, 1440),
          );
      return;
    }

    if (result.mode == _RuleMode.block) {
      final List<NoLockSlot> noLockSlots = ref.read(noLockScheduleProvider);
      final ScheduledBreakRule candidate = ScheduledBreakRule(
        id: 'candidate',
        days: result.days,
        startMinute: result.startMinute,
        durationMin: result.durationMin,
        repeatEveryMin: result.repeatEveryMin,
        strictLock: true,
      );
      final List<ScheduleConflict> conflicts = findConflicts(rule: candidate, noLockSlots: noLockSlots);
      if (conflicts.isNotEmpty && context.mounted) {
        final bool? proceed = await _confirmConflict(
          context,
          title: t('시간대 잠금 예외와 겹칩니다', 'Overlaps a lock exemption'),
          message: t(
            '지금 만들려는 "컴퓨터 사용 금지 시간"이 이미 등록된 "시간대 잠금 예외"'
                '(${conflicts.length}건)와 겹칩니다.\n\n'
                '컴퓨터 사용 금지는 예외보다 항상 우선 적용됩니다 — 즉 이 시간대엔 예외를 걸어놔도 '
                '실제로는 잠깁니다. 그래도 계속하시겠습니까?',
            'The "no-computer-use time" you\'re about to create overlaps ${conflicts.length} '
                'existing "lock exemption" slot(s).\n\n'
                'A no-use lock always takes priority over an exemption — meaning this time range '
                'will still be locked even with an exemption in place. Continue anyway?',
          ),
        );
        if (proceed != true) return;
      }
    }

    final bool isBlock = result.mode == _RuleMode.block;
    await ref.read(scheduledBreakRulesProvider.notifier).addRule(
          days: result.days,
          startMinute: result.startMinute,
          durationMin: result.durationMin,
          repeatEveryMin: result.repeatEveryMin,
          label: isBlock ? t('컴퓨터 사용 금지 시간', 'No-computer-use time') : null,
          strictLock: isBlock,
          silentBreak: result.silentBreak,
          syncToSixVpn: isBlock,
        );
  }

  Future<bool?> _confirmConflict(BuildContext context, {required String title, required String message}) {
    return showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Row(
          children: <Widget>[
            const Icon(Icons.warning_amber_rounded, color: Colors.orange),
            const SizedBox(width: 8),
            Expanded(child: Text(title)),
          ],
        ),
        content: Text(message, style: const TextStyle(height: 1.4)),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t('취소', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(t('알고 있음 · 계속', 'Understood · Continue'))),
        ],
      ),
    );
  }
}

/// The customizable "성격" of a schedule (2026-08-05 user request) — one
/// dialog now covers all three instead of block-mode being a single
/// checkbox and exemptions living only in a separate editor.
enum _RuleMode {
  /// Normal recurring break — today's existing default behavior.
  normal,
  /// "컴퓨터 사용 금지 시간" — forces a real strict lock (unless [silentBreak]).
  block,
  /// "시간대 잠금 예외" — the opposite: guarantees NO lock during this window,
  /// overriding nothing itself (see the conflict-warning dialog for how this
  /// interacts with an existing `block` rule).
  exempt,
}

class _ScheduledBreakDialogResult {
  const _ScheduledBreakDialogResult({
    required this.days,
    required this.startMinute,
    required this.durationMin,
    required this.repeatEveryMin,
    required this.mode,
    required this.silentBreak,
  });
  final Set<int> days;
  final int startMinute;
  final int durationMin;
  final int repeatEveryMin;
  final _RuleMode mode;
  /// "빨간 잠금 화면 없이 조용히" — only meaningful for [_RuleMode.normal]/
  /// [_RuleMode.block] (an `exempt` rule already never shows any lock
  /// screen, so the toggle is hidden for that mode).
  final bool silentBreak;
}

class _ScheduledBreakDialog extends StatefulWidget {
  const _ScheduledBreakDialog();

  @override
  State<_ScheduledBreakDialog> createState() => _ScheduledBreakDialogState();
}

class _ScheduledBreakDialogState extends State<_ScheduledBreakDialog> {
  final Set<int> _days = <int>{0, 1, 2, 3, 4, 5, 6};
  TimeOfDay _start = const TimeOfDay(hour: 13, minute: 0);
  final TextEditingController _durationController = TextEditingController(text: '10');
  final TextEditingController _repeatHoursController = TextEditingController(text: '3');
  bool _repeatEnabled = true;
  _RuleMode _mode = _RuleMode.normal;
  bool _silentBreak = false;

  @override
  void dispose() {
    _durationController.dispose();
    _repeatHoursController.dispose();
    super.dispose();
  }

  Future<void> _pickStart() async {
    final TimeOfDay? t = await showTimePicker(
      context: context,
      initialTime: _start,
      builder: (BuildContext ctx, Widget? child) =>
          MediaQuery(data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true), child: child ?? const SizedBox.shrink()),
    );
    if (t != null) setState(() => _start = t);
  }

  String _fmt(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final bool sixVpnConnected = SixVpnBridgeService.instance.isConnected;
    final int? durationMin = int.tryParse(_durationController.text.trim());
    final double? repeatHours = double.tryParse(_repeatHoursController.text.trim());
    final bool valid = _days.isNotEmpty &&
        durationMin != null &&
        durationMin > 0 &&
        durationMin < 1440 &&
        (!_repeatEnabled || (repeatHours != null && repeatHours > 0));

    return AlertDialog(
      title: const Text('스케줄 추가'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '예: 1시부터 10분 쉬고, 3시간마다 반복 → 시작 01:00, 쉬는 시간 10분, 반복 3시간',
              style: TextStyle(height: 1.35, fontSize: 12),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _pickStart,
              icon: const Icon(Icons.schedule),
              label: Text('시작 시각 ${_fmt(_start)}'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _durationController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: _mode == _RuleMode.exempt ? '예외 시간 길이 (분)' : '쉬는 시간 (분)',
                isDense: true,
                border: const OutlineInputBorder(),
              ),
            ),
            if (_mode != _RuleMode.exempt) ...<Widget>[
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('하루 동안 반복'),
                subtitle: const Text('끄면 하루에 한 번, 시작 시각에만 발생합니다'),
                value: _repeatEnabled,
                onChanged: (bool v) => setState(() => _repeatEnabled = v),
              ),
              if (_repeatEnabled)
                TextField(
                  controller: _repeatHoursController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(
                    labelText: '반복 간격 (시간)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
            ],
            const SizedBox(height: 12),
            const Text('이 스케줄의 성격', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            SegmentedButton<_RuleMode>(
              segments: const <ButtonSegment<_RuleMode>>[
                ButtonSegment<_RuleMode>(value: _RuleMode.normal, label: Text('일반 쉬는 시간')),
                ButtonSegment<_RuleMode>(value: _RuleMode.block, label: Text('강제 잠금')),
                ButtonSegment<_RuleMode>(value: _RuleMode.exempt, label: Text('강제 잠금 해제')),
              ],
              selected: <_RuleMode>{_mode},
              onSelectionChanged: (Set<_RuleMode> s) => setState(() => _mode = s.first),
            ),
            const SizedBox(height: 6),
            Text(
              switch (_mode) {
                _RuleMode.normal => '정해진 시간에 평소처럼 쉬는 시간이 시작됩니다 (설정에 따라 잠길 수도, 안 잠길 수도 있음).',
                _RuleMode.block => sixVpnConnected
                    ? '이 시간엔 실제로 잠금(강제)이 걸리고, 6VPN에도 전송되어 함께 차단됩니다.'
                    : '이 시간엔 실제로 잠금(강제)이 걸립니다. 6VPN이 연결돼 있지 않아 6VPN 쪽 동시 차단은 되지 않습니다.',
                _RuleMode.exempt => '이 시간엔 어떤 이유로도 잠기지 않습니다 (학원/약속 등 절대 묶이면 안 되는 시간대용) — '
                    '단, 이미 등록된 "강제 잠금" 스케줄과 겹치면 강제 잠금이 항상 우선합니다.',
              },
              style: TextStyle(
                fontSize: 11,
                color: _mode == _RuleMode.block && !sixVpnConnected ? Colors.orange : null,
              ),
            ),
            if (_mode != _RuleMode.exempt) ...<Widget>[
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('빨간 잠금 화면 없이 조용히'),
                subtitle: const Text('전체화면 빨간 잠금 화면과 키보드 차단을 모두 끄고, 타이머만 조용히 진행됩니다'),
                value: _silentBreak,
                onChanged: (bool v) => setState(() => _silentBreak = v),
              ),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: List<Widget>.generate(7, (int d) {
                final bool on = _days.contains(d);
                return FilterChip(
                  label: Text(_kDayShort[d]),
                  selected: on,
                  onSelected: (bool v) {
                    setState(() {
                      if (v) {
                        _days.add(d);
                      } else {
                        _days.remove(d);
                      }
                    });
                  },
                );
              }),
            ),
            if (!valid)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  '요일을 하나 이상 고르고, 쉬는 시간/반복 간격을 올바르게 입력하세요.',
                  style: TextStyle(color: Colors.orange, fontSize: 12),
                ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('취소')),
        FilledButton(
          onPressed: valid
              ? () => Navigator.of(context).pop(_ScheduledBreakDialogResult(
                    days: _days,
                    startMinute: _start.hour * 60 + _start.minute,
                    durationMin: durationMin,
                    repeatEveryMin: _repeatEnabled ? (repeatHours! * 60).round() : 0,
                    mode: _mode,
                    silentBreak: _mode == _RuleMode.exempt ? false : _silentBreak,
                  ))
              : null,
          child: const Text('추가'),
        ),
      ],
    );
  }
}
