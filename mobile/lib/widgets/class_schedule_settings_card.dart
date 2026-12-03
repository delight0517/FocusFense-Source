import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/class_schedule_status_service.dart';

class ClassScheduleSettingsCard extends StatefulWidget {
  const ClassScheduleSettingsCard({super.key});

  @override
  State<ClassScheduleSettingsCard> createState() =>
      _ClassScheduleSettingsCardState();
}

class _ClassScheduleSettingsCardState extends State<ClassScheduleSettingsCard> {
  ClassScheduleSnapshot? _snapshot;
  List<ClassScheduleInterval> _intervals = <ClassScheduleInterval>[];
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final ClassScheduleSnapshot value =
          await ClassScheduleStatusService.instance.read();
      if (!mounted) return;
      setState(() {
        _snapshot = value;
        _intervals = List<ClassScheduleInterval>.of(value.intervals);
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _friendlyError(error);
      });
    }
  }

  Future<void> _save(List<ClassScheduleInterval> next) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final ClassScheduleSnapshot saved =
          await ClassScheduleStatusService.instance.replaceIntervals(next);
      if (!mounted) return;
      setState(() {
        _snapshot = saved;
        _intervals = List<ClassScheduleInterval>.of(saved.intervals);
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('수업 시간표를 저장했습니다.')),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _friendlyError(error);
      });
    }
  }

  Future<void> _addInterval() async {
    final DateTime now = DateTime.now();
    final DateTime? date = await showDatePicker(
      context: context,
      initialDate: DateTime(now.year, now.month, now.day),
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 2),
      helpText: '수업 날짜 선택',
    );
    if (date == null || !mounted) return;
    final TimeOfDay? startTime = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
      helpText: '수업 시작 시각',
    );
    if (startTime == null || !mounted) return;
    final TimeOfDay? endTime = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 10, minute: 0),
      helpText: '수업 종료 시각',
    );
    if (endTime == null || !mounted) return;

    final DateTime start = DateTime(
      date.year,
      date.month,
      date.day,
      startTime.hour,
      startTime.minute,
    );
    DateTime end = DateTime(
      date.year,
      date.month,
      date.day,
      endTime.hour,
      endTime.minute,
    );
    if (end.isBefore(start)) end = end.add(const Duration(days: 1));
    if (end.isAtSameMomentAs(start)) {
      _showError('시작과 종료 시각을 다르게 설정해 주세요.');
      return;
    }
    await _save(<ClassScheduleInterval>[
      ..._intervals,
      ClassScheduleInterval(
        startAtMs: start.millisecondsSinceEpoch,
        endAtMs: end.millisecondsSinceEpoch,
      ),
    ]);
  }

  Future<void> _editInterval(int index) async {
    final ClassScheduleInterval interval = _intervals[index];
    final DateTime oldStart = interval.start;
    final DateTime oldEnd = interval.end;
    final DateTime? date = await showDatePicker(
      context: context,
      initialDate: DateTime(oldStart.year, oldStart.month, oldStart.day),
      firstDate: DateTime(DateTime.now().year - 1),
      lastDate: DateTime(DateTime.now().year + 2),
      helpText: '수업 날짜 수정',
    );
    if (date == null || !mounted) return;
    final TimeOfDay? startTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(oldStart),
      helpText: '수업 시작 시각 수정',
    );
    if (startTime == null || !mounted) return;
    final TimeOfDay? endTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(oldEnd),
      helpText: '수업 종료 시각 수정',
    );
    if (endTime == null || !mounted) return;

    final DateTime start = DateTime(
      date.year,
      date.month,
      date.day,
      startTime.hour,
      startTime.minute,
    );
    DateTime end = DateTime(
      date.year,
      date.month,
      date.day,
      endTime.hour,
      endTime.minute,
    );
    if (end.isBefore(start)) end = end.add(const Duration(days: 1));
    if (end.isAtSameMomentAs(start)) {
      _showError('시작과 종료 시각을 다르게 설정해 주세요.');
      return;
    }

    final List<ClassScheduleInterval> next =
        List<ClassScheduleInterval>.of(_intervals);
    next[index] = ClassScheduleInterval(
      startAtMs: start.millisecondsSinceEpoch,
      endAtMs: end.millisecondsSinceEpoch,
    );
    await _save(next);
  }

  Future<void> _removeInterval(int index) async {
    final ClassScheduleInterval interval = _intervals[index];
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('이 수업 시간을 삭제할까요?'),
        content: Text(
          '${_formatDate(interval.start)} ${_formatTime(interval.start)}–${_formatTime(interval.end)} 일정이 연결된 시간표에서 제거됩니다.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final List<ClassScheduleInterval> next =
        List<ClassScheduleInterval>.of(_intervals)..removeAt(index);
    await _save(next);
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  String _friendlyError(Object error) {
    if (error is SocketException || error is TimeoutException) {
      return '수업 일정 연결을 확인할 수 없습니다. 포모도로 앱이 실행 중인지 확인한 뒤 다시 불러오세요.';
    }
    return error.toString().replaceFirst('Exception: ', '');
  }

  List<ClassScheduleInterval> _visibleIntervals() {
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime horizon = today.add(const Duration(days: 14));
    return _intervals
        .where((ClassScheduleInterval interval) {
          final DateTime start = interval.start;
          return !start.isBefore(today) && start.isBefore(horizon);
        })
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final ClassScheduleSnapshot? snapshot = _snapshot;
    final List<ClassScheduleInterval> visible = _visibleIntervals();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.event_available_outlined, color: colors.primary),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '수업 알리미 시간표',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  tooltip: '시간표 새로고침',
                  onPressed: _loading || _saving ? null : _refresh,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            Text(
              _loading
                  ? '연결된 수업 시간표를 불러오는 중입니다.'
                  : snapshot == null
                  ? '수업 시간표에 연결되지 않았습니다.'
                  : snapshot.enabled
                  ? snapshot.activeNow
                      ? '현재 시간표상 수업 또는 수업 준비 구간입니다.'
                      : '현재 시간표상 활성 수업 구간이 없습니다.'
                  : '원본 앱에서 수업 시간표 예외가 꺼져 있습니다.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: snapshot?.activeNow == true
                    ? colors.primary
                    : colors.onSurfaceVariant,
              ),
            ),
            if (snapshot?.updatedAt != null) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                '시간표 갱신: ${_formatDate(snapshot!.updatedAt!)} ${_formatTime(snapshot.updatedAt!)} · 수업 시작 ${snapshot.minutesBefore}분 전부터 준비 구간',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (snapshot != null) ...<Widget>[
              const SizedBox(height: 10),
              if (visible.isEmpty)
                Text(
                  '오늘부터 14일 안에 표시할 일정이 없습니다.',
                  style: theme.textTheme.bodySmall,
                )
              else
                for (final ClassScheduleInterval interval in visible)
                  _intervalTile(
                    context,
                    interval,
                    _intervals.indexOf(interval),
                  ),
              const SizedBox(height: 5),
              Text(
                '연결된 시간표는 강의 제목 없이 시작·종료 시각만 제공합니다. 수정·삭제한 일정은 원본 시간표가 다시 동기화되면 되돌아올 수 있습니다.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: _loading || _saving ? null : _addInterval,
                  icon: const Icon(Icons.add),
                  label: const Text('수업 시간 추가'),
                ),
              ),
            ],
            if (_error != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.error,
                ),
              ),
            ],
            if (_saving)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: LinearProgressIndicator(),
              ),
          ],
        ),
      ),
    );
  }

  Widget _intervalTile(
    BuildContext context,
    ClassScheduleInterval interval,
    int index,
  ) {
    final ThemeData theme = Theme.of(context);
    final DateTime now = DateTime.now();
    final bool active =
        !now.isBefore(interval.start) && now.isBefore(interval.end);
    final bool ended = !now.isBefore(interval.end);
    final ColorScheme colors = theme.colorScheme;

    return ListTile(
      key: ValueKey<String>('class-${interval.startAtMs}-${interval.endAtMs}'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        active ? Icons.radio_button_checked : Icons.schedule_outlined,
        color: active ? colors.primary : colors.onSurfaceVariant,
      ),
      title: Text(
        '${_formatDate(interval.start)}  ${_formatTime(interval.start)}–${_formatTime(interval.end)}',
      ),
      subtitle: Text(
        active
            ? '현재 시간표상 진행 중'
            : ended
            ? '오늘 일정 종료'
            : '예정된 수업',
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          IconButton(
            tooltip: '시간 수정',
            onPressed: _saving ? null : () => _editInterval(index),
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: '일정 삭제',
            onPressed: _saving ? null : () => _removeInterval(index),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
    );
  }

  String _formatDate(DateTime value) {
    final DateTime local = value.toLocal();
    final List<String> day = const <String>['월', '화', '수', '목', '금', '토', '일'];
    return '${local.month}/${local.day} (${day[local.weekday - 1]})';
  }

  String _formatTime(DateTime value) {
    final DateTime local = value.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }
}
