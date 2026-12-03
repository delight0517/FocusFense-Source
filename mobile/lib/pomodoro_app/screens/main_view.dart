import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_settings_controller.dart';
import '../services/app_update_service.dart';
import '../services/cloud_account_service.dart';
import '../services/i18n_service.dart';
import '../services/idle_hide_controller.dart';
import '../services/settings_navigation_controller.dart';
import '../services/timer_engine.dart';
import '../utils/forced_lock_ring_style.dart';
import '../services/ui_usage_service.dart';
import '../services/usage_tracker_engine.dart';
import '../services/window_mode_controller.dart';
import '../theme/adaptive_emphasis.dart';
import '../theme/vintage_theme.dart';
import '../widgets/pinned_shortcut_row.dart';
import '../widgets/progress_ring.dart';
import 'tabs/diagnostics_tab.dart';
import 'tabs/ai_chat_tab.dart';
import 'tabs/focusfense_tab.dart';
import 'tabs/log_tab.dart';
import 'tabs/settings_tab.dart';
import 'tabs/stats_tab.dart';
import 'tabs/timer_tab.dart';

/// Adaptive Usage-Based UI: main tab strip is a scope of its own
/// ("main_tabs") — see usage_tracker_engine.dart / Adaptive_Usage_UI_Blueprint.md.
/// TabController + TabBarView stay a plain fixed-length/fixed-index
/// structure (untouched, no churn risk); only the HEADER row is adaptive —
/// it reorders/resizes/collapses these pills, each still just calling
/// `_tabController.animateTo(_kTabIndexById[id])` under the hood.
const List<_TabSpec> _kTabSpecs = <_TabSpec>[
  _TabSpec('timer', '타이머', 'Timer', Icons.timer_outlined),
  _TabSpec('ai-chat', 'AI 채팅', 'AI Chat', Icons.auto_awesome_outlined),
  _TabSpec('log', '오늘/로그', 'Today/Log', Icons.list_alt_outlined),
  _TabSpec('stats', '통계', 'Stats', Icons.bar_chart_outlined),
  _TabSpec('settings', '설정', 'Settings', Icons.settings_outlined),
  _TabSpec('diagnostics', '진단', 'Diagnostics', Icons.bug_report_outlined),
];
final List<_TabSpec> _kVisibleTabSpecs = _kTabSpecs;
final Map<String, int> _kTabIndexById = <String, int>{
  for (int i = 0; i < _kTabSpecs.length; i++) _kTabSpecs[i].id: i,
};

final ValueNotifier<bool> aiChatTabVisible = ValueNotifier<bool>(false);

class _TabSpec {
  const _TabSpec(
    this.id,
    this.labelKo,
    this.labelEn,
    this.icon,
  );
  final String id;
  final String labelKo;
  final String labelEn;
  final IconData icon;
  String get label => t(labelKo, labelEn);
}

const AdaptiveScopeConfig _kMainTabsConfig = AdaptiveScopeConfig(
  neverCollapseIds: <String>{'focusfense', 'timer', 'ai-chat'},
  kind: UsageKind.tab,
);
const ScopeSpec _kMainTabsScope = ScopeSpec('main_tabs', _kMainTabsConfig);

/// Normal titled resizable window with the timer as its primary tab, plus
/// AI chat and settings. Internal log, stats, and diagnostics pages remain
/// available to app workflows but are omitted from user navigation.
class MainView extends ConsumerStatefulWidget {
  const MainView({super.key});

  static bool isAiChatVisible(BuildContext context) =>
      context.findAncestorStateOfType<_MainViewState>()?.isAiChatVisible ??
      false;

  @override
  ConsumerState<MainView> createState() => _MainViewState();
}

class _MainViewState extends ConsumerState<MainView>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(
    length: _kTabSpecs.length,
    vsync: this,
  )..addListener(_onTabControllerTick);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref
          .read(usageScopeProviderFamily(_kMainTabsScope).notifier)
          .setLiveIds(_kVisibleTabSpecs.map((_TabSpec s) => s.id).toList());
    });
  }

  void _onTabControllerTick() {
    if (!mounted) return;
    // Rebuild the adaptive header on every index change so its "selected"
    // highlight follows the controller (order/index and header order can
    // legitimately diverge from tap to tap as scores shift).
    setState(() {});
    if (_tabController.indexIsChanging) return;
    final String id = _kTabSpecs[_tabController.index].id;
    aiChatTabVisible.value = id == 'ai-chat';
    ref
        .read(usageScopeProviderFamily(_kMainTabsScope).notifier)
        .recordVisit(id);
  }

  /// Whether the main window is showing a workflow that should remain
  /// available while the user briefly switches to another app.
  bool get isAiChatVisible => _tabController.index == _kTabIndexById['ai-chat'];

  @override
  void dispose() {
    aiChatTabVisible.value = false;
    _tabController.removeListener(_onTabControllerTick);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final v = context.vintage;
    final TimerState timer = ref.watch(timerEngineProvider);
    final TierResult mainTabsTier = ref.watch(
      usageScopeProviderFamily(_kMainTabsScope),
    );

    // 타이머 탭의 잠금-설명 팝오버(설정으로 이동 탭)가 쏘는 요청 — 설정 탭(index 3)으로
    // 전환만 여기서 담당하고, 그 안에서 어느 섹션을 열지/스크롤할지는 SettingsTab
    // 자신이 같은 provider를 듣고 처리한다 (settings_navigation_controller.dart).
    ref.listen<String?>(settingsSectionRequestProvider, (
      String? prev,
      String? next,
    ) {
      if (next != null) _tabController.animateTo(_kTabIndexById['settings']!);
    });

    return Scaffold(
      backgroundColor: v.bg,
      body: SafeArea(
        child: Listener(
          // Any tap anywhere in the main window counts as "user
          // interaction" for the idle-auto-hide clock (see
          // IdleHideController) without needing to instrument every leaf
          // widget individually.
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => IdleHideController.instance.recordInteraction(),
          child: Column(
            children: <Widget>[
              _header(v, timer),
              PinnedShortcutRow(
                scope: _kMainTabsScope.scope,
                config: _kMainTabsConfig,
                specsById: <String, PinnedShortcutSpec>{
                  for (final _TabSpec s in _kVisibleTabSpecs)
                    s.id: PinnedShortcutSpec(
                      id: s.id,
                      label: s.label,
                      icon: s.icon,
                    ),
                },
                onSelect: (String id) =>
                    _tabController.animateTo(_kTabIndexById[id]!),
              ),
              _AdaptiveTabHeader(
                v: v,
                tier: mainTabsTier,
                controller: _tabController,
                onOpenSchedule: () {
                  ref.read(settingsSectionRequestProvider.notifier).state =
                      '타이머 & 목표';
                  _tabController.animateTo(_kTabIndexById['settings']!);
                },
              ),
              Divider(height: 1, color: v.rule),
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: const <Widget>[
                    TimerTab(),
                    AiChatTab(),
                    LogTab(),
                    StatsTab(),
                    SettingsTab(),
                    DiagnosticsTab(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Slim status strip. Kept intentionally free of long dynamic text runs
  /// (previously the phase/time/today summary lived here in one Text and
  /// overflowed the Row horizontally, then wrapped and overflowed
  /// vertically too, on the default main-window width) — the live ring +
  /// countdown now live in the big dial on the 타이머 tab instead.
  Widget _header(VintageColors v, TimerState timer) {
    final bool manualStop = ref
        .read(timerEngineProvider.notifier)
        .autoStartSuppressed;
    final String phaseLabel = switch (timer.phase) {
      TimerPhase.idle =>
        manualStop
            ? t('중지됨 · 직접 시작', 'Stopped · start manually')
            : t('대기 중', 'Idle'),
      TimerPhase.focusRunning => t('집중 중', 'Focusing'),
      TimerPhase.breakRunning => t('휴식 중', 'On break'),
    };
    final ringStyle = ForcedLockRingStyle.forTimer(timer, v);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      decoration: BoxDecoration(
        color: v.paper,
        border: Border(bottom: BorderSide(color: v.rule)),
      ),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 32,
            height: 32,
            child: ProgressRing(
              progress: timer.phase == TimerPhase.idle ? 0 : timer.progress,
              trackColor: v.rule,
              progressColor: ringStyle.color,
              progressColorEnd: ringStyle.endColor,
              strokeWidth: 4,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              t('빈티지 뽀모도로', 'Vintage Pomodoro'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: context.vintageSerifFont,
                fontFamilyFallback: kSerifFallback,
                fontWeight: FontWeight.bold,
                fontSize: 16,
                color: v.ink,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            phaseLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: v.inkSoft, fontSize: 12),
          ),
          const SizedBox(width: 10),
          const _CloudAccountButton(),
          _UpdateButton(timerIsIdle: timer.phase == TimerPhase.idle),
          // Explicit, separate from the title bar's own minimize button
          // (which stays intercepted to widget mode — see main.dart) — a
          // real minimize-to-taskbar and a full hide-to-tray, as distinct
          // deliberate options per user request.
          Tooltip(
            message: t('최소화 (작업 표시줄로)', 'Minimize (to taskbar)'),
            child: IconButton(
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.remove, size: 18, color: v.inkSoft),
              onPressed: () =>
                  ref.read(windowModeProvider.notifier).minimizeToTaskbar(),
            ),
          ),
          Tooltip(
            // TODO.md ("최소화 동작 개선"): 완전 숨김은 세션이 진행 중일 때
            // 실수로 타이머를 통째로 안 보이게 만들 위험이 있어 대기 중일
            // 때만 허용 — 진행 중에는 버튼을 비활성화(회색)해 왜 안 눌리는지
            // 툴팁으로 알려줌.
            message: timer.phase == TimerPhase.idle
                ? t('숨기기 (트레이로, 위젯도 안 보임)', 'Hide (to tray, widget hidden too)')
                : t(
                    '진행 중인 세션이 있을 때는 숨길 수 없어요 (위젯으로만 최소화됩니다)',
                    "Can't hide while a session is running (only minimizes to widget)",
                  ),
            child: IconButton(
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.visibility_off_outlined,
                size: 16,
                color: timer.phase == TimerPhase.idle
                    ? v.inkSoft
                    : v.inkSoft.withValues(alpha: 0.3),
              ),
              onPressed: timer.phase == TimerPhase.idle
                  ? () => ref.read(windowModeProvider.notifier).hideToTray()
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// Top-right update indicator (2026-08-05 user request: "오른쪽 상단에 ...
/// 버튼이 있어서 업뎃 가능하게") — replaces the old full-width [UpdateBanner]
/// that lived buried inside the 타이머 tab's content; this sits in the
/// shared header so it's visible from every tab. Shows nothing when there's
/// nothing to do, an amber "restart to update" icon when a build already
/// exists on disk, or a brass "rebuild" icon (this session's self-rebuilder)
/// when `lib/` has edits newer than the running build.
class _UpdateButton extends ConsumerWidget {
  const _UpdateButton({required this.timerIsIdle});
  final bool timerIsIdle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    final AppUpdateState update = ref.watch(appUpdateProvider);

    if (update.rebuilding) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 6),
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (!update.available && !update.sourceChanged)
      return const SizedBox.shrink();

    final bool canApplyVerifiedUpdateDuringSession = update.available;
    final String tooltip = !timerIsIdle && canApplyVerifiedUpdateDuringSession
        ? t(
            '진행 중인 세션과 잠금 상태를 저장한 뒤 업데이트하고 복구합니다',
            'Save the running session and lock state, update, then restore them',
          )
        : !timerIsIdle
        ? t(
            '집중/휴식이 끝나면 적용할 수 있어요',
            'You can apply this once the focus/break session ends',
          )
        : update.available
        ? t('새 빌드가 있습니다 — 눌러서 재시작', 'A new build is ready — tap to restart')
        : t(
            '코드가 수정됐습니다 — 눌러서 다시 빌드 (약 20~30초)',
            'Code has changed — tap to rebuild (about 20-30s)',
          );

    return Tooltip(
      message: tooltip,
      child: IconButton(
        visualDensity: VisualDensity.compact,
        icon: Icon(
          update.available
              ? Icons.system_update_alt
              : Icons.build_circle_outlined,
          size: 18,
          color: timerIsIdle || canApplyVerifiedUpdateDuringSession
              ? (update.available ? Colors.orange : v.brass2)
              : v.inkSoft.withValues(alpha: 0.4),
        ),
        onPressed: timerIsIdle || canApplyVerifiedUpdateDuringSession
            ? () => _handleTap(context, ref)
            : null,
      ),
    );
  }

  Future<void> _handleTap(BuildContext context, WidgetRef ref) async {
    final AppUpdateState update = ref.read(appUpdateProvider);
    final bool restoreRunningSession = !timerIsIdle && update.available;
    if (restoreRunningSession) {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(t('세션을 보존해 업데이트', 'Update and restore this session')),
          content: Text(
            t(
              '현재 타이머와 잠금 기한을 저장합니다. 앱을 교체하는 동안 잠금이 잠시 해제될 수 있고, 새 앱이 타이머와 잠금을 복구한 뒤에만 업데이트 완료로 표시됩니다.',
              'The timer and lock deadlines will be saved. Enforcement may briefly release while the app is replaced; the update is reported complete only after the new app restores the timer and locks.',
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(t('취소', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(t('저장 후 업데이트', 'Save and update')),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }
    final UpdateApplyResult result = update.available
        ? await ref
              .read(appUpdateProvider.notifier)
              .applyUpdateAndRestart(
                timerIsIdle: timerIsIdle || restoreRunningSession,
              )
        : await ref
              .read(appUpdateProvider.notifier)
              .rebuildAndRestart(timerIsIdle: timerIsIdle);
    // A successful apply/rebuild kills this process from the outside
    // (exit(0) or the build script's Stop-Process) — this only runs on a
    // failure/blocked path.
    if (!context.mounted || result.ok) return;
    final String message = switch (result.blockedReason) {
      UpdateApplyBlockedReason.timerRunning => t(
        '진행 중인 세션이 있어 적용할 수 없어요',
        "Can't apply while a session is running",
      ),
      UpdateApplyBlockedReason.lockActive => t(
        '잠금이 활성 상태라 잠금을 유지하기 위해 재시작을 미뤘어요',
        'Update deferred to preserve the active lock',
      ),
      UpdateApplyBlockedReason.syncInFlight => t(
        '동기화가 진행 중이라 잠시 후 다시 시도해 주세요',
        'Sync is in progress — please try again shortly',
      ),
      UpdateApplyBlockedReason.launchFailed => t(
        '적용에 실패했어요 — 로그를 확인해 주세요',
        'Apply failed — please check the logs',
      ),
      _ => t('지금은 적용할 수 없어요', "Can't apply right now"),
    };
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Top-right cloud-account button (2026-08-22 user request: "오른쪽 상단에
/// 클라우드 계정 로그인 가능하게") — outline icon when logged out, filled icon
/// (tinted red on a sync error) once logged in. Tapping opens
/// [_CloudAccountDialog] either way — login form, or account status +
/// logout once already signed in. See CloudAccountService's doc for what
/// "동기화" means here (push this app's stats to a shared account slot other
/// apps, e.g. ReportHubApp on iPhone, can read).
class _CloudAccountButton extends StatefulWidget {
  const _CloudAccountButton();

  @override
  State<_CloudAccountButton> createState() => _CloudAccountButtonState();
}

class _CloudAccountButtonState extends State<_CloudAccountButton> {
  late final StreamSubscription<void> _sub;

  @override
  void initState() {
    super.initState();
    _sub = CloudAccountService.instance.changes.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final CloudAccountService account = CloudAccountService.instance;
    final bool loggedIn = account.isLoggedIn;
    final bool hasError = loggedIn && account.lastError != null;

    final String tooltip = !loggedIn
        ? t(
            '클라우드 계정 로그인 (아이폰 등 다른 기기와 동기화)',
            'Cloud account login (sync with iPhone and other devices)',
          )
        : hasError
        ? t(
            '클라우드 동기화 오류: ${account.lastError}',
            'Cloud sync error: ${account.lastError}',
          )
        : t(
            '클라우드 계정: ${account.username}',
            'Cloud account: ${account.username}',
          );

    return Tooltip(
      message: tooltip,
      child: IconButton(
        visualDensity: VisualDensity.compact,
        icon: Icon(
          loggedIn ? Icons.cloud_done_outlined : Icons.cloud_outlined,
          size: 18,
          color: hasError
              ? Colors.redAccent
              : (loggedIn ? v.brass2 : v.inkSoft),
        ),
        onPressed: () => showDialog<void>(
          context: context,
          builder: (_) => const _CloudAccountDialog(),
        ),
      ),
    );
  }
}

Future<void> showCloudAccountDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext context) => const _CloudAccountDialog(),
  );
}

class _CloudAccountDialog extends StatefulWidget {
  const _CloudAccountDialog();

  @override
  State<_CloudAccountDialog> createState() => _CloudAccountDialogState();
}

class _CloudAccountDialogState extends State<_CloudAccountDialog> {
  final TextEditingController _username = TextEditingController();
  final TextEditingController _pin = TextEditingController();
  final TextEditingController _pinConfirm = TextEditingController();
  bool _isSignUp = false;
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _pin.dispose();
    _pinConfirm.dispose();
    super.dispose();
  }

  Future<void> _submitAuth() async {
    final String u = _username.text.trim();
    final String p = _pin.text.trim();
    if (u.isEmpty || p.isEmpty) {
      setState(() => _error = t('아이디와 비밀번호를 입력해 주세요.', 'Enter username and password.'));
      return;
    }
    if (_isSignUp) {
      if (p.length < 4) {
        setState(() => _error = t('비밀번호는 4자 이상이어야 합니다.', 'Password must be at least 4 characters.'));
        return;
      }
      if (p != _pinConfirm.text.trim()) {
        setState(() => _error = t('비밀번호가 일치하지 않습니다.', 'Passwords do not match.'));
        return;
      }
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final bool ok = _isSignUp
        ? await CloudAccountService.instance.signup(u, p)
        : await CloudAccountService.instance.login(u, p);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _submitting = false;
      _error =
          CloudAccountService.instance.lastError ??
          (_isSignUp ? t('회원가입에 실패했어요', 'Sign up failed') : t('로그인에 실패했어요', 'Login failed'));
    });
  }

  // Opens the system browser for the Google consent screen (see
  // GoogleSignInDesktopService) — can take a while (the user has to
  // actually pick an account/approve in the browser), so this dialog stays
  // open with a spinner rather than blocking the whole app.
  Future<void> _submitGoogleLogin() async {
    setState(() {
      _submitting = true;
      _error = null;
    });
    final bool ok = await CloudAccountService.instance.loginWithGoogle();
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _submitting = false;
      _error =
          CloudAccountService.instance.lastError ??
          t('구글 로그인에 실패했어요', 'Google login failed');
    });
  }

  @override
  Widget build(BuildContext context) {
    final CloudAccountService account = CloudAccountService.instance;
    if (account.isLoggedIn) {
      return AlertDialog(
        title: Text(t('클라우드 계정', 'Cloud Account')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                t(
                  '${account.username}로 로그인됨',
                  'Logged in as ${account.username}',
                ),
              ),
              const SizedBox(height: 8),
              Text(
                account.lastSyncedAt != null
                    ? t(
                        '마지막 동기화: ${account.lastSyncedAt}',
                        'Last synced: ${account.lastSyncedAt}',
                      )
                    : t('아직 동기화되지 않음', 'Not synced yet'),
                style: const TextStyle(fontSize: 12),
              ),
              if (account.lastError != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  t('오류: ${account.lastError}', 'Error: ${account.lastError}'),
                  style: const TextStyle(fontSize: 12, color: Colors.redAccent),
                ),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => CloudAccountService.instance.pushNow(),
            child: Text(t('지금 동기화', 'Sync now')),
          ),
          TextButton(
            onPressed: () async {
              await CloudAccountService.instance.logout();
              if (context.mounted) Navigator.of(context).pop();
            },
            child: Text(t('로그아웃', 'Log out')),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(t('닫기', 'Close')),
          ),
        ],
      );
    }

    return AlertDialog(
      title: Text(
        _isSignUp
            ? t('Blue Cloud 회원가입', 'Blue Cloud Sign Up')
            : t('Blue Cloud 로그인', 'Blue Cloud Login'),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SegmentedButton<bool>(
              segments: <ButtonSegment<bool>>[
                ButtonSegment<bool>(
                  value: false,
                  label: Text(t('로그인', 'Log in')),
                ),
                ButtonSegment<bool>(
                  value: true,
                  label: Text(t('회원가입', 'Sign up')),
                ),
              ],
              selected: <bool>{_isSignUp},
              onSelectionChanged: _submitting
                  ? null
                  : (Set<bool> next) {
                      setState(() {
                        _isSignUp = next.first;
                        _error = null;
                      });
                    },
            ),
            const SizedBox(height: 12),
            Text(
              _isSignUp
                  ? t(
                      '새 Blue Cloud(브레인와이어) 계정을 만들고 Mac/iOS/Detox와 바로 동기화하세요.',
                      'Create a new Blue Cloud (brainwire) account to sync across Mac/iOS/Detox.',
                    )
                  : t(
                      '브레인와이어(블루클라우드) 계정으로 로그인 — Mac/iOS 포모도로와 같은 '
                          '계정을 쓰면 서로 동기화됩니다.',
                      'Log in with your brainwire (blue-cloud) account — the same account '
                          'used on Mac/iOS syncs with this one.',
                    ),
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _username,
              decoration: InputDecoration(
                labelText: _isSignUp
                    ? t('새 아이디 (영문/숫자 권장)', 'New username')
                    : t('아이디 또는 이메일', 'Username or email'),
              ),
            ),
            TextField(
              controller: _pin,
              decoration: InputDecoration(labelText: t('비밀번호', 'Password')),
              obscureText: true,
            ),
            if (_isSignUp)
              TextField(
                controller: _pinConfirm,
                decoration: InputDecoration(
                  labelText: t('비밀번호 확인', 'Confirm password'),
                ),
                obscureText: true,
              ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: Colors.redAccent),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                const Expanded(child: Divider()),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    t('또는', 'or'),
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
                const Expanded(child: Divider()),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _submitting ? null : _submitGoogleLogin,
              icon: const Icon(Icons.g_mobiledata, size: 22),
              label: Text(
                t(
                  'Google로 로그인 / 가입 (브라우저 열림)',
                  'Sign in / up with Google (opens browser)',
                ),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(t('취소', 'Cancel')),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submitAuth,
          child: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(_isSignUp ? t('회원가입 후 연결', 'Sign up') : t('로그인', 'Log in')),
        ),
      ],
    );
  }
}

/// The adaptive replacement for the plain `TabBar` header: pills reordered
/// by usage score, resized per emphasis step, with rarely-used tabs tucked
/// into a trailing "더보기 ▾" popup — but always driving the SAME fixed
/// TabController by its fixed index (see `_kTabIndexById`), so
/// TabController/TabBarView identity is never disturbed by reordering.
class _AdaptiveTabHeader extends StatelessWidget {
  const _AdaptiveTabHeader({
    required this.v,
    required this.tier,
    required this.controller,
    required this.onOpenSchedule,
  });

  final VintageColors v;
  final TierResult tier;
  final TabController controller;
  final VoidCallback onOpenSchedule;

  @override
  Widget build(BuildContext context) {
    // Fallback to declared order while the engine's first async load is
    // still in flight (TierResult.empty) so tabs are never blank.
    final List<String> orderIds = tier.normalOrderedIds.isNotEmpty
        ? tier.normalOrderedIds
        : _kVisibleTabSpecs.map((_TabSpec s) => s.id).toList();
    final Map<String, _TabSpec> byId = <String, _TabSpec>{
      for (final _TabSpec s in _kVisibleTabSpecs) s.id: s,
    };

    final List<Widget> pills = <Widget>[];
    for (final String id in orderIds) {
      final _TabSpec? spec = byId[id];
      if (spec == null) continue;
      final int step = tier.emphasisStepById[id] ?? 0;
      final bool selected = _kTabIndexById[id] == controller.index;
      pills.add(
        _TabPill(
          v: v,
          spec: spec,
          step: step,
          selected: selected,
          onTap: () => controller.animateTo(_kTabIndexById[id]!),
        ),
      );
      if (id == 'timer') {
        pills.add(
          _TabPill(
            v: v,
            spec: const _TabSpec(
              'schedule-action',
              '일정',
              'Schedule',
              Icons.calendar_month_outlined,
            ),
            step: 0,
            selected: false,
            onTap: onOpenSchedule,
          ),
        );
      }
    }

    final List<_TabSpec> collapsed = tier.collapsedIds
        .map((String id) => byId[id])
        .whereType<_TabSpec>()
        .toList();
    if (collapsed.isNotEmpty) {
      pills.add(_MoreTabsPill(v: v, specs: collapsed, controller: controller));
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(children: pills),
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    required this.v,
    required this.spec,
    required this.step,
    required this.selected,
    required this.onTap,
  });

  final VintageColors v;
  final _TabSpec spec;
  final int step;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color color = selected ? v.brass2 : v.inkSoft;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeInOut,
          padding: EdgeInsets.symmetric(
            horizontal: 10 + VintageEmphasis.paddingDelta(step),
            vertical: 8,
          ),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? v.brass : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                spec.icon,
                size: VintageEmphasis.iconSize(15, step),
                color: color,
              ),
              const SizedBox(width: 6),
              Text(
                spec.label,
                style: TextStyle(
                  fontSize: VintageEmphasis.fontSize(13, step),
                  fontWeight: selected
                      ? VintageEmphasis.weightFor(step)
                      : FontWeight.normal,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MoreTabsPill extends StatelessWidget {
  const _MoreTabsPill({
    required this.v,
    required this.specs,
    required this.controller,
  });

  final VintageColors v;
  final List<_TabSpec> specs;
  final TabController controller;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: PopupMenuButton<String>(
        tooltip: t(
          '자주 안 쓰는 탭 (${specs.length})',
          'Less-used tabs (${specs.length})',
        ),
        onSelected: (String id) => controller.animateTo(_kTabIndexById[id]!),
        itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
          for (final _TabSpec s in specs)
            PopupMenuItem<String>(
              value: s.id,
              child: Row(
                children: <Widget>[
                  Icon(s.icon, size: 15, color: v.inkSoft),
                  const SizedBox(width: 8),
                  Text(s.label),
                ],
              ),
            ),
        ],
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                t('더보기', 'More'),
                style: TextStyle(fontSize: 13, color: v.inkSoft),
              ),
              Icon(Icons.expand_more, size: 16, color: v.inkSoft),
            ],
          ),
        ),
      ),
    );
  }
}
