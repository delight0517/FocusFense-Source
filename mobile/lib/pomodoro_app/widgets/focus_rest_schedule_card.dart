import 'package:flutter/material.dart';
import '../models/focus_rest_schedule.dart';
import '../modules/focus_rest/focus_rest_module_host.dart';
import '../services/focus_rest_schedule_service.dart';
import '../services/pomodoro_game_rest_bridge.dart';
import '../services/notification_service.dart';

/// Imports schedule definitions only on an explicit refresh. Selection stays
/// local to this BlueCloud account and does not edit FocusFense's block rules.
class FocusRestScheduleCard extends StatefulWidget {
  const FocusRestScheduleCard({super.key, this.service});
  final FocusRestScheduleService? service;
  @override
  State<FocusRestScheduleCard> createState() => _FocusRestScheduleCardState();
}

class _FocusRestScheduleCardState extends State<FocusRestScheduleCard> {
  FocusRestScheduleService get service =>
      widget.service ?? FocusRestModuleHost.instance.portService;
  FocusRestConfig? config;
  bool busy = false;
  String? error;
  Set<String> pendingIds = {};
  Set<String> pendingGames = {};
  @override
  void initState() {
    super.initState();
    if (widget.service == null) {
      PomodoroGameRestBridge.instance.notifyClassification =
          _showClassificationNotification;
    }
    if (widget.service == null) {
      // The settings card is the user's Pomodoro↔FocusFense integration
      // surface. Refresh once when it is opened, then keep manual refresh for
      // an explicit update without running a background cloud watcher.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          run(service.refresh, askInitialLeisureChoice: true);
        }
      });
    } else {
      service.load().then((value) {
        if (mounted) setState(() => config = value);
      });
    }
  }

  Future<void> _showClassificationNotification(
    String promptKey,
    String title,
    String body,
  ) async {
    await NotificationService.instance.show('$title — 어떻게 분류할까요?', body);
    await _loadPending();
    await PomodoroGameRestBridge.instance.refresh();
  }

  Future<void> _loadPending() async {
    final ids = await service.pendingScheduleIds();
    final games = await service.pendingGameApps();
    if (!mounted) return;
    setState(() {
      pendingIds = ids;
      pendingGames = games;
    });
    if (ids.isNotEmpty) {
      await NotificationService.instance.show(
        'FocusFense에 새 스케줄이 있어요',
        '포모도로 설정의 “지금 선택”에서 각 항목을 여가 또는 작업으로 분류해 주세요.',
      );
    }
  }

  Future<void> run(
    Future<FocusRestConfig> Function() action, {
    bool askInitialLeisureChoice = false,
  }) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final value = await action();
      if (mounted) setState(() => config = value);
      if (widget.service == null) await _loadPending();
      if (widget.service == null &&
          value.schedules.any((schedule) => schedule.supported)) {
        await _loadPending();
        if (askInitialLeisureChoice &&
            !value.configured &&
            pendingIds.isEmpty) {
          await _askInitialLeisureChoice(value);
        } else if (pendingIds.isNotEmpty) {
          await _classifyPending();
        }
      }
      if (widget.service == null)
        await PomodoroGameRestBridge.instance.refresh();
    } catch (e) {
      if (mounted)
        setState(
          () => error = e is StateError
              ? '${e.message}'
              : '스케줄을 가져오지 못했습니다. 계정과 연결을 확인한 뒤 다시 시도해 주세요.',
        );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _askInitialLeisureChoice(FocusRestConfig value) async {
    final ids = value.schedules
        .where((schedule) => schedule.supported)
        .map((schedule) => schedule.id)
        .toSet();
    await service.savePendingIds(value.ownerId!, ids);
    if (mounted) setState(() => pendingIds = ids);
    await _classifyPending();
  }

  Future<void> _classifyPending() async {
    final c = config;
    if (c == null || pendingIds.isEmpty) return;
    final leisure = <String>{};
    final work = <String>{};
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('새 FF 스케줄을 어떻게 사용할까요?'),
          content: SizedBox(
            width: 440,
            child: ListView(
              shrinkWrap: true,
              children: [
                const Text('새 항목은 선택 전까지 포모도로 휴식으로 처리하지 않습니다.'),
                for (final schedule in c.schedules.where(
                  (s) => pendingIds.contains(s.id),
                ))
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        schedule.name,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('여가 활동'),
                        value: leisure.contains(schedule.id),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            leisure.add(schedule.id);
                            work.remove(schedule.id);
                          } else {
                            leisure.remove(schedule.id);
                          }
                        }),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('작업 활동'),
                        value: work.contains(schedule.id),
                        onChanged: (v) => update(() {
                          if (v == true) {
                            work.add(schedule.id);
                            leisure.remove(schedule.id);
                          } else {
                            work.remove(schedule.id);
                          }
                        }),
                      ),
                      Text(
                        [
                          ...schedule.apps,
                          ...schedule.sites.map((site) => site.host),
                        ].join(' · '),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('나중에'),
            ),
            FilledButton(
              onPressed: leisure.union(work).containsAll(pendingIds)
                  ? () => Navigator.of(context).pop(true)
                  : null,
              child: const Text('선택 저장'),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    if (result == false) return;
    try {
      final saved = await service.resolvePending(
        leisureIds: leisure,
        workIds: work,
      );
      if (mounted)
        setState(() {
          config = saved;
          pendingIds = {};
        });
      await PomodoroGameRestBridge.instance.refresh();
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  Future<void> _classifyPendingGames() async {
    for (final executable in pendingGames) {
      if (!mounted) return;
      final leisure = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text('$executable을 어떻게 분류할까요?'),
          content: const Text(
            'FocusFense에 이 게임의 사용 한도가 설정되어 있습니다. 이 앱을 여가로 쓰면 게임 모드로 전환하고, 작업으로 두면 포모도로를 계속 진행합니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('작업으로 유지'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('여가로 추가'),
            ),
          ],
        ),
      );
      if (leisure == null) continue;
      await service.resolveGameApp(executable: executable, leisure: leisure);
      await _loadPending();
    }
  }

  @override
  void dispose() {
    if (identical(
      PomodoroGameRestBridge.instance.notifyClassification,
      _showClassificationNotification,
    )) {
      PomodoroGameRestBridge.instance.notifyClassification = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = config;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'FocusFense 스케줄로 쉬는 활동 선택',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                TextButton.icon(
                  onPressed: busy
                      ? null
                      : () =>
                            run(service.refresh, askInitialLeisureChoice: true),
                  icon: const Icon(Icons.refresh),
                  label: const Text('새로고침'),
                ),
              ],
            ),
            const Text(
              '이 화면을 열면 같은 BlueCloud 계정의 FF 스케줄을 자동으로 가져옵니다. 여가로 선택한 앱·사이트를 실제로 사용하면 작업 타이머를 중지하고, 끝난 뒤 새 휴식을 시작하지 않습니다.',
            ),
            const SizedBox(height: 8),
            const Text(
              '포커스펜스의 차단·사용 한도와 기상·예약 잠금은 그대로 적용됩니다.',
              style: TextStyle(fontSize: 11),
            ),
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (c != null) ...[
              if (pendingGames.isNotEmpty)
                Card(
                  color: Theme.of(context).colorScheme.tertiaryContainer,
                  child: ListTile(
                    title: Text(
                      'FocusFense 게임 앱 ${pendingGames.length}개를 분류해 주세요',
                    ),
                    subtitle: const Text(
                      '여가로 추가하면 사용 중 타이머가 바로 멈춥니다. 작업으로 두면 타이머가 계속됩니다.',
                    ),
                    trailing: FilledButton(
                      onPressed: busy ? null : _classifyPendingGames,
                      child: const Text('분류하기'),
                    ),
                  ),
                ),
              if (pendingIds.isNotEmpty || pendingGames.isNotEmpty)
                Card(
                  color: Theme.of(context).colorScheme.tertiaryContainer,
                  child: ListTile(
                    title: Text(
                      'FF에서 새 항목 ${pendingIds.length + pendingGames.length}개를 가져왔어요. 어떻게 할까요?',
                    ),
                    subtitle: const Text(
                      '여가로 분류하면 게임/여가 중 포모도로가 멈추고, 작업으로 분류하면 계속 진행합니다.',
                    ),
                    trailing: FilledButton(
                      onPressed: busy
                          ? null
                          : () async {
                              await _classifyPending();
                              await _classifyPendingGames();
                            },
                      child: const Text('지금 선택'),
                    ),
                  ),
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('선택한 활동을 휴식으로 계산'),
                value: c.enabled,
                onChanged: busy || c.selectedIds.isEmpty
                    ? null
                    : (value) => run(
                        () =>
                            service.select(ids: c.selectedIds, enabled: value),
                      ),
              ),
              if (c.schedules.isEmpty)
                const Text(
                  '가져온 스케줄이 없습니다. FocusFense에서 같은 BlueCloud 계정으로 스케줄을 저장·동기화한 후 새로고침을 눌러 주세요.',
                ),
              for (final s in c.schedules)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(s.name),
                  subtitle: Text(
                    [
                      ...s.apps,
                      ...s.sites.map((h) => h.host),
                      if (s.unsupported > 0)
                        '이 기기에서 지원하지 않는 항목 ${s.unsupported}개',
                    ].join(' · '),
                  ),
                  value: c.selectedIds.contains(s.id),
                  onChanged: busy || !s.supported
                      ? null
                      : (value) => run(() {
                          final ids = {...c.selectedIds};
                          if (value == true) {
                            ids.add(s.id);
                          } else {
                            ids.remove(s.id);
                          }
                          return service.select(
                            ids: ids,
                            enabled:
                                c.enabled ||
                                (value == true && c.selectedIds.isEmpty),
                          );
                        }),
                ),
              if (c.refreshedAt != null)
                Text(
                  '최근 가져오기: ${c.refreshedAt!.toLocal().toString().split('.').first}',
                  style: const TextStyle(fontSize: 11),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
