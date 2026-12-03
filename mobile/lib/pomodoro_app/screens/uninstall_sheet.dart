import 'package:flutter/material.dart';

import '../services/app_uninstaller.dart';

Future<void> showUninstallSheet(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const _UninstallSheet(),
    );

class _UninstallSheet extends StatefulWidget {
  const _UninstallSheet();
  @override
  State<_UninstallSheet> createState() => _UninstallSheetState();
}

class _UninstallSheetState extends State<_UninstallSheet> {
  UninstallAudit? _audit;
  String? _error;
  bool _busy = false;

  Future<void> _runAudit() async {
    setState(() {
      _busy = true;
      _error = null;
      _audit = null;
    });
    try {
      final UninstallAudit result = await AppUninstaller.instance.audit();
      if (mounted) setState(() => _audit = result);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    final UninstallAudit? audit = _audit;
    if (audit == null || !audit.ready) return;
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Vintage Pomodoro 제거'),
            content: const Text(
              '앱과 확인된 앱 전용 시작 항목을 제거합니다. 사용자 데이터는 먼저 별도 폴더에 백업하고 모든 파일 해시를 대조합니다. 백업이 완전히 확인되기 전에는 데이터나 설치 파일을 지우지 않습니다. 진행 중인 타이머가 있으면 취소하세요.',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('취소'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('백업 후 제거'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    try {
      final String receipt = await AppUninstaller.instance.startRemoval(
        audit.reportPath,
      );
      if (mounted)
        setState(
          () => _error =
              '제거 작업이 준비됐습니다. 이 창을 닫고 트레이 메뉴에서 앱을 종료하세요. 백업과 제거 결과는 다음 위치에 기록됩니다: $receipt',
        );
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        24,
        24,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('앱 제거', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text(
              '먼저 앱의 실제 설치·시작 항목과 복구 작업을 읽기 전용으로 확인합니다. 사용자 데이터는 백업 및 SHA-256 검증 전까지 유지됩니다.',
            ),
            const SizedBox(height: 16),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null) SelectableText(_error!),
            if (_audit case final UninstallAudit audit) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                audit.ready ? '검토 준비 완료' : '제거 전 해결할 항목이 있습니다',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              for (final String blocker in audit.blockers)
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: Text(blocker),
                ),
              SelectableText('감사 기록: ${audit.reportPath}'),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              children: <Widget>[
                OutlinedButton(
                  onPressed: _busy ? null : _runAudit,
                  child: const Text('상태 다시 확인'),
                ),
                FilledButton(
                  onPressed: _busy || !(_audit?.ready ?? false)
                      ? null
                      : _remove,
                  child: const Text('백업 후 제거 시작'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
