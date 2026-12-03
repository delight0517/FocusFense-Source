import 'package:flutter/material.dart';

import '../services/class_lock_preparation_service.dart';
import '../services/i18n_service.dart';
import '../theme/vintage_theme.dart';

class ClassLockPreparationEditor extends StatefulWidget {
  const ClassLockPreparationEditor({super.key});

  @override
  State<ClassLockPreparationEditor> createState() =>
      _ClassLockPreparationEditorState();
}

class _ClassLockPreparationEditorState
    extends State<ClassLockPreparationEditor> {
  bool _ready = false;
  bool _preparationEnabled = true;
  bool _blockAllPomodoro = false;
  int _minutesBefore = 1;
  int _totalUpcoming = 0;
  List<DateTimeRange> _upcoming = const <DateTimeRange>[];
  int? _pomodoroClassCount;
  int? _breakExemptionCount;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final Map<String, Object?> data = await ClassLockPreparationService.read();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Object? rawClasses = data['classes'];
    final List<DateTimeRange> upcoming = <DateTimeRange>[];
    if (rawClasses is List) {
      for (final Object? item in rawClasses) {
        if (item is! Map ||
            item['startAtMs'] is! int ||
            item['endAtMs'] is! int) {
          continue;
        }
        final int start = item['startAtMs'] as int;
        final int end = item['endAtMs'] as int;
        if (end <= start || end <= now) continue;
        upcoming.add(
          DateTimeRange(
            start: DateTime.fromMillisecondsSinceEpoch(start),
            end: DateTime.fromMillisecondsSinceEpoch(end),
          ),
        );
      }
    }
    upcoming.sort(
      (DateTimeRange a, DateTimeRange b) => a.start.compareTo(b.start),
    );
    final Object? rawPomodoroClasses = data['pomodoroClasses'];
    final Object? rawBreakExemptions = data['breakLockExemptionClasses'];
    if (!mounted) return;
    setState(() {
      _ready = true;
      _preparationEnabled = data['enabled'] != false;
      _minutesBefore = classPreparationMinutesBefore(data);
      _blockAllPomodoro = data['blockPomodoroDuringIntervals'] == true;
      _totalUpcoming = upcoming.length;
      _upcoming = upcoming.take(6).toList(growable: false);
      _pomodoroClassCount = rawPomodoroClasses is List
          ? _countFutureIntervals(rawPomodoroClasses, now)
          : _blockAllPomodoro
          ? upcoming.length
          : 0;
      _breakExemptionCount = rawBreakExemptions is List
          ? _countFutureIntervals(rawBreakExemptions, now)
          : _preparationEnabled
          ? upcoming.length
          : 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors colors = context.vintage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          !_ready
              ? '수업 알리미 일정을 불러오는 중입니다.'
              : _upcoming.isEmpty
              ? '예정된 수업 일정이 없습니다. 수업 알리미가 연결되어 동기화되면 여기에 시간표가 표시됩니다.'
              : '앞으로 예정된 수업 $_totalUpcoming개를 불러왔습니다.',
          style: TextStyle(color: colors.ink, fontSize: 12),
        ),
        if (_ready) ...<Widget>[
          const SizedBox(height: 5),
          Text(
            _preparationEnabled
                ? '수업 시작 $_minutesBefore분 전부터 수업 종료까지 일반 컴퓨터 잠금 예외가 적용됩니다.'
                : '수업 시간에 대한 일반 컴퓨터 잠금 예외가 꺼져 있습니다.',
            style: TextStyle(color: colors.inkSoft, fontSize: 11),
          ),
          const SizedBox(height: 3),
          Text(
            _pomodoroClassCount! > 0
                ? '수업 중 포모도로 시작·재개 제한 일정: $_pomodoroClassCount개'
                : '수업 중 포모도로 제한 일정: 없음',
            style: TextStyle(color: colors.inkSoft, fontSize: 11),
          ),
          Text(
            _breakExemptionCount! > 0
                ? '수업 중 휴식 잠금 예외 일정: $_breakExemptionCount개'
                : '수업 중 휴식 잠금 예외 일정: 없음',
            style: TextStyle(color: colors.inkSoft, fontSize: 11),
          ),
          if (_upcoming.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            for (final DateTimeRange interval in _upcoming)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.event_outlined, size: 15, color: colors.brass2),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _formatInterval(interval),
                        style: TextStyle(color: colors.ink, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            if (_upcoming.length >= 6)
              Text(
                '가까운 일정 6개를 표시했습니다.',
                style: TextStyle(color: colors.inkSoft, fontSize: 10),
              ),
          ],
        ],
      ],
    );
  }

  String _formatInterval(DateTimeRange interval) {
    const List<String> dayKo = <String>['월', '화', '수', '목', '금', '토', '일'];
    const List<String> dayEn = <String>[
      'Mon',
      'Tue',
      'Wed',
      'Thu',
      'Fri',
      'Sat',
      'Sun',
    ];
    String time(DateTime value) =>
        '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';
    final DateTime start = interval.start;
    final String date = t(
      '${start.month}/${start.day} (${dayKo[start.weekday - 1]})',
      '${start.month}/${start.day} (${dayEn[start.weekday - 1]})',
    );
    return '$date  ${time(start)}–${time(interval.end)}';
  }

  int _countFutureIntervals(List<Object?> intervals, int now) => intervals
      .where(
        (Object? item) =>
            item is Map &&
            item['startAtMs'] is int &&
            item['endAtMs'] is int &&
            (item['endAtMs'] as int) > now &&
            (item['endAtMs'] as int) > (item['startAtMs'] as int),
      )
      .length;
}
