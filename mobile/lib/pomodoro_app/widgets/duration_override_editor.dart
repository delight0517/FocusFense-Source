import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/duration_override_rule.dart';
import '../models/mac_lock_window.dart';
import '../services/duration_override_service.dart';
import '../services/mac_lock_window_service.dart';
import '../services/app_settings_controller.dart';
import '../services/i18n_service.dart';
import '../services/settings_service.dart';
import '../theme/vintage_theme.dart';
import '../utils/time_quant.dart';

const List<String> _kDayShortKo = <String>['월', '화', '수', '목', '금', '토', '일'];
const List<String> _kDayShortEn = <String>['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
String _dayShort(int d) => t(_kDayShortKo[d], _kDayShortEn[d]);

/// "시간대별 커스텀 집중/휴식 시간" editor — e.g. "저녁 8시~11시엔 50분 집중/10분
/// 휴식으로". UI/interaction pattern shared with [NoLockScheduleEditor]
/// (same day+time-range picker), extended with focus/break minute fields.
class DurationOverrideEditor extends ConsumerWidget {
  const DurationOverrideEditor({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    final List<DurationOverrideRule> rules = ref.watch(durationOverrideRulesProvider);
    // Key by day (0..6), or `null` for day-agnostic ("매일") rules — see
    // DurationOverrideRule.day doc (2026-08-07, ahead of Mac's timeOverrides
    // request, which has no day-of-week concept).
    final Map<int?, List<DurationOverrideRule>> byDay = <int?, List<DurationOverrideRule>>{};
    for (final DurationOverrideRule r in rules) {
      byDay.putIfAbsent(r.day, () => <DurationOverrideRule>[]).add(r);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (rules.isEmpty)
          Text(
              t('등록된 시간대별 설정이 없습니다 — 항상 일반 모드(집중/휴식 슬라이더 값)를 따릅니다',
                  'No time-slot settings registered — always uses normal mode (focus/break slider values)'),
              style: TextStyle(fontSize: 12, color: v.inkSoft))
        else ...<Widget>[
          if (byDay.containsKey(null))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  SizedBox(
                    width: 24,
                    child: Text(t('매일', 'Every day'), style: TextStyle(fontWeight: FontWeight.bold, color: v.brass2, fontSize: 13)),
                  ),
                  ...byDay[null]!.map((DurationOverrideRule r) => Chip(
                        label: Text(_fmt(r), style: const TextStyle(fontSize: 12)),
                        backgroundColor: v.bg2,
                        deleteIcon: const Icon(Icons.close, size: 14),
                        onDeleted: () => ref.read(durationOverrideRulesProvider.notifier).removeRule(r.id),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      )),
                ],
              ),
            ),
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
                          child: Text(_dayShort(d),
                              style: TextStyle(fontWeight: FontWeight.bold, color: v.brass2, fontSize: 13)),
                        ),
                        ...byDay[d]!.map((DurationOverrideRule r) => Chip(
                              label: Text(_fmt(r), style: const TextStyle(fontSize: 12)),
                              backgroundColor: v.bg2,
                              deleteIcon: const Icon(Icons.close, size: 14),
                              onDeleted: () => ref.read(durationOverrideRulesProvider.notifier).removeRule(r.id),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            )),
                      ],
                    ),
                  )),
        ],
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _openBulkDialog(context, ref),
          icon: const Icon(Icons.add, size: 16),
          label: Text(t('시간대 + 집중/휴식 시간 추가', 'Add time slot + focus/break duration')),
        ),
      ],
    );
  }

  String _fmt(DurationOverrideRule r) {
    String fmtTime(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    final String range = '${fmtTime(r.startMinute)}~${r.endMinute == 1440 ? '24:00' : fmtTime(r.endMinute)}';
    final String autoStartTag = r.autoStart ? t(' · 자동시작', ' · auto-start') : '';
    return t('$range · 집중 ${r.focusMin}분/휴식 ${r.breakMin}분$autoStartTag',
        '$range · focus ${r.focusMin}min/break ${r.breakMin}min$autoStartTag');
  }

  Future<void> _openBulkDialog(BuildContext context, WidgetRef ref) async {
    final _DurationOverrideDialogResult? result = await showDialog<_DurationOverrideDialogResult>(
      context: context,
      builder: (BuildContext context) => const _DurationOverrideDialog(),
    );
    if (result == null) return;
    await ref.read(durationOverrideRulesProvider.notifier).addBulk(
          days: result.selectedDays,
          startMinute: result.startMinute,
          endMinute: result.endMinute,
          focusMin: result.focusMin,
          breakMin: result.breakMin,
          replaceExisting: result.replaceExisting,
          autoStart: result.autoStart,
        );
  }
}

class _DurationOverrideDialogResult {
  const _DurationOverrideDialogResult({
    required this.selectedDays,
    required this.startMinute,
    required this.endMinute,
    required this.focusMin,
    required this.breakMin,
    this.replaceExisting = false,
    this.autoStart = false,
  });
  final List<int> selectedDays;
  final int startMinute;
  final int endMinute;
  final int focusMin;
  final int breakMin;
  final bool replaceExisting;
  final bool autoStart;
}

class _DurationOverrideDialog extends StatefulWidget {
  const _DurationOverrideDialog();

  @override
  State<_DurationOverrideDialog> createState() => _DurationOverrideDialogState();
}

class _DurationOverrideDialogState extends State<_DurationOverrideDialog> {
  final Set<int> _days = <int>{0, 1, 2, 3, 4, 5, 6};
  TimeOfDay _start = const TimeOfDay(hour: 6, minute: 0);
  int _endHour = 12;
  int _endMinute = 0;
  bool _replaceExisting = false;
  bool _autoStart = false;
  final TextEditingController _focusController = TextEditingController(text: '25');
  final TextEditingController _breakController = TextEditingController(text: '5');

  @override
  void dispose() {
    _focusController.dispose();
    _breakController.dispose();
    super.dispose();
  }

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
    final int? focusMin = int.tryParse(_focusController.text.trim());
    final int? breakMin = int.tryParse(_breakController.text.trim());
    // Same ceilings TimerEngine actually enforces at runtime (180분 집중/60분
    // 휴식 — see kMaxSaneFocusDurationSec/kMaxCasualBreakDurationSec). Reject
    // here too instead of silently saving a rule that LOOKS like e.g. "휴식
    // 500분" but will actually only ever run 60분 when it fires — a typo
    // (500 대신 50) should be caught at input time, not discovered later as
    // "왜 1시간 만에 끝났지".
    const int kMaxFocusMin = 180;
    const int kMaxBreakMin = 60;
    final bool focusInRange = focusMin != null && focusMin > 0 && focusMin <= kMaxFocusMin;
    final bool breakInRange = breakMin != null && breakMin > 0 && breakMin <= kMaxBreakMin;
    final bool valid = _days.isNotEmpty && (sameDay || overnight) && focusInRange && breakInRange;

    return AlertDialog(
      title: Text(t('시간대 + 집중/휴식 시간', 'Time slot + focus/break duration')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              t('이 시간대에는 아래 집중/휴식 분을 쓰고, 그 외 시간은 평소 설정(일반 모드)을 그대로 씁니다.',
                  'During this time slot the focus/break minutes below are used; outside it, your usual settings (normal mode) apply as-is.'),
              style: const TextStyle(height: 1.35, fontSize: 12),
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('선택 요일만 덮어쓰기', 'Overwrite selected days only')),
              subtitle: Text(t('켜면 각 선택 요일의 기존 시간대별 설정을 지운 뒤, 이 설정만 넣습니다.',
                  'When on, existing time-slot settings for each selected day are cleared and replaced with only this setting.')),
              value: _replaceExisting,
              onChanged: (bool v) => setState(() => _replaceExisting = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('시작 시각에 자동으로 집중 시작', 'Auto-start focus at the start time')),
              subtitle: Text(
                t(
                  '예: 학원 스케줄 16:00~19:00 · 50분 집중/10분 휴식 — 켜두면 16:00에 자동으로 '
                      '첫 집중 세션이 시작되고, 그 뒤로는 이 시간/휴식 분으로 자연스럽게 반복됩니다. '
                      '이미 세션이 진행 중이면 끼어들지 않습니다.',
                  'Example: academy schedule 16:00~19:00 · 50min focus/10min break — when on, the '
                      'first focus session starts automatically at 16:00, and then repeats naturally using '
                      'these focus/break minutes. Won\'t interrupt a session already in progress.',
                ),
              ),
              value: _autoStart,
              onChanged: (bool v) => setState(() => _autoStart = v),
            ),
            OutlinedButton.icon(
              onPressed: _pickStart,
              icon: const Icon(Icons.schedule),
              label: Text(t('시작 ${_fmt(_start.hour, _start.minute)}', 'Start ${_fmt(_start.hour, _start.minute)}')),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _pickEnd,
              icon: const Icon(Icons.timer_off_outlined),
              label: Text(t('종료 ${_fmt(_endHour, _endMinute)}', 'End ${_fmt(_endHour, _endMinute)}')),
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _focusController,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: t('집중 (분)', 'Focus (min)'),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _breakController,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: t('휴식 (분)', 'Break (min)'),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: List<Widget>.generate(7, (int d) {
                final bool on = _days.contains(d);
                return FilterChip(
                  label: Text(_dayShort(d)),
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
                onPressed: () => setState(() => _days.addAll(<int>{0, 1, 2, 3, 4, 5, 6})),
                child: const Text('전체 요일'),
              ),
            ),
            if (!valid)
              Text(
                _days.isEmpty
                    ? '요일을 하나 이상 고르세요.'
                    : (!sameDay && !overnight)
                        ? '시작과 종료가 같으면 안 됩니다.'
                        : !focusInRange
                            ? '집중 시간은 1~$kMaxFocusMin분 사이로 입력하세요.'
                            : !breakInRange
                                ? '휴식 시간은 1~$kMaxBreakMin분 사이로 입력하세요.'
                                : '집중/휴식 시간(분)을 올바르게 입력하세요.',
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
                    _DurationOverrideDialogResult(
                      selectedDays: _days.toList()..sort(),
                      startMinute: startMin,
                      endMinute: endMin,
                      focusMin: focusMin,
                      breakMin: breakMin,
                      replaceExisting: _replaceExisting,
                      autoStart: _autoStart,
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

/// "Mac의 시간대별 기본 타이머" (2026-08-05 Mac request) — read-only display of
/// whatever Mac last pushed via `settings.timeOverrides`. No editor here on
/// purpose: Mac's request said UI is optional and backend parity (actually
/// applying these slots — see [TimeOverrideService]) is what matters; this
/// exists only so "왜 지금 이 시간에 타이머가 짧아졌지" is answerable without
/// reading the log file.
class MacTimeOverridesReadOnlyList extends StatefulWidget {
  const MacTimeOverridesReadOnlyList({super.key});

  @override
  State<MacTimeOverridesReadOnlyList> createState() => _MacTimeOverridesReadOnlyListState();
}

class _MacTimeOverridesReadOnlyListState extends State<MacTimeOverridesReadOnlyList> {
  List<Object?> _slots = const <Object?>[];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final String? raw = await SettingsService.instance.getString(SettingsService.kMacTimeOverridesJson, null);
    List<Object?> slots = const <Object?>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          final Object? rawSlots = decoded['slots'];
          if (rawSlots is List) slots = rawSlots;
        }
      } catch (_) {}
    }
    if (mounted) {
      setState(() {
        _slots = slots;
        _loaded = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox.shrink();
    final VintageColors v = context.vintage;
    if (_slots.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('Mac에서 온 시간대별 타이머', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: v.brass2)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: <Widget>[
            for (final Object? raw in _slots)
              if (raw is Map)
                Chip(
                  label: Text(_fmtMacSlot(raw), style: const TextStyle(fontSize: 12)),
                  backgroundColor: raw['enabled'] == true ? v.bg2 : v.bg2.withValues(alpha: 0.5),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
          ],
        ),
      ],
    );
  }

  String _fmtMacSlot(Map raw) {
    String two(Object? v) => (v as num? ?? 0).toInt().toString().padLeft(2, '0');
    final String range = '${two(raw['startHour'])}:${two(raw['startMinute'])}~${two(raw['endHour'])}:${two(raw['endMinute'])}';
    final String label = (raw['label'] as String?)?.trim() ?? '';
    final String disabledTag = raw['enabled'] == true ? '' : ' · 꺼짐';
    return '${label.isEmpty ? range : '$label ($range)'} · 집중 ${raw['focusMin']}분/휴식 ${raw['breakMin']}분$disabledTag';
  }
}

/// "Mac에서 온 잠금 시간대" (approved 2026-08-04) — read-only display of
/// [MacLockWindow]s received from Mac. No local editor (Windows users still
/// use the existing single-window "특정 시간에만 잠그기" schedule above this)
/// — this exists so a Mac-created window silently widening WHEN the
/// already-enabled screen lock fires is never invisible to the user, per
/// the approved design's explicit "안 보이는 상태로 조용히 반영되면 안 됨" requirement.
class MacLockWindowsReadOnlyList extends StatefulWidget {
  const MacLockWindowsReadOnlyList({super.key});

  @override
  State<MacLockWindowsReadOnlyList> createState() => _MacLockWindowsReadOnlyListState();
}

class _MacLockWindowsReadOnlyListState extends State<MacLockWindowsReadOnlyList> {
  List<MacLockWindow> _windows = const <MacLockWindow>[];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<MacLockWindow> windows = await MacLockWindowService.instance.loadWindows();
    if (mounted) {
      setState(() {
        _windows = windows;
        _loaded = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded || _windows.isEmpty) return const SizedBox.shrink();
    final VintageColors v = context.vintage;
    String fmtTime(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('Mac에서 온 잠금 시간대', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: v.brass2)),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              for (final MacLockWindow w in _windows)
                Chip(
                  label: Text(
                    '${w.label.isEmpty ? '' : '${w.label} '}${fmtTime(w.startMin)}~${w.endMin == 1440 ? '24:00' : fmtTime(w.endMin)}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  backgroundColor: v.bg2,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
