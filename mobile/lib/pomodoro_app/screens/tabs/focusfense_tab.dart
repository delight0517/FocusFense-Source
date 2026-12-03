import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/app_settings_controller.dart';
import '../../services/cloud_account_service.dart';
import '../../services/focusfense_control_service.dart';
import '../../services/i18n_service.dart';
import '../../services/timer_engine.dart';
import '../../theme/vintage_theme.dart';
import '../main_view.dart';

class FocusFenceTab extends ConsumerStatefulWidget {
  const FocusFenceTab({super.key});

  @override
  ConsumerState<FocusFenceTab> createState() => _FocusFenceTabState();
}

class _FocusFenceTabState extends ConsumerState<FocusFenceTab> {
  FocusFenceSnapshot _snap = FocusFenceSnapshot.empty;
  bool _loading = true;
  bool _busy = false;
  String? _statusMsg;
  Timer? _pollTimer;
  final TextEditingController _fbTitleCtrl = TextEditingController();
  final TextEditingController _fbBodyCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _refresh();
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) => _refresh());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _fbTitleCtrl.dispose();
    _fbBodyCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final FocusFenceSnapshot next = await FocusFenceControlService.instance
        .fetchSnapshot();
    if (!mounted) return;
    setState(() {
      _snap = next;
      _loading = false;
    });
  }

  Future<void> _syncNow() async {
    setState(() {
      _busy = true;
      _statusMsg = null;
    });
    try {
      final bool pulled = await CloudAccountService.instance.pullAndApply(
        refreshClassSchedule: true,
      );
      await CloudAccountService.instance.pushNow(force: true);
      await _refresh();
      if (!mounted) return;
      setState(() {
        _statusMsg = pulled
            ? t('Blue Cloud ↔ Mac 동기화 완료', 'Blue Cloud ↔ Mac synced')
            : t('클라우드 최신 상태 확인 완료', 'Cloud state is up to date');
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMsg = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _fmtMinutes(int sec) => '${(sec / 60).floor()}m';

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final VintageColors v = Theme.of(context).extension<VintageColors>()!;
    final TimerState timer = ref.watch(timerEngineProvider);
    final bool isActive = timer.phase != TimerPhase.idle;
    final bool isFocus = timer.phase == TimerPhase.focusRunning;

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          _card(
            v,
            title: t('FocusFence 통합 방패', 'FocusFence Unified Shield'),
            trailing: IconButton(
              icon: const Icon(Icons.refresh, size: 18),
              onPressed: _busy ? null : _refresh,
              tooltip: t('새로고침', 'Refresh'),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      _snap.focusfenseConnected
                          ? Icons.verified_user_outlined
                          : Icons.shield_outlined,
                      color: _snap.focusfenseConnected
                          ? v.focusGreen
                          : v.breakRed,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _snap.focusfenseConnected
                            ? _snap.appBuild
                            : t('FocusFence 연결 대기 중', 'FocusFence Offline'),
                        style: TextStyle(
                          color: v.ink,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _chip(
                      v,
                      t(
                        '보호: ${_snap.protectionEnabled ? "ON" : "OFF"}',
                        'Shield: ${_snap.protectionEnabled ? "ON" : "OFF"}',
                      ),
                      _snap.protectionEnabled ? v.focusGreen : v.breakRed,
                    ),
                    _chip(
                      v,
                      t(
                        '포모도로: ${timer.phase.name}',
                        'Pomodoro: ${timer.phase.name}',
                      ),
                      v.brass2,
                    ),
                    _chip(
                      v,
                      t(
                        '수면/기상 잠금: ${_snap.pomodoroLockActive ? "ACTIVE" : "CLEAR"}',
                        'Night Lock: ${_snap.pomodoroLockActive ? "ACTIVE" : "CLEAR"}',
                      ),
                      _snap.pomodoroLockActive ? v.breakRed : v.inkSoft,
                    ),
                    _chip(
                      v,
                      t(
                        '취침 감속: ${_snap.bedtimeSlowdownActive ? "ON" : "OFF"}',
                        'Bedtime Slowdown: ${_snap.bedtimeSlowdownActive ? "ON" : "OFF"}',
                      ),
                      _snap.bedtimeSlowdownActive ? v.brass2 : v.inkSoft,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed: isActive
                          ? null
                          : () => ref.read(timerEngineProvider.notifier).startFocus(),
                      icon: const Icon(Icons.play_arrow, size: 16),
                      label: Text(t('집중 시작', 'Start Focus')),
                    ),
                    OutlinedButton.icon(
                      onPressed: isActive
                          ? null
                          : () => ref
                              .read(timerEngineProvider.notifier)
                              .startScheduledBreak(300),
                      icon: const Icon(Icons.coffee_outlined, size: 16),
                      label: Text(t('휴식', 'Break')),
                    ),
                    if (isActive)
                      OutlinedButton.icon(
                        onPressed: timer.manualActionsProtected
                            ? null
                            : () {
                                final TimerEngine n =
                                    ref.read(timerEngineProvider.notifier);
                                if (timer.isPaused) {
                                  if (isFocus) {
                                    n.resumeFocus();
                                  } else {
                                    n.resumeBreak();
                                  }
                                } else {
                                  if (isFocus) {
                                    n.pauseFocus();
                                  } else {
                                    n.pauseBreak();
                                  }
                                }
                              },
                        icon: Icon(
                          timer.isPaused ? Icons.play_arrow : Icons.pause,
                          size: 16,
                        ),
                        label: Text(
                          timer.isPaused ? t('재개', 'Resume') : t('일시정지', 'Pause'),
                        ),
                      ),
                    if (isActive)
                      OutlinedButton.icon(
                        onPressed: timer.manualActionsProtected
                            ? null
                            : () => ref
                                .read(timerEngineProvider.notifier)
                                .stopToIdle(suppressAutoStart: true),
                        icon: const Icon(Icons.stop, size: 16),
                        label: Text(t('정지', 'Stop')),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    t('성인 사이트 차단', 'Block Adult Sites'),
                    style: TextStyle(color: v.ink, fontSize: 13),
                  ),
                  value: _snap.adultSitesBlocked,
                  onChanged: (_loading || !_snap.focusfenseConnected || _busy)
                      ? null
                      : (bool val) async {
                          setState(() => _busy = true);
                          await FocusFenceControlService.instance
                              .setAdultSitesBlocked(val);
                          await _refresh();
                          if (mounted) setState(() => _busy = false);
                        },
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('브라우저 제어 (3F 기본 허용)', 'Browser Control (3F Allowed)'),
            child: _snap.browserSwitches.isEmpty
                ? Text(
                    t(
                      'FocusFence에서 브라우저 상태를 불러오는 중...',
                      'Loading browser switches...',
                    ),
                    style: TextStyle(color: v.inkSoft, fontSize: 12),
                  )
                : Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _snap.browserSwitches.entries.map((
                      MapEntry<String, bool> entry,
                    ) {
                      return FilterChip(
                        label: Text(entry.key.toUpperCase()),
                        selected: entry.value,
                        onSelected: (_busy || !_snap.focusfenseConnected)
                            ? null
                            : (bool next) async {
                                setState(() => _busy = true);
                                await FocusFenceControlService.instance
                                    .setBrowserAllowed(entry.key, next);
                                await _refresh();
                                if (mounted) setState(() => _busy = false);
                              },
                      );
                    }).toList(),
                  ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('AI 사용량 & 예외 상태', 'AI Usage & Exemption'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  t(
                    '일일 AI 사용: ${_fmtMinutes(_snap.aiDailyUsedSec)} / ${_fmtMinutes(_snap.aiDailyLimitSec)}   ·   버스트: ${_fmtMinutes(_snap.aiBurstUsedSec)} / ${_fmtMinutes(_snap.aiBurstLimitSec)}',
                    'Daily AI: ${_fmtMinutes(_snap.aiDailyUsedSec)} / ${_fmtMinutes(_snap.aiDailyLimitSec)}   ·   Burst: ${_fmtMinutes(_snap.aiBurstUsedSec)} / ${_fmtMinutes(_snap.aiBurstLimitSec)}',
                  ),
                  style: TextStyle(color: v.ink, fontSize: 13),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _chip(
                      v,
                      'StarDesk 예외: ${_snap.aiStarDeskExempt ? "ON" : "OFF"}',
                      _snap.aiStarDeskExempt ? v.brass2 : v.inkSoft,
                    ),
                    _chip(
                      v,
                      '수업 예외: ${_snap.aiClassExempt ? "ON" : "OFF"}',
                      _snap.aiClassExempt ? v.focusGreen : v.inkSoft,
                    ),
                    _chip(
                      v,
                      '한도 초과: ${_snap.aiOverLimit ? "YES" : "NO"}',
                      _snap.aiOverLimit ? v.breakRed : v.focusGreen,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('Blue Cloud & Mac 통합 동기화', 'Blue Cloud & Mac Sync'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '${t("계정", "Account")}: ${CloudAccountService.instance.username ?? t("미로그인", "Signed out")}',
                  style: TextStyle(color: v.ink, fontSize: 13),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _chip(
                      v,
                      'Detox: ${_snap.detoxSynced ? "SYNCED" : "WAIT"}',
                      _snap.detoxSynced ? v.focusGreen : v.inkSoft,
                    ),
                    _chip(
                      v,
                      'Mac FF: ${_fmtMinutes(_snap.macFfDailySec)}',
                      v.brass2,
                    ),
                  ],
                ),
                if (_statusMsg != null) ...<Widget>[
                  const SizedBox(height: 6),
                  Text(
                    _statusMsg!,
                    style: TextStyle(color: v.brass2, fontSize: 12),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed: _busy ? null : _syncNow,
                      icon: const Icon(Icons.sync, size: 16),
                      label: Text(t('지금 Mac · 클라우드 동기화', 'Sync Mac & Cloud Now')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              await showCloudAccountDialog(context);
                              if (mounted) await _refresh();
                            },
                      icon: const Icon(Icons.person_add_alt_1, size: 16),
                      label: Text(
                        CloudAccountService.instance.isLoggedIn
                            ? t('Blue Cloud 계정 관리', 'Manage Blue Cloud')
                            : t('Blue Cloud 로그인 / 회원가입', 'Blue Cloud Sign In / Sign Up'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('확장 플러그인 & 원클릭 업데이트', 'Extensions & One-Click Updates'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _chip(
                      v,
                      'AI Router: ${_snap.aiRouterRunning ? "RUNNING" : (_snap.aiRouterInstalled ? "READY" : "NOT INSTALLED")}',
                      _snap.aiRouterRunning ? v.focusGreen : v.brass2,
                    ),
                    _chip(
                      v,
                      '3F Browser: ${_snap.threeFBrowserInstalled ? "INSTALLED" : "NOT INSTALLED"}',
                      _snap.threeFBrowserInstalled ? v.focusGreen : v.inkSoft,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() => _busy = true);
                              final String msg = await FocusFenceControlService
                                  .instance
                                  .startAiRouterPlugin();
                              await _refresh();
                              if (mounted) {
                                setState(() {
                                  _statusMsg = msg;
                                  _busy = false;
                                });
                              }
                            },
                      icon: const Icon(Icons.hub_outlined, size: 16),
                      label: Text(t('AI Router 플러그인 시작', 'Start AI Router')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() {
                                _busy = true;
                                _statusMsg = t(
                                  'GitHub에서 3F Browser 최신 릴리즈 확인·업데이트 중...',
                                  'Checking & updating 3F Browser from GitHub...',
                                );
                              });
                              final String msg = await FocusFenceControlService
                                  .instance
                                  .installOrUpdate3FBrowser();
                              await _refresh();
                              if (mounted) {
                                setState(() {
                                  _statusMsg = msg;
                                  _busy = false;
                                });
                              }
                            },
                      icon: const Icon(Icons.public, size: 16),
                      label: Text(t('3F 브라우저 최신 설치·업데이트', 'Install/Update 3F')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() {
                                _busy = true;
                                _statusMsg = t(
                                  'GitHub FocusFense 최신 버전 확인 중...',
                                  'Checking FocusFense latest release...',
                                );
                              });
                              final GithubReleaseInfo? rel =
                                  await FocusFenceControlService.instance
                                      .fetchLatestRelease(
                                        'delight0517/FocusFense-Downloads',
                                        tagPrefix: 'windows-v',
                                      );
                              if (rel != null && rel.downloadUrl != null) {
                                final String path =
                                    await FocusFenceControlService.instance
                                        .downloadGithubAssetToTemp(
                                          rel.downloadUrl!,
                                          rel.assetName ?? 'FocusFense-update.zip',
                                        );
                                await Process.start('explorer.exe', <String>[
                                  '/select,$path',
                                ]);
                                if (mounted) {
                                  setState(() {
                                    _statusMsg =
                                        '최신 버전(${rel.tagName}) 다운로드 완료: $path';
                                  });
                                }
                              } else if (mounted) {
                                setState(() {
                                  _statusMsg = t(
                                    '최신 릴리즈 확인 실패',
                                    'No release found',
                                  );
                                });
                              }
                              if (mounted) setState(() => _busy = false);
                            },
                      icon: const Icon(Icons.system_update_alt, size: 16),
                      label: Text(t('FF 원클릭 업데이트', 'One-Click Update FF')),
                    ),
                    TextButton.icon(
                      onPressed: () => launchUrl(
                        Uri.parse('https://github.com/delight0517/FocusFense-Source'),
                      ),
                      icon: const Icon(Icons.code, size: 16),
                      label: Text(t('오픈소스 GitHub', 'Open Source')),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('Clean Uninstaller (모든 차단 리셋)', 'Clean Reset Uninstaller'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  t(
                    '브라우저 차단, 성인 차단, 빠른 차단을 모두 깔끔하게 해제하고 초기 상태로 되돌립니다.',
                    'Cleanly removes browser, adult-site, and quick blocks to reset everything.',
                  ),
                  style: TextStyle(color: v.inkSoft, fontSize: 12),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: v.breakRed),
                  onPressed: _busy
                      ? null
                      : () async {
                          final bool? ok = await showDialog<bool>(
                            context: context,
                            builder: (BuildContext ctx) => AlertDialog(
                              title: Text(t('모든 차단 리셋', 'Clean Reset All Blocks')),
                              content: Text(
                                t(
                                  '브라우저 차단과 성인/빠른 차단을 모두 해제할까요?',
                                  'Remove all active browser and site blocks?',
                                ),
                              ),
                              actions: <Widget>[
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: Text(t('취소', 'Cancel')),
                                ),
                                ElevatedButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: Text(t('리셋 실행', 'Reset')),
                                ),
                              ],
                            ),
                          );
                          if (ok != true) return;
                          setState(() => _busy = true);
                          final String msg = await FocusFenceControlService
                              .instance
                              .cleanResetAllBlocks();
                          await _refresh();
                          if (mounted) {
                            setState(() {
                              _statusMsg = msg;
                              _busy = false;
                            });
                          }
                        },
                  icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                  label: Text(t('모든 차단 깔끔 리셋', 'Clean Reset All Blocks')),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('FOR AI 피드백 보내기', 'Send Feedback to FOR AI'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: _fbTitleCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: t('피드백 제목 (선택)', 'Feedback title (optional)'),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _fbBodyCtrl,
                  maxLines: 2,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: t(
                      '개선할 점이나 버그를 적으면 FOR AI로 바로 전달됩니다.',
                      'Describe feedback or bug to send directly to FOR AI.',
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() => _busy = true);
                              final String msg = await FocusFenceControlService
                                  .instance
                                  .sendFeedbackToForAi(
                                    _fbTitleCtrl.text,
                                    _fbBodyCtrl.text,
                                  );
                              if (mounted) {
                                setState(() {
                                  _statusMsg = msg;
                                  _busy = false;
                                });
                                if (msg.contains('등록')) {
                                  _fbTitleCtrl.clear();
                                  _fbBodyCtrl.clear();
                                }
                              }
                            },
                      icon: const Icon(Icons.send_outlined, size: 16),
                      label: Text(t('FOR AI로 전송', 'Send to FOR AI')),
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF5865F2),
                        foregroundColor: Colors.white,
                      ),
                      onPressed: () => launchUrl(
                        Uri.parse('https://discord.gg/Ks78BjAhKK'),
                        mode: LaunchMode.externalApplication,
                      ),
                      icon: const Icon(Icons.forum, size: 16),
                      label: Text(
                        t(
                          'Discord 커뮤니티 참여 (피드백/버그)',
                          'Join Discord Community',
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _card(
            v,
            title: t('친구에게 공유하기 & 다운로드 링크', 'Share with Friends & Links'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  t(
                    '버튼 한 번으로 다운로드 페이지, 디스코드 초대 링크, 전체 초대 메시지를 복사해 친구에게 보낼 수 있습니다.',
                    'Copy the download page, Discord invite, or a ready-to-send message for friends in one click.',
                  ),
                  style: TextStyle(color: v.inkSoft, fontSize: 12),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    ElevatedButton.icon(
                      onPressed: () => _copyShareText(
                        'FocusFence × Pomodoro (무료 오픈소스 집중·뽀모도로·AI·3F 브라우저)\n'
                            '• 공식 웹사이트: https://delight0517.github.io/FocusFense-Downloads/\n'
                            '• Windows 다운로드: https://github.com/delight0517/FocusFense-Downloads/releases/latest\n'
                            '• Discord 커뮤니티: https://discord.gg/Ks78BjAhKK',
                        t('전체 초대 메시지가 복사되었습니다!', 'Full invite message copied!'),
                      ),
                      icon: const Icon(Icons.share, size: 16),
                      label: Text(t('초대 메시지 한번에 복사', 'Copy Full Invite')),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _copyShareText(
                        'https://github.com/delight0517/FocusFense-Downloads/releases/latest',
                        t('다운로드 링크가 복사되었습니다!', 'Download link copied!'),
                      ),
                      icon: const Icon(Icons.download_outlined, size: 16),
                      label: Text(t('다운로드 링크 복사', 'Copy Download Link')),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _copyShareText(
                        'https://discord.gg/Ks78BjAhKK',
                        t('Discord 초대 링크가 복사되었습니다!', 'Discord invite copied!'),
                      ),
                      icon: const Icon(Icons.link, size: 16),
                      label: Text(t('디스코드 링크 복사', 'Copy Discord Invite')),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => launchUrl(
                        Uri.parse('https://delight0517.github.io/FocusFense-Downloads/'),
                        mode: LaunchMode.externalApplication,
                      ),
                      icon: const Icon(Icons.public, size: 16),
                      label: Text(t('공식 웹사이트 열기', 'Open Website')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyShareText(String text, String toast) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(toast), duration: const Duration(seconds: 2)),
    );
  }

  Widget _card(
    VintageColors v, {
    required String title,
    required Widget child,
    Widget? trailing,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: v.paper,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: v.ink,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }

  Widget _chip(VintageColors v, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
