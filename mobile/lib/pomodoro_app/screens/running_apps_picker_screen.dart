import 'dart:async';

import 'package:flutter/material.dart';

import '../services/windows_process_display.dart';
import '../services/windows_process_lister.dart';
import '../services/i18n_service.dart';
import '../theme/vintage_theme.dart';

/// "실행 중인 앱에서 고르기" — 사용자가 정확한 .exe 이름을 몰라도, 지금 켜져 있는
/// 앱/게임 목록에서 체크만 하면 되도록 하는 화면. 6VPN_Image_Blocker의
/// `RunningAppsPickerScreen`과 같은 아이디어를 게임 보상 모드 설정에 맞게 가져옴
/// (Chrome PWA 분리 등 여기엔 필요 없는 부분은 뺌).
///
/// [alreadyChosenExeNames]에 있는 exe는 이미 등록된 항목으로 표시(체크 상태 유지,
/// 취소는 여전히 가능)하고, Done을 누르면 선택된 exe 이름 목록을 반환한다.
class RunningAppsPickerScreen extends StatefulWidget {
  const RunningAppsPickerScreen({super.key, required this.alreadyChosenExeNames});

  final Set<String> alreadyChosenExeNames;

  @override
  State<RunningAppsPickerScreen> createState() => _RunningAppsPickerScreenState();
}

class _RunningAppsPickerScreenState extends State<RunningAppsPickerScreen> {
  final WindowsProcessLister _lister = WindowsProcessLister.instance;
  final TextEditingController _filterCtrl = TextEditingController();

  bool _refreshing = false;
  List<RunningProcessInfo> _items = const <RunningProcessInfo>[];
  late final Set<String> _picked = <String>{...widget.alreadyChosenExeNames};

  @override
  void initState() {
    super.initState();
    _items = _lister.peekCached();
    _refresh(showSpinner: _items.isEmpty);
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool showSpinner = false}) async {
    if (showSpinner) setState(() => _refreshing = true);
    try {
      final List<RunningProcessInfo> got =
          await _lister.refreshAsync().timeout(const Duration(seconds: 12));
      if (!mounted) return;
      setState(() {
        _items = got;
        _refreshing = false;
      });
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _refreshing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(t('목록 불러오기 시간 초과 — 다시 새로고침 해 주세요.',
                'Timed out loading the list — please refresh again.'))),
      );
    }
  }

  void _toggle(String exeName) {
    setState(() {
      if (_picked.contains(exeName)) {
        _picked.remove(exeName);
      } else {
        _picked.add(exeName);
      }
    });
  }

  void _confirm() => Navigator.of(context).pop(_picked.toList());

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final String filter = _filterCtrl.text.trim().toLowerCase();
    final List<RunningProcessInfo> visible = filter.isEmpty
        ? _items
        : _items
            .where((RunningProcessInfo p) =>
                p.exeName.contains(filter) ||
                p.windowTitle.toLowerCase().contains(filter) ||
                WindowsProcessDisplay.friendlyName(p).toLowerCase().contains(filter))
            .toList();

    return Scaffold(
      appBar: AppBar(
        title: Text(t('실행 중인 앱에서 고르기', 'Pick from running apps')),
        actions: <Widget>[
          IconButton(
              tooltip: t('새로 고침', 'Refresh'),
              onPressed: _refresh,
              icon: const Icon(Icons.refresh)),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton.icon(
            onPressed: _picked.isEmpty ? null : _confirm,
            icon: const Icon(Icons.check),
            label: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(
                _picked.isEmpty
                    ? t('선택해 주세요', 'Please select')
                    : t('${_picked.length}개 지정', '${_picked.length} selected'),
                style: const TextStyle(fontSize: 16),
              ),
            ),
          ),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: TextField(
                controller: _filterCtrl,
                decoration: InputDecoration(
                  hintText: t('검색: steam, valorant 등', 'Search: steam, valorant, etc.'),
                  prefixIcon: const Icon(Icons.search),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                t('게임·런처(배틀넷·스팀 등)는 창이 없어도 목록에 자동 표시됩니다.',
                    'Games and launchers (Battle.net, Steam, etc.) show up automatically even without a window.'),
                style: TextStyle(fontSize: 11, color: v.inkSoft, height: 1.35),
              ),
            ),
            if (_refreshing)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(Icons.search_off, size: 48, color: v.inkSoft),
                            const SizedBox(height: 8),
                            Text(
                              _refreshing
                                  ? t('불러오는 중…', 'Loading…')
                                  : t('결과가 없어요', 'No results'),
                              style: TextStyle(color: v.inkSoft),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.separated(
                      itemCount: visible.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (BuildContext ctx, int i) {
                        final RunningProcessInfo p = visible[i];
                        final bool selected = _picked.contains(p.exeName);
                        return CheckboxListTile(
                          value: selected,
                          onChanged: (_) => _toggle(p.exeName),
                          secondary: Icon(p.hasWindow ? Icons.window : Icons.sports_esports),
                          title: Text(
                            WindowsProcessDisplay.friendlyName(p),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            WindowsProcessDisplay.subtitle(p),
                            style: TextStyle(fontSize: 11, color: v.inkSoft),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
