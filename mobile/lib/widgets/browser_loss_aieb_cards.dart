import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../screens/usage_limits_screen.dart';
import '../services/ai_account_router_client.dart';
import '../services/bundled_companion_service.dart';
import '../services/chatgpt_plan_service.dart';
import '../theme/app_colors.dart';

/// Card on the home screen showing bundled 3F Browser status, today's web time
/// lost, and one-tap daily caps to stop time leaks immediately.
class BrowserLossManagerCard extends StatefulWidget {
  const BrowserLossManagerCard({super.key});

  @override
  State<BrowserLossManagerCard> createState() => _BrowserLossManagerCardState();
}

class _BrowserLossManagerCardState extends State<BrowserLossManagerCard> {
  final BundledCompanionService _service = BundledCompanionService.instance;
  BrowserLossSummary? _summary;
  String? _browserExe;
  bool _busy = false;

  static const List<(String label, String host, int minutes)> _presets =
      <(String, String, int)>[
        ('유튜브 30분', 'youtube.com', 30),
        ('유튜브 60분', 'youtube.com', 60),
        ('인스타 20분', 'instagram.com', 20),
        ('웹툰 20분', 'comic.naver.com', 20),
        ('트위치 30분', 'twitch.tv', 30),
        ('X(트위터) 20분', 'x.com', 20),
      ];

  @override
  void initState() {
    super.initState();
    _service.addListener(_reload);
    unawaited(_reload());
  }

  @override
  void dispose() {
    _service.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    final String? exe = await _service.find3fBrowserExecutable();
    final BrowserLossSummary summary = await _service.loadBrowserLossSummary();
    if (!mounted) return;
    setState(() {
      _browserExe = exe;
      _summary = summary;
    });
  }

  String _fmtMinutes(int sec) {
    final int m = sec ~/ 60;
    final int h = m ~/ 60;
    final int remM = m % 60;
    if (h > 0) return '$h시간 $remM분';
    return '$m분';
  }

  Future<void> _openBrowser() async {
    final bool ok = await _service.launch3fBrowser();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? '3F Browser를 실행했습니다. FocusFence와 사용 시간이 실시간 연동됩니다.'
              : '패키지 내 3F Browser 실행 파일을 찾지 못했습니다. 인스톨러로 3F Browser 패키지를 설치해 주세요.',
        ),
      ),
    );
  }

  Future<void> _applyPreset(String label, String host, int minutes) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _service.applyQuickWebBudget(
        host: host,
        label: host,
        dailyMinutes: minutes,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$label 제한 적용 완료 ($host 하루 $minutes분)')),
      );
      await _reload();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('시간 제한 적용 실패: $e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showCustomSiteDialog() async {
    final TextEditingController hostCtrl = TextEditingController();
    int minutes = 30;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setSt) => AlertDialog(
          title: const Text('브라우저 사이트 일일 시간 제한'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                controller: hostCtrl,
                decoration: const InputDecoration(
                  labelText: '도메인 (예: reddit.com, shorts, naver.com)',
                  hintText: 'youtube.com',
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: <Widget>[
                  Expanded(child: Text('하루 허용 시간: $minutes분')),
                  IconButton(
                    onPressed: minutes > 5
                        ? () => setSt(() => minutes = (minutes - 5).clamp(5, 180))
                        : null,
                    icon: const Icon(Icons.remove_circle_outline),
                  ),
                  IconButton(
                    onPressed: minutes < 180
                        ? () => setSt(() => minutes = (minutes + 5).clamp(5, 180))
                        : null,
                    icon: const Icon(Icons.add_circle_outline),
                  ),
                ],
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('적용'),
            ),
          ],
        ),
      ),
    );
    final String host = hostCtrl.text.trim();
    hostCtrl.dispose();
    if (ok == true && host.isNotEmpty) {
      await _applyPreset(host, host, minutes);
    }
  }

  @override
  Widget build(BuildContext context) {
    final BrowserLossSummary? summary = _summary;
    final int totalSec = summary?.trackedWebTotalSec ?? 0;
    final List<BrowserLossItem> items = summary?.items ?? const <BrowserLossItem>[];

    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: AppColors.accent.withValues(alpha: 0.28)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: AppColors.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.public,
                    color: AppColors.accent,
                    size: 21,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '3F Browser · 브라우저 소실 시간 관리',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        _browserExe != null
                            ? '3F Browser 패키지 연동됨 · 오늘 웹/앱 소실: ${_fmtMinutes(totalSec)}'
                            : '오늘 웹/앱 사용 합계: ${_fmtMinutes(totalSec)} · 원클릭 한도로 낭비 차단',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                if (Platform.isWindows)
                  FilledButton.icon(
                    onPressed: _openBrowser,
                    icon: const Icon(Icons.open_in_browser, size: 18),
                    label: const Text('3F 브라우저 열기'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                ..._presets.map(
                  ((String label, String host, int min) preset) => ActionChip(
                    avatar: const Icon(Icons.timer_outlined, size: 15),
                    label: Text(preset.$1),
                    onPressed: _busy
                        ? null
                        : () => _applyPreset(preset.$1, preset.$2, preset.$3),
                  ),
                ),
                ActionChip(
                  avatar: const Icon(Icons.add_circle_outline, size: 15),
                  label: const Text('직접 사이트 제한 추가'),
                  onPressed: _busy ? null : _showCustomSiteDialog,
                ),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => const UsageLimitsScreen(),
                      ),
                    ).then((_) => _reload());
                  },
                  icon: const Icon(Icons.tune, size: 15),
                  label: const Text('전체 시간제한 상세'),
                ),
              ],
            ),
            if (items.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Divider(height: 1, color: Colors.grey.shade200),
              const SizedBox(height: 10),
              ...items.take(5).map((BrowserLossItem item) {
                final String subtitle = item.hasLimit
                    ? '${_fmtMinutes(item.usedSec)} / 한도 ${_fmtMinutes(item.limitSec)}'
                    : '오늘 ${_fmtMinutes(item.usedSec)} (한도 미설정)';
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              item.label,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          Text(
                            subtitle,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: item.exceeded
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: item.exceeded
                                  ? Colors.red.shade700
                                  : AppColors.muted,
                            ),
                          ),
                        ],
                      ),
                      if (item.hasLimit) ...<Widget>[
                        const SizedBox(height: 4),
                        Container(
                          height: 6,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: Colors.grey.shade200,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: item.ratio,
                            child: Container(
                              decoration: BoxDecoration(
                                color: item.exceeded
                                    ? Colors.red.shade600
                                    : AppColors.accent,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              }),
            ],
          ],
        ),
      ),
    );
  }
}

/// Companion recommendation and book-settings card for AI Educational Book (AIEB).
class AiebCompanionCard extends StatefulWidget {
  const AiebCompanionCard({super.key});

  @override
  State<AiebCompanionCard> createState() => _AiebCompanionCardState();
}

class _AiebCompanionCardState extends State<AiebCompanionCard> {
  final BundledCompanionService _service = BundledCompanionService.instance;
  AiebBookSettings _settings = const AiebBookSettings();
  String? _aiebExe;
  bool _routerConnected = false;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final String? exe = await _service.findAiebExecutable();
    final AiebBookSettings loaded = await _service.loadBookSettings();
    final AiRouterConnection routerConn =
        ChatGptPlanService.instance.currentRouterConnection;
    if (!mounted) return;
    setState(() {
      _aiebExe = exe;
      _settings = loaded;
      _routerConnected = routerConn == AiRouterConnection.connected;
    });
  }

  Future<void> _updateSettings(AiebBookSettings next) async {
    setState(() => _settings = next);
    await _service.saveBookSettings(next);
  }

  Widget _stepperRow({
    required String label,
    required String valueText,
    required VoidCallback onMinus,
    required VoidCallback onPlus,
  }) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFE4D6C5)),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF6E5A49),
                    ),
                  ),
                  Text(
                    valueText,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF181512),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              onPressed: onMinus,
              icon: const Icon(Icons.remove_circle_outline, size: 18),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              onPressed: onPlus,
              icon: const Icon(Icons.add_circle_outline, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool installed = _aiebExe != null;
    return Card(
      elevation: 0,
      color: const Color(0xFFFAF6F0),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xFFD4884E), width: 1.1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: const Color(0xFF181512),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.menu_book_rounded,
                    color: Color(0xFFD4884E),
                    size: 21,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'AIEB (AI Educational Book) · 글쓰기 & 책 설정',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: const Color(0xFF181512),
                        ),
                      ),
                      Text(
                        installed
                            ? '설치 확인됨 · 기왕 집중해서 쓰는 노트/책, 여기서 바로 AIEB로 글 쓰고 책 설정을 관리하세요!'
                            : '추천 노트/책 앱 · 글 쓰고 책 읽고 싶을 때 무료 AIEB를 바로 받아서 함께 쓰세요!',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: const Color(0xFF6E5A49),
                        ),
                      ),
                    ],
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: () => setState(() => _expanded = !_expanded),
                  icon: Icon(
                    _expanded ? Icons.expand_less : Icons.tune,
                    size: 16,
                  ),
                  label: Text(_expanded ? '접기' : '책 설정'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                if (installed)
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF181512),
                      foregroundColor: const Color(0xFFF5EFE6),
                    ),
                    onPressed: () async {
                      await _service.launchAieb();
                    },
                    icon: const Icon(Icons.edit_note, size: 18),
                    label: const Text('AIEB 열어서 글 쓰기'),
                  )
                else
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFD4884E),
                      foregroundColor: const Color(0xFF181512),
                    ),
                    onPressed: () => _service.openAiebDownloadPage(),
                    icon: const Icon(Icons.download, size: 18),
                    label: const Text('AIEB 무료 다운로드'),
                  ),
                OutlinedButton.icon(
                  onPressed: () =>
                      _service.openAiebDownloadPage(releases: true),
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('최신 릴리즈(GitHub)'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _service.openBookWorkspaceFolder(),
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: const Text('내 책 폴더 열기'),
                ),
                ActionChip(
                  avatar: Icon(
                    _routerConnected ? Icons.hub : Icons.hub_outlined,
                    size: 16,
                  ),
                  label: Text(
                    _routerConnected
                        ? 'AI Router 연결됨'
                        : 'AI Router 연결하기',
                  ),
                  onPressed: () async {
                    await ChatGptPlanService.startLocalRouter();
                    final state =
                        await ChatGptPlanService.instance.connectRouter();
                    if (!mounted) return;
                    setState(() {
                      _routerConnected = state == AiRouterConnection.connected;
                    });
                  },
                ),
              ],
            ),
            if (_expanded) ...<Widget>[
              const SizedBox(height: 14),
              const Divider(height: 1, color: Color(0xFFE4D6C5)),
              const SizedBox(height: 12),
              Text(
                '책 설정 (집필 · 독서 집중 연동)',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: const Color(0xFF181512),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  ChoiceChip(
                    label: const Text('글쓰기 / 노트'),
                    selected: _settings.preferredMode == 'write',
                    onSelected: (_) => _updateSettings(
                      _settings.copyWith(preferredMode: 'write'),
                    ),
                  ),
                  ChoiceChip(
                    label: const Text('독서 / 학습'),
                    selected: _settings.preferredMode == 'read',
                    onSelected: (_) => _updateSettings(
                      _settings.copyWith(preferredMode: 'read'),
                    ),
                  ),
                  ChoiceChip(
                    label: const Text('함께 사용'),
                    selected: _settings.preferredMode == 'both',
                    onSelected: (_) => _updateSettings(
                      _settings.copyWith(preferredMode: 'both'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  _stepperRow(
                    label: '하루 목표 시간',
                    valueText: '${_settings.dailyWritingGoalMinutes}분',
                    onMinus: () => _updateSettings(
                      _settings.copyWith(
                        dailyWritingGoalMinutes:
                            (_settings.dailyWritingGoalMinutes - 15).clamp(15, 240),
                      ),
                    ),
                    onPlus: () => _updateSettings(
                      _settings.copyWith(
                        dailyWritingGoalMinutes:
                            (_settings.dailyWritingGoalMinutes + 15).clamp(15, 240),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  _stepperRow(
                    label: '하루 목표 분량',
                    valueText: '${_settings.dailyReadingGoalPages}페이지',
                    onMinus: () => _updateSettings(
                      _settings.copyWith(
                        dailyReadingGoalPages:
                            (_settings.dailyReadingGoalPages - 5).clamp(5, 150),
                      ),
                    ),
                    onPlus: () => _updateSettings(
                      _settings.copyWith(
                        dailyReadingGoalPages:
                            (_settings.dailyReadingGoalPages + 5).clamp(5, 150),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('집중 차단 중에도 AIEB 글쓰기/노트 항상 허용'),
                value: _settings.exemptDuringFocus,
                onChanged: (bool? v) => _updateSettings(
                  _settings.copyWith(exemptDuringFocus: v ?? true),
                ),
              ),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('내장 포모도로 집중 타이머와 책 목표 연동'),
                value: _settings.autoLinkPomodoro,
                onChanged: (bool? v) => _updateSettings(
                  _settings.copyWith(autoLinkPomodoro: v ?? true),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
