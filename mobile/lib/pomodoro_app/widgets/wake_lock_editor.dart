import 'package:flutter/material.dart';
import '../services/wake_lock_preferences.dart';
import '../services/wake_lock_service.dart';

class WakeLockEditor extends StatefulWidget {
  const WakeLockEditor({super.key, this.preferences});

  final WakeLockPreferences? preferences;

  @override
  State<WakeLockEditor> createState() => _WakeLockEditorState();
}

class _WakeLockEditorState extends State<WakeLockEditor> {
  bool enabled = false;
  int minutes = 120;
  bool cutoffEnabled = false;
  int cutoffMinute = 12 * 60;
  WakeLockPreferences get _preferences =>
      widget.preferences ?? const SettingsWakeLockPreferences();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final on = await _preferences.readEnabled();
    final duration = await _preferences.readDurationMinutes();
    final cutoffOn = await _preferences.readCutoffEnabled();
    final cutoff = await _preferences.readCutoffMinute();
    if (mounted)
      setState(() {
        enabled = on;
        minutes = [30, 60, 120].contains(duration) ? duration : 120;
        cutoffEnabled = cutoffOn;
        cutoffMinute = cutoff.clamp(0, 1439).toInt();
      });
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      SwitchListTile(
        title: const Text('기상 이후 컴퓨터 차단'),
        subtitle: const Text(
          'BlueCloud의 RiseSync 기상 확인 또는 사용자 확인 시각을 따릅니다. 컴퓨터 켜기·기기 활동만으로 기상을 판단하지 않습니다. 수업 30분 전부터 예외이며 긴급 해제를 우선합니다.',
        ),
        value: enabled,
        onChanged: (value) async {
          final beforeEnabled = enabled;
          final beforeMinutes = minutes;
          await _preferences.setEnabled(value);
          await WakeLockService.instance.recordSettingsAudit(
            source: 'local-ui',
            beforeEnabled: beforeEnabled,
            beforeMinutes: beforeMinutes,
            afterEnabled: value,
            afterMinutes: beforeMinutes,
          );
          if (mounted) setState(() => enabled = value);
        },
      ),
      if (enabled)
        ListTile(
          title: const Text('기상 후 차단 시간'),
          trailing: DropdownButton<int>(
            value: minutes,
            items: const [
              DropdownMenuItem(value: 30, child: Text('30분')),
              DropdownMenuItem(value: 60, child: Text('60분')),
              DropdownMenuItem(value: 120, child: Text('120분')),
            ],
            onChanged: (value) async {
              if (value == null) return;
              final beforeEnabled = enabled;
              final beforeMinutes = minutes;
              await _preferences.setDurationMinutes(value);
              await WakeLockService.instance.recordSettingsAudit(
                source: 'local-ui',
                beforeEnabled: beforeEnabled,
                beforeMinutes: beforeMinutes,
                afterEnabled: beforeEnabled,
                afterMinutes: value,
              );
              if (mounted) setState(() => minutes = value);
            },
          ),
        ),
      if (enabled)
        SwitchListTile(
          title: const Text('정오 이후 기상 잠금 해제'),
          subtitle: Text(
            '기상 잠금은 매일 ${_formatMinute(cutoffMinute)}까지입니다. '
            '11시에 일어나면 2시간 대신 1시간만 잠그고, 설정 시각부터는 잠그지 않습니다.',
          ),
          value: cutoffEnabled,
          onChanged: (value) async {
            await _preferences.setCutoffEnabled(value);
            if (mounted) setState(() => cutoffEnabled = value);
          },
        ),
      if (enabled && cutoffEnabled)
        ListTile(
          title: const Text('기상 잠금 종료 시각'),
          subtitle: const Text('이 시각 이후에는 그날 기상 잠금을 적용하지 않습니다.'),
          trailing: Text(_formatMinute(cutoffMinute)),
          onTap: () async {
            final selected = await showTimePicker(
              context: context,
              initialTime: TimeOfDay(
                hour: cutoffMinute ~/ 60,
                minute: cutoffMinute % 60,
              ),
            );
            if (selected == null) return;
            final value = selected.hour * 60 + selected.minute;
            await _preferences.setCutoffMinute(value);
            if (mounted) setState(() => cutoffMinute = value);
          },
        ),
    ],
  );

  String _formatMinute(int value) =>
      '${(value ~/ 60).toString().padLeft(2, '0')}:${(value % 60).toString().padLeft(2, '0')}';
}
