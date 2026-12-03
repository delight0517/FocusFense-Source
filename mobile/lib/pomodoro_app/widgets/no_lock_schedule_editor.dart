import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/no_lock_slot.dart';
import '../models/scheduled_break_rule.dart';
import '../services/app_settings_controller.dart';
import '../services/i18n_service.dart';
import '../services/no_lock_schedule_service.dart';
import '../services/scheduled_break_service.dart';
import '../theme/vintage_theme.dart';
import '../utils/schedule_conflict.dart';
import '../utils/time_quant.dart';

List<String> _dayShort() =>
    <String>[t('월', 'Mon'), t('화', 'Tue'), t('수', 'Wed'), t('목', 'Thu'), t('금', 'Fri'), t('토', 'Sat'), t('일', 'Sun')];

/// "잠금 예외 스케줄" editor — recurring weekly windows where a break never
/// triggers the OS lock. UI/interaction pattern ported from
/// 6VPN_Image_Blocker's schedule editor (`_BulkDaysSlotDialog` /
/// `_Slot`) per user request, adapted to this app's single-purpose
/// (lock-exclusion only, no domain/keyword/app targeting) schedule.
class NoLockScheduleEditor extends ConsumerWidget {
  const NoLockScheduleEditor({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    final List<NoLockSlot> slots = ref.watch(noLockScheduleProvider);
    final Map<int, List<NoLockSlot>> byDay = <int, List<NoLockSlot>>{};
    for (final NoLockSlot s in slots) {
      byDay.putIfAbsent(s.day, () => <NoLockSlot>[]).add(s);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (slots.isEmpty)
          Text(t('등록된 예외 시간이 없습니다 — 항상 잠금 스케줄을 따릅니다',
              'No exception windows set — the lock schedule always applies'),
              style: TextStyle(fontSize: 12, color: v.inkSoft))
        else
          ...List<int>.generate(7, (int d) => d)
              .where((int d) => byDay.containsKey(d))
              .map((int d) => Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 6,
                      runSpacing: 4,
                      children: <Widget>[
                        SizedBox(
                          width: 24,
                          child: Text(_dayShort()[d],
                              style: TextStyle(fontWeight: FontWeight.bold, color: v.brass2, fontSize: 13)),
                        ),
                        ...byDay[d]!.map((NoLockSlot s) => Chip(
                              label: Text(_fmtRange(s), style: const TextStyle(fontSize: 12)),
                              backgroundColor: v.bg2,
                              deleteIcon: const Icon(Icons.close, size: 14),
                              onDeleted: () => ref.read(noLockScheduleProvider.notifier).removeSlot(s.id),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            )),
                      ],
                    ),
                  )),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _openBulkDialog(context, ref),
          icon: const Icon(Icons.add, size: 16),
          label: Text(t('시간 + 요일 추가', 'Add time + days')),
        ),
      ],
    );
  }

  String _fmtRange(NoLockSlot s) {
    String fmt(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    return '${fmt(s.startMinute)}~${s.endMinute == 1440 ? '24:00' : fmt(s.endMinute)}';
  }

  Future<void> _openBulkDialog(BuildContext context, WidgetRef ref) async {
    final _BulkDaysSlotResult? result = await showDialog<_BulkDaysSlotResult>(
      context: context,
      builder: (BuildContext context) => const _BulkDaysSlotDialog(),
    );
    if (result == null) return;

    // 반대 방향 충돌 체크 — see scheduled_break_editor.dart's matching check
    // for the full rationale (사용자 2026-08-01 결정: 조용히 무시하지 말고 항상
    // 경고 후 확인).
    final List<ScheduledBreakRule> blockRules = ref.read(scheduledBreakRulesProvider);
    final List<ScheduledBreakRule> conflicting = <ScheduledBreakRule>[
      for (final int day in result.selectedDays)
        ...findConflictingBlockRules(
          candidate: NoLockSlot(id: 'candidate', day: day, startMinute: result.startMinute, endMinute: result.endMinute),
          rules: blockRules,
        ),
    ];
    if (conflicting.isNotEmpty && context.mounted) {
      final bool? proceed = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: Row(
            children: <Widget>[
              const Icon(Icons.warning_amber_rounded, color: Colors.orange),
              const SizedBox(width: 8),
              Expanded(child: Text(t('컴퓨터 사용 금지 시간과 겹칩니다', 'Overlaps a computer-off-limits time'))),
            ],
          ),
          content: Text(
            t(
              '지금 만들려는 "시간대 잠금 예외"가 이미 등록된 "컴퓨터 사용 금지 시간"'
              '(${conflicting.length}건)과 겹칩니다.\n\n'
              '컴퓨터 사용 금지는 예외보다 항상 우선 적용됩니다 — 즉 이 예외를 걸어도 그 시간엔 '
              '실제로 잠깁니다. 그래도 계속하시겠습니까?',
              'The "lock exception" you\'re about to create overlaps with '
              '${conflicting.length} existing "computer off-limits" time(s).\n\n'
              'Off-limits time always takes priority over exceptions — so the computer '
              'will still lock during that time. Continue anyway?',
            ),
            style: const TextStyle(height: 1.4),
          ),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t('취소', 'Cancel'))),
            FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(t('알고 있음 · 계속', 'Understood · Continue'))),
          ],
        ),
      );
      if (proceed != true) return;
    }

    await ref.read(noLockScheduleProvider.notifier).addBulk(
          days: result.selectedDays,
          startMinute: result.startMinute,
          endMinute: result.endMinute,
          replaceExisting: result.replaceExisting,
        );
  }
}

class _BulkDaysSlotResult {
  const _BulkDaysSlotResult({
    required this.selectedDays,
    required this.startMinute,
    required this.endMinute,
    this.replaceExisting = false,
  });
  final List<int> selectedDays;
  final int startMinute;
  final int endMinute;
  final bool replaceExisting;
}

class _BulkDaysSlotDialog extends StatefulWidget {
  const _BulkDaysSlotDialog();

  @override
  State<_BulkDaysSlotDialog> createState() => _BulkDaysSlotDialogState();
}

class _BulkDaysSlotDialogState extends State<_BulkDaysSlotDialog> {
  Set<int> _days = <int>{0, 1, 2, 3, 4, 5};
  TimeOfDay _start = const TimeOfDay(hour: 12, minute: 0);
  int _endHour = 13;
  int _endMinute = 0;
  bool _replaceExisting = false;

  Future<void> _pickStart() async {
    final TimeOfDay? t = await showTimePicker(
      context: context,
      initialTime: _start,
      builder: (BuildContext ctx, Widget? child) =>
          MediaQuery(data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true), child: child ?? const SizedBox.shrink()),
    );
    if (t != null) {
      final ({int hour, int minute}) s = snapTimeOfDayToStep(t.hour, t.minute);
      setState(() => _start = TimeOfDay(hour: s.hour, minute: s.minute));
    }
  }

  Future<void> _pickEnd() async {
    final TimeOfDay? t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _endHour == 24 ? 23 : _endHour, minute: _endMinute),
      builder: (BuildContext ctx, Widget? child) =>
          MediaQuery(data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true), child: child ?? const SizedBox.shrink()),
    );
    if (t != null) {
      setState(() {
        final ({int hour, int minute}) s = snapTimeOfDayToStep(t.hour, t.minute);
        if (s.hour >= 24 || s.hour * 60 + s.minute >= 1440) {
          _endHour = 24;
          _endMinute = 0;
        } else {
          _endHour = s.hour;
          _endMinute = s.minute;
        }
      });
    }
  }

  String _fmt(int h, int m) => '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final int startMin = _start.hour * 60 + _start.minute;
    final int endMin = _endHour * 60 + _endMinute;
    final bool overnight = endMin < startMin;
    final bool sameDay = endMin > startMin;
    final bool valid = _days.isNotEmpty && (sameDay || overnight);

    return AlertDialog(
      title: Text(t('시간 + 요일 한 번에', 'Time + days at once')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              t(
                '같은 시간대를 여러 요일에 한 번에 넣습니다. 종료 시각이 시작보다 이르면 '
                '자정 넘김(밤→다음날 아침)으로 해석합니다.',
                'Adds the same time window to multiple days at once. If the end time is '
                'earlier than the start, it\'s treated as crossing midnight (night → next morning).',
              ),
              style: const TextStyle(height: 1.35),
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('선택 요일만 덮어쓰기', 'Overwrite selected days only')),
              subtitle: Text(t('켜면 각 선택 요일의 기존 예외 시간을 지운 뒤, 이 시간만 넣습니다.',
                  'When on, clears existing exception times on each selected day and adds only this one.')),
              value: _replaceExisting,
              onChanged: (bool v) => setState(() => _replaceExisting = v),
            ),
            OutlinedButton.icon(
              onPressed: _pickStart,
              icon: const Icon(Icons.schedule),
              label: Text('${t('시작', 'Start')} ${_fmt(_start.hour, _start.minute)}'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _pickEnd,
              icon: const Icon(Icons.timer_off_outlined),
              label: Text('${t('종료', 'End')} ${_fmt(_endHour, _endMinute)}'),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: List<Widget>.generate(7, (int d) {
                final bool on = _days.contains(d);
                return FilterChip(
                  label: Text(_dayShort()[d]),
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
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => setState(() => _days = <int>{0, 1, 2, 3, 4, 5, 6}),
                child: const Text('전체 요일'),
              ),
            ),
            if (!valid)
              Text(
                _days.isEmpty ? '요일을 하나 이상 고르세요.' : '시작과 종료가 같으면 안 됩니다.',
                style: const TextStyle(color: Colors.orange, fontSize: 12),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('취소')),
        FilledButton(
          onPressed: valid
              ? () {
                  final int startMin = snapMinuteOfDayToStep(_start.hour * 60 + _start.minute);
                  final int endMin = _endHour == 24 ? 1440 : snapMinuteOfDayToStep(_endHour * 60 + _endMinute);
                  Navigator.of(context).pop(
                    _BulkDaysSlotResult(
                      selectedDays: _days.toList()..sort(),
                      startMinute: startMin,
                      endMinute: endMin,
                      replaceExisting: _replaceExisting,
                    ),
                  );
                }
              : null,
          child: const Text('적용'),
        ),
      ],
    );
  }
}
