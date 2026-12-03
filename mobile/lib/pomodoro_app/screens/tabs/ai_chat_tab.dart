import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/app_settings_controller.dart';
import '../../services/ai_chat_provider.dart';
import '../../services/ai_chat_storage.dart';
import '../../services/ai_router_chat_adapter.dart';
import '../../services/cloud_account_service.dart';
import '../../../services/ff_agent_context_reader.dart';
import '../../services/focusfense_control_service.dart';
import '../../services/settings_service.dart';
import '../../services/timer_engine.dart';
import '../../widgets/ai_router_connect_button.dart';
import '../../models/ai_schedule_draft.dart';
import '../../models/ai_schedule_edit_draft.dart';
import '../../models/duration_override_rule.dart';
import '../../models/lock_exception_intent.dart';
import '../../services/duration_override_service.dart';
import '../../services/i18n_service.dart';
import '../../services/lock_exception_parser.dart';
import '../../services/lock_exception_service.dart';
import '../../services/module_update_guard.dart';
import '../../theme/vintage_theme.dart';
import '../../widgets/ai_chat_feedback_button.dart';

class AiChatTab extends ConsumerStatefulWidget {
  const AiChatTab({
    super.key,
    this.provider,
    this.storage,
    this.providerLoader,
    this.scheduleLoader,
  });

  /// Optional adapter seam for isolated UI tests and future provider modules.
  final AiChatAdapter? provider;
  final Future<AiChatAdapter> Function()? providerLoader;
  final AiChatStorage? storage;
  final Future<List<DurationOverrideRule>> Function()? scheduleLoader;

  @override
  ConsumerState<AiChatTab> createState() => _AiChatTabState();
}

class _AiChatTabState extends ConsumerState<AiChatTab> {
  static const String _historyKey = 'ai_chat_local_history_v1';
  static const String _modelKey = 'ai_chat_selected_model_v2';
  static const String _draftKey = 'ai_chat_composer_draft_v1';
  late AiChatAdapter _provider;
  late final AiChatStorage _storage;
  late bool _ownsProvider;
  bool _refreshing = false;
  bool _connecting = false;
  int _refreshEpoch = 0;
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final List<Map<String, String>> _messages = <Map<String, String>>[];
  final Map<int, List<String>> _thoughtTraceByIndex = <int, List<String>>{};
  final List<String> _thinkingSteps = <String>[];
  DateTime? _thinkingStartedAt;
  Timer? _thinkingTimer;
  String? _selectedModel;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  List<DurationOverrideRule> _scheduleRules = const <DurationOverrideRule>[];
  Timer? _draftDebounce;
  Future<void> _draftWrites = Future<void>.value();
  int _draftRevision = 0;
  ModuleUpdateLease? _draftLease;

  @override
  void initState() {
    super.initState();
    _ownsProvider = widget.provider == null;
    _provider = widget.provider ?? RouterAiChatAdapter.unavailable();
    _storage = widget.storage ?? const SettingsAiChatStorage();
    _initialize();
  }

  Future<void> _initialize() async {
    final String? rawHistory = await _storage.getString(_historyKey);
final String? savedModel = (await _storage.getString(_modelKey)) ?? (await _storage.getString('ai_chat_ollama_model_v1'));
    final String? savedDraft = await _storage.getString(_draftKey);
    final List<DurationOverrideRule> schedules =
        await (widget.scheduleLoader ??
            DurationOverrideService.readRulesStatic)();
    if (!mounted) return;
    _scheduleRules = schedules;
    if (savedDraft != null && savedDraft.isNotEmpty) {
      _input.value = TextEditingValue(
        text: savedDraft,
        selection: TextSelection.collapsed(offset: savedDraft.length),
      );
    }
    if (rawHistory != null) {
      try {
        final Object? parsed = jsonDecode(rawHistory);
        if (parsed is List) {
          _messages.addAll(
            parsed
                .whereType<Map>()
                .map(
                  (Map row) => <String, String>{
                    'role': '${row['role'] ?? ''}',
                    'content': '${row['content'] ?? ''}',
                  },
                )
                .where(
                  (Map<String, String> row) =>
                      (row['role'] == 'user' || row['role'] == 'assistant') &&
                      row['content']!.isNotEmpty,
                )
                .take(100),
          );
        }
      } catch (_) {
        _error = t(
          '저장된 대화 기록을 읽지 못했습니다.',
          'Saved chat history could not be read.',
        );
      }
    }
    await _refresh(savedModel: savedModel);
    if (mounted) setState(() => _loading = false);
  }

  bool get _busy => _sending || _connecting || _refreshing;

  Future<void> _refresh({String? savedModel}) async {
    if (_busy) return;
    final int epoch = ++_refreshEpoch;
    setState(() => _refreshing = true);
    try {
      if (_ownsProvider && _provider is RouterAiChatAdapter && (_provider as RouterAiChatAdapter).endpoint == null) {
        final AiChatAdapter next = await (widget.providerLoader?.call() ?? RouterAiChatAdapter.fromLocalService());
        if (!mounted || epoch != _refreshEpoch) {
          if (next is RouterAiChatAdapter && !identical(next, _provider)) next.close();
          return;
        }
        final AiChatAdapter old = _provider;
        _provider = next;
        if (old is RouterAiChatAdapter && !identical(old, next)) old.close();
      }
      await _provider.refresh();
      if (!mounted || epoch != _refreshEpoch) return;
      final List<String> models = _provider.models;
      setState(() {
        _selectedModel = models.contains(_selectedModel)
            ? _selectedModel
            : models.contains(savedModel)
                ? savedModel
                : models.firstOrNull;
        _error = _provider.available
            ? null
            : t(
                'AI Router를 실행하고 계정을 연결해 주세요.',
                'Start AI Router and connect an account.',
              );
      });
    } catch (e) {
      if (mounted && epoch == _refreshEpoch) {
        setState(() => _error = t('연결 오류가 발생했습니다.', 'Connection error occurred.'));
      }
    } finally {
      if (mounted && epoch == _refreshEpoch) {
        setState(() => _refreshing = false);
      }
    }
  }

  Future<void> _saveHistory() async {
    await _storage.setString(_historyKey, jsonEncode(_messages));
  }

  void _queueComposerDraftSave(String value) {
    final int revision = ++_draftRevision;
    _draftDebounce?.cancel();
    _draftLease ??= ModuleUpdateGuard.instance.acquire('ai-chat-draft');
    _draftDebounce = Timer(const Duration(milliseconds: 300), () {
      unawaited(
        _writeComposerDraft(revision, value).catchError((Object error) {
          if (mounted) {
            setState(
              () => _error = t(
                '초안을 저장하지 못했습니다. 업데이트는 저장을 마칠 때까지 대기합니다: $error',
                'Could not save the draft. Updates will wait until it is saved: $error',
              ),
            );
          }
        }),
      );
    });
  }

  Future<void> _writeComposerDraft(int revision, String value) {
    _draftWrites = _draftWrites.catchError((Object _) {}).then((_) async {
      if (revision != _draftRevision) return;
      await _storage.setString(_draftKey, value);
      if (revision == _draftRevision) {
        _draftLease?.release();
        _draftLease = null;
      }
    });
    return _draftWrites;
  }

  Future<void> _flushComposerDraft(String value) async {
    _draftDebounce?.cancel();
    _draftDebounce = null;
    final int revision = ++_draftRevision;
    _draftLease ??= ModuleUpdateGuard.instance.acquire('ai-chat-draft');
    await _writeComposerDraft(revision, value);
  }

  Future<void> _send() async {
    final String prompt = _input.text.trim();
    final String? model = _selectedModel;
    if (prompt.isEmpty || _busy) return;
    final LockExceptionIntent? lockException =
        _isExplicitLockExceptionCommand(prompt)
        ? LockExceptionParser.parse(prompt)
        : null;
    if (lockException != null) {
      await _sendLockException(prompt, lockException);
      return;
    }
    if (!_provider.available || model == null) {
      setState(
        () => _error = t(
          '연결된 AI 계정을 선택해 주세요.',
          'Choose a connected AI account.',
        ),
      );
      return;
    }
    _input.clear();
    setState(() {
      _error = null;
      _sending = true;
      _messages.add(<String, String>{'role': 'user', 'content': prompt});
    });
    try {
      await _flushComposerDraft('');
      _startThinking(
        t('🔍 질문 의도와 대화 맥락 파악 중...', '🔍 Understanding your request...'),
      );
      await ModuleUpdateGuard.instance.runGuarded<void>(
        'ai-chat-turn',
        () async {
          await _saveHistory();
          final String systemPrompt = await _buildControlSystemPrompt(
            userPrompt: prompt,
          );
          final String modelDisplay = _provider is RouterAiChatAdapter
              ? (_provider as RouterAiChatAdapter).modelLabel(model)
              : model;
          _pushThinkingStep(
            t(
              '🧠 $modelDisplay 모델로 추론 및 답변 생성 중...',
              '🧠 Thinking and drafting reply with $modelDisplay...',
            ),
          );
          final List<Map<String, String>> requestMessages = <Map<String, String>>[
            <String, String>{'role': 'system', 'content': systemPrompt},
            ..._messages,
          ];
          final String rawReply = await _provider.send(
            model: model,
            messages: requestMessages,
          );
          _pushThinkingStep(
            t('⚙️ FocusFence 제어 명령 확인 중...', '⚙️ Checking FocusFence actions...'),
          );
          final String reply = await _executeFfActionsFromReply(rawReply);
          if (!mounted) return;
          final List<String> traceCopy = List<String>.from(_thinkingSteps);
          setState(() {
            final int nextIdx = _messages.length;
            _messages.add(<String, String>{
              'role': 'assistant',
              'content': reply,
            });
            if (traceCopy.isNotEmpty) {
              _thoughtTraceByIndex[nextIdx] = traceCopy;
            }
          });
          await _saveHistory();
        },
      );
      _scrollToEnd();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = t(
            'AI 요청을 완료하지 못했습니다: $error',
            'The AI request failed: $error',
          ),
        );
      }
    } finally {
      _stopThinking();
      if (mounted) setState(() => _sending = false);
    }
  }

  bool _isExplicitLockExceptionCommand(String prompt) {
    final bool mentionsLock = RegExp(r'(잠금|잠그|락|브레이크)').hasMatch(prompt);
    final bool requestsException = RegExp(
      r'(예외|해제|풀어|풀기|잠그지|허용|비활성)',
    ).hasMatch(prompt);
    return mentionsLock && requestsException;
  }

  void _startThinking(String firstStep) {
    _thinkingTimer?.cancel();
    if (mounted) {
      setState(() {
        _thinkingStartedAt = DateTime.now();
        _thinkingSteps
          ..clear()
          ..add(firstStep);
      });
    }
    _thinkingTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (mounted && _sending) setState(() {});
    });
    _scrollToEnd();
  }

  void _pushThinkingStep(String step) {
    if (!mounted) return;
    setState(() {
      if (_thinkingSteps.isEmpty || _thinkingSteps.last != step) {
        _thinkingSteps.add(step);
      }
    });
    _scrollToEnd();
  }

  void _stopThinking() {
    _thinkingTimer?.cancel();
    _thinkingTimer = null;
    if (mounted) {
      setState(() {
        _thinkingStartedAt = null;
        _thinkingSteps.clear();
      });
    }
  }

  Future<String> _buildControlSystemPrompt({String? userPrompt}) async {
    _pushThinkingStep(
      t(
        '⏱️ 포모도로 타이머 및 FocusFence 차단 상태 읽는 중...',
        '⏱️ Reading Pomodoro timer and FocusFence guard state...',
      ),
    );
    final TimerState timer = ref.read(timerEngineProvider);
    final int remainingSec = (timer.totalSec - timer.elapsedSec).clamp(0, timer.totalSec);
    final int focusMinutes = (await SettingsService.instance.getInt(SettingsService.kFocusDurationSec, 1500)) ~/ 60;
    final int breakMinutes = (await SettingsService.instance.getInt(SettingsService.kBreakDurationSec, 300)) ~/ 60;
    final FocusFenceSnapshot snap = await FocusFenceControlService.instance.fetchSnapshot();
    final String cloudUser = CloudAccountService.instance.username ?? 'signed_out';

    _pushThinkingStep(
      t(
        '📋 FocusFence 스케줄·허용/차단 규칙 읽는 중...',
        '📋 Reading FocusFence schedules and block rules...',
      ),
    );
    final List<FfScheduleSummary> schedules =
        await FfAgentContextReader.instance.readSchedules();

    _pushThinkingStep(
      t(
        '🪟 현재 PC에 열려 있는 창·실행 중인 앱 확인 중...',
        '🪟 Scanning open PC windows and running apps...',
      ),
    );
    final List<FfAppEntry> runningApps =
        await FfAgentContextReader.instance.readRunningApps();

    _pushThinkingStep(
      t(
        '💻 내 PC에 설치된 앱 목록 확인 중...',
        '💻 Checking installed PC applications...',
      ),
    );
    final List<FfAppEntry> installedApps =
        await FfAgentContextReader.instance.readInstalledApps();

    final String pcContext = FfAgentContextReader.instance.formatSnapshotForPrompt(
      FfAgentContextSnapshot(
        schedules: schedules,
        runningApps: runningApps,
        installedApps: installedApps,
      ),
      userMessage: userPrompt,
    );
    _pushThinkingStep(
      t(
        '✓ 스캔 완료: 스케줄 ${schedules.length}개 · 실행 앱 ${runningApps.length}개 · 설치 앱 ${installedApps.length}개',
        '✓ Scan ready: ${schedules.length} schedules · ${runningApps.length} open · ${installedApps.length} installed',
      ),
    );

    return 'You are the FocusFence x Pomodoro AI Assistant embedded in the Windows desktop app (Mini OnlyChat capability). '
        'You can read the user\'s FocusFence schedules, live open PC windows/running processes, and installed PC apps, '
        'and you can directly control FocusFence & Pomodoro when requested.\n'
        'Current runtime state: timerPhase=${timer.phase.name}, remainingSec=$remainingSec, isPaused=${timer.isPaused}, '
        'focusMinutes=$focusMinutes, breakMinutes=$breakMinutes, '
        'ffConnected=${snap.focusfenseConnected}, adultSitesBlocked=${snap.adultSitesBlocked}, '
        'browserSwitches=${jsonEncode(snap.browserSwitches)}, aiDailyUsedSec=${snap.aiDailyUsedSec}, '
        'aiDailyLimitSec=${snap.aiDailyLimitSec}, aiRouterRunning=${snap.aiRouterRunning}, '
        'blueCloudUser=$cloudUser.\n\n'
        '$pcContext\n\n'
        'CRITICAL GROUNDING RULES:\n'
        '1. When answering questions about what schedules exist, what apps are open/running, what apps are installed, '
        'what program belongs to a title, or whether something is blocked, answer STRICTLY from the live data above.\n'
        '2. Mention exact schedule names, exe names (e.g. League of Legends -> LeagueClient.exe), and window titles when helpful.\n'
        '3. If the user asks to block/limit an app schedule in FocusFence, mention they can apply it immediately in FocusFence Schedule Chat, '
        'OR if they ask to toggle timer / browser allow / adult block / reset / sync / router right here, append action tags:\n'
        '[[FF_ACTION:{"action":"timer.start_focus","args":{}}]]\n'
        'Supported actions:\n'
        '- timer.start_focus | timer.pause | timer.resume | timer.skip_break | timer.stop\n'
        '- timer.set_durations {"focusMinutes": int, "breakMinutes": int}\n'
        '- ff.set_browser {"browser": "chrome|edge|firefox|aside|whale", "allow": bool}\n'
        '- ff.set_adult_block {"blocked": bool}\n'
        '- ff.clean_reset {}\n'
        '- ff.sync_cloud {}\n'
        '- ff.start_ai_router {}\n'
        '- ff.open_discord {}\n'
        'Only emit [[FF_ACTION:...]] when the user actually asks to perform one of those supported actions.';
  }

  Future<String> _executeFfActionsFromReply(String rawReply) async {
    final RegExp tagPattern = RegExp(r'\[\[FF_ACTION:(\{.*?\})\]\]', dotAll: true);
    final Iterable<RegExpMatch> matches = tagPattern.allMatches(rawReply);
    if (matches.isEmpty) return rawReply;

    final List<String> logs = <String>[];
    final TimerEngine timerCtrl = ref.read(timerEngineProvider.notifier);

    for (final RegExpMatch m in matches) {
      final String? jsonText = m.group(1);
      if (jsonText == null) continue;
      try {
        final Object? decoded = jsonDecode(jsonText);
        if (decoded is! Map) continue;
        final String action = '${decoded['action'] ?? ''}';
        final Map<String, Object?> args = (decoded['args'] is Map)
            ? (decoded['args'] as Map).cast<String, Object?>()
            : const <String, Object?>{};

        switch (action) {
          case 'timer.start_focus':
            await timerCtrl.startFocus();
            logs.add(t('집중 타이머 시작', 'Started focus timer'));
          case 'timer.pause':
            await timerCtrl.pauseBreak();
            logs.add(t('휴식 타이머 일시정지', 'Paused break timer'));
          case 'timer.resume':
            await timerCtrl.resumeBreak();
            logs.add(t('휴식 타이머 재개', 'Resumed break timer'));
          case 'timer.skip_break':
            await timerCtrl.skipBreak();
            logs.add(t('휴식 건너뛰기', 'Skipped break'));
          case 'timer.stop':
            await timerCtrl.stopToIdle();
            logs.add(t('타이머 정지', 'Stopped timer'));
          case 'timer.set_durations':
            final int curF = (await SettingsService.instance.getInt(SettingsService.kFocusDurationSec, 1500)) ~/ 60;
            final int curB = (await SettingsService.instance.getInt(SettingsService.kBreakDurationSec, 300)) ~/ 60;
            final int fMin = (args['focusMinutes'] as num?)?.toInt().clamp(1, 240) ?? curF;
            final int bMin = (args['breakMinutes'] as num?)?.toInt().clamp(1, 120) ?? curB;
            await SettingsService.instance.setInt(SettingsService.kFocusDurationSec, fMin * 60);
            await SettingsService.instance.setInt(SettingsService.kBreakDurationSec, bMin * 60);
            CloudAccountService.instance.schedulePush();
            logs.add(t('집중 $fMin분 / 휴식 $bMin분 설정', 'Set ${fMin}m focus / ${bMin}m break'));
          case 'ff.set_browser':
            final String browser = '${args['browser'] ?? 'chrome'}';
            final bool allow = args['allow'] == true;
            await FocusFenceControlService.instance.setBrowserAllowed(browser, allow);
            logs.add('$browser ${allow ? t("허용", "allowed") : t("차단", "blocked")}');
          case 'ff.set_adult_block':
            final bool blocked = args['blocked'] != false;
            await FocusFenceControlService.instance.setAdultSitesBlocked(blocked);
            logs.add(t('성인 차단 ${blocked ? "ON" : "OFF"}', 'Adult block ${blocked ? "ON" : "OFF"}'));
          case 'ff.clean_reset':
            final String msg = await FocusFenceControlService.instance.cleanResetAllBlocks();
            logs.add(msg);
          case 'ff.sync_cloud':
            await CloudAccountService.instance.pullAndApply(refreshClassSchedule: true);
            await CloudAccountService.instance.pushNow(force: true);
            logs.add(t('Blue Cloud 동기화 완료', 'Blue Cloud synced'));
          case 'ff.start_ai_router':
            final String msg = await FocusFenceControlService.instance.startAiRouterPlugin();
            logs.add(msg);
          case 'ff.open_discord':
            await launchUrl(
              Uri.parse('https://discord.gg/Ks78BjAhKK'),
              mode: LaunchMode.externalApplication,
            );
            logs.add(t('Discord 커뮤니티 열기', 'Opened Discord community'));
        }
      } catch (e) {
        logs.add('Action error: $e');
      }
    }

    final String cleaned = rawReply.replaceAll(tagPattern, '').trim();
    if (logs.isEmpty) return cleaned;
    return '$cleaned\n\n✅ ${logs.join(' · ')}';
  }

  Future<void> _loginWithChatGpt() async {
    if (_busy) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await FocusFenceControlService.instance.startAiRouterPlugin();
      if (_provider is! RouterAiChatAdapter || (_provider as RouterAiChatAdapter).endpoint == null) {
        final AiChatAdapter next = await RouterAiChatAdapter.fromLocalService();
        if (mounted && next is RouterAiChatAdapter) {
          _provider = next;
        }
      }
      if (_provider is! RouterAiChatAdapter) {
        throw Exception(t('AI Router 연결에 실패했습니다.', 'Could not connect to AI Router.'));
      }
      final RouterAiChatAdapter router = _provider as RouterAiChatAdapter;
      final Map<String, dynamic> started = await router.startChatGptOAuth();
      final String? attemptId = started['attemptId'] as String?;
      final String? authUrl = started['authorizationUrl'] as String?;
      if (attemptId == null || authUrl == null) {
        throw Exception(t('ChatGPT 로그인 URL을 받지 못했습니다.', 'Missing ChatGPT OAuth URL.'));
      }
      await launchUrl(Uri.parse(authUrl), mode: LaunchMode.externalApplication);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(t('브라우저에서 ChatGPT 로그인을 완료해 주세요...', 'Complete ChatGPT login in your browser...')),
            duration: const Duration(seconds: 4),
          ),
        );
      }

      String? finalState;
      String? statusMessage;
      for (int i = 0; i < 150; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        if (!mounted) return;
        final Map<String, dynamic> st = await router.getChatGptOAuthStatus();
        if (st['attemptId'] != attemptId) continue;
        final String s = '${st['state'] ?? ''}';
        if (s == 'pending') continue;
        finalState = s;
        statusMessage = st['message'] as String?;
        break;
      }

      if (finalState != 'complete') {
        throw Exception(statusMessage ?? t('ChatGPT 로그인이 완료되지 않았습니다.', 'ChatGPT login did not complete.'));
      }

      await router.refresh();
      final Map<String, dynamic> codexAcc = router.accounts.firstWhere(
        (Map<String, dynamic> a) => a['provider'] == 'codex-app-server',
        orElse: () => <String, dynamic>{},
      );
      final String? accId = codexAcc['id'] as String?;
      String? connectedModel;
      if (accId != null) {
        if (router.models.contains('router:$accId')) {
          connectedModel = 'router:$accId';
        } else {
          connectedModel = await router.connectAccountById(accId);
        }
      }
      await _refresh(savedModel: connectedModel);
      if (connectedModel != null && mounted) {
        setState(() => _selectedModel = connectedModel);
        await _storage.setString(_modelKey, connectedModel);
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t('ChatGPT 계정 연결 완료! 이제 AI 채팅으로 FF를 제어할 수 있습니다.', 'ChatGPT connected! You can now control FF via AI chat.'))),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _sendLockException(
    String prompt,
    LockExceptionIntent parsed,
  ) async {
    _input.clear();
    setState(() {
      _error = null;
      _sending = true;
      _messages.add(<String, String>{'role': 'user', 'content': prompt});
    });
    try {
      await _flushComposerDraft('');
      await ModuleUpdateGuard.instance.runGuarded<
        void
      >('ai-chat-lock-exception', () async {
        await _saveHistory();
        final LockExceptionScope? scope = await _reviewLockException(parsed);
        if (!mounted) return;
        if (scope == null) {
          _appendAssistant(
            t(
              '잠금 예외를 취소했습니다. 예외는 저장하지 않았습니다.',
              'Lock exception cancelled. Nothing was saved.',
            ),
          );
          await _saveHistory();
          return;
        }
        final LockExceptionIntent? applied = await LockExceptionService.instance
            .applyFromMessage(prompt, source: 'ai_chat', scope: scope);
        if (applied == null) {
          _appendAssistant(
            t(
              '예외 시간을 해석하지 못해 적용하지 않았습니다. 시간을 포함해 다시 요청해 주세요.',
              'I could not parse the exception time, so nothing was applied. Please include a time range.',
            ),
          );
        } else {
          _appendAssistant(
            t(
              '잠금 예외를 적용했습니다: ${_formatExceptionRange(applied)} · '
                  '${applied.scope == LockExceptionScope.allDevices ? '연결된 기기' : '이 기기만'}. '
                  '만료되면 잠금이 다시 적용됩니다.',
              'Lock exception applied: ${_formatExceptionRange(applied)} · '
                  '${applied.scope == LockExceptionScope.allDevices ? 'connected devices' : 'this device only'}. '
                  'Locking resumes when it expires.',
            ),
          );
        }
        await _saveHistory();
      });
      _scrollToEnd();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = t(
            '잠금 예외를 적용하지 못했습니다: $error',
            'Could not apply the lock exception: $error',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<LockExceptionScope?> _reviewLockException(
    LockExceptionIntent intent,
  ) async {
    final VintageColors v = context.vintage;
    LockExceptionScope scope = LockExceptionScope.allDevices;
    return showDialog<LockExceptionScope>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) => AlertDialog(
          title: Text(t('잠금 예외 확인', 'Review lock exception')),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '${intent.reasonLabel} · ${_formatExceptionRange(intent)}',
                  style: TextStyle(color: v.ink),
                ),
                const SizedBox(height: 10),
                Text(
                  t(
                    '이 시간에는 예약 잠금과 브레이크 잠금이 예외 처리됩니다.',
                    'Scheduled and break locks will be exempt during this window.',
                  ),
                  style: TextStyle(color: v.inkSoft),
                ),
                const SizedBox(height: 10),
                RadioGroup<LockExceptionScope>(
                  groupValue: scope,
                  onChanged: (LockExceptionScope? value) {
                    if (value != null) setDialogState(() => scope = value);
                  },
                  child: Column(
                    children: <Widget>[
                      RadioListTile<LockExceptionScope>(
                        contentPadding: EdgeInsets.zero,
                        title: Text(t('연결된 모든 기기', 'All connected devices')),
                        value: LockExceptionScope.allDevices,
                      ),
                      RadioListTile<LockExceptionScope>(
                        contentPadding: EdgeInsets.zero,
                        title: Text(t('이 기기만', 'This device only')),
                        value: LockExceptionScope.deviceOnly,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(t('취소', 'Cancel')),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(dialogContext, scope),
              icon: const Icon(Icons.lock_open),
              label: Text(t('예외 적용', 'Apply exception')),
            ),
          ],
        ),
      ),
    );
  }

  String _formatExceptionRange(LockExceptionIntent intent) {
    final DateTime start = DateTime.fromMillisecondsSinceEpoch(
      intent.startAtMs,
    ).toLocal();
    final DateTime end = DateTime.fromMillisecondsSinceEpoch(
      intent.endAtMs,
    ).toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${start.month}/${start.day} ${two(start.hour)}:${two(start.minute)}'
        ' – ${end.month}/${end.day} ${two(end.hour)}:${two(end.minute)}';
  }

  Future<void> _createSchedule() async {
    final String request = _input.text.trim();
    final String? model = _selectedModel;
    if (request.isEmpty || _busy || model == null || !_provider.available) {
      return;
    }
    _input.clear();
    setState(() {
      _sending = true;
      _error = null;
      _messages.add(<String, String>{'role': 'user', 'content': request});
    });
    try {
      await _flushComposerDraft('');
      _startThinking(
        t('📋 기존 집중 일정 읽는 중...', '📋 Reading existing focus schedules...'),
      );
      await ModuleUpdateGuard.instance.runGuarded<
        void
      >('ai-schedule-approval-flow', () async {
        await _saveHistory();
        _pushThinkingStep(
          t('🧠 AI가 요청한 집중 일정 초안 계산 중...', '🧠 AI drafting weekly focus schedule...'),
        );
        final Map<String, Object?> raw = await _provider.draftWeeklySchedule(
          model: model,
          requestText: request,
        );
        final Object? clarification = raw['needsClarification'];
        if (clarification is String && clarification.trim().isNotEmpty) {
          _appendAssistant(clarification.trim());
          await _saveHistory();
          return;
        }
        final AiScheduleDraft? draft = AiScheduleDraft.tryParse(raw);
        if (draft == null) {
          throw const FormatException(
            'AI returned an incomplete schedule. Please include days, start and end times, and focus/break lengths.',
          );
        }
        final List<DurationOverrideRule> existing =
            await DurationOverrideService.readRulesStatic();
        final bool overlaps = _overlaps(draft, existing);
        final bool approved = await _reviewSchedule(draft, conflict: overlaps);
        if (!mounted) return;
        if (!approved) {
          _appendAssistant(
            t(
              '일정 초안을 취소했습니다. 저장하거나 타이머를 변경하지 않았습니다.',
              'Schedule draft cancelled. Nothing was saved and the timer was not changed.',
            ),
          );
          await _saveHistory();
          return;
        }
        if (overlaps) {
          _appendAssistant(
            t(
              '기존 집중 일정과 시간이 겹쳐 저장하지 않았습니다. 설정에서 기존 규칙을 먼저 정리해 주세요.',
              'This overlaps an existing focus schedule, so it was not saved. Review the existing rule in Settings first.',
            ),
          );
          await _saveHistory();
          return;
        }
        final List<DurationOverrideRule> latestRules =
            await DurationOverrideService.readRulesStatic();
        if (_overlaps(draft, latestRules)) {
          _appendAssistant(
            t(
              '검토 중 다른 일정이 추가되어 겹침을 확인했습니다. 저장하지 않았습니다.',
              'Another schedule was added during review and now overlaps. Nothing was saved.',
            ),
          );
          await _saveHistory();
          return;
        }
        await ref
            .read(durationOverrideRulesProvider.notifier)
            .addBulk(
              days: draft.days,
              startMinute: draft.startMinute,
              endMinute: draft.endMinute,
              focusMin: draft.focusMin,
              breakMin: draft.breakMin,
              autoStart: draft.autoStart,
              source: 'ai_chat',
            );
        final List<DurationOverrideRule> savedRules =
            await DurationOverrideService.readRulesStatic();
        if (mounted) setState(() => _scheduleRules = savedRules);
        _appendAssistant(
          t(
            '승인한 집중 일정이 저장됐고 기기 동기화를 요청했습니다. 현재 타이머는 변경하지 않았습니다.',
            'The approved focus schedule was saved and device sync was queued. The current timer was not changed.',
          ),
        );
        await _saveHistory();
      });
      _scrollToEnd();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = t(
            '일정 초안을 처리하지 못했습니다: $error',
            'Could not process the schedule draft: $error',
          ),
        );
      }
    } finally {
      _stopThinking();
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _showSchedules() async {
    final List<DurationOverrideRule> rules = _sortSchedules(
      await DurationOverrideService.readRulesStatic(),
    );
    if (!mounted) return;
    setState(() => _scheduleRules = rules);
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(t('등록된 포모도로 일정', 'Configured Pomodoro schedules')),
        content: SizedBox(
          width: 600,
          child: rules.isEmpty
              ? Text(
                  t(
                    '등록된 집중 일정이 없습니다. 일정 초안 버튼으로 새 일정을 만들 수 있습니다.',
                    'No focus schedules are configured. Use Schedule draft to create one.',
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  itemCount: rules.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (BuildContext context, int index) =>
                      _scheduleCard(rules[index], changed: false),
                ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('닫기', 'Close')),
          ),
        ],
      ),
    );
  }

  Future<void> _editSchedulesFromChat() async {
    final String prompt = _input.text.trim();
    final String? model = _selectedModel;
    if (prompt.isEmpty || _busy || model == null || !_provider.available) {
      return;
    }
    final List<DurationOverrideRule> existing =
        await DurationOverrideService.readRulesStatic();
    if (existing.isEmpty) {
      setState(
        () => _error = t(
          '수정할 집중 일정이 없습니다. 먼저 일정 초안을 만들어 주세요.',
          'There are no focus schedules to edit. Create a schedule draft first.',
        ),
      );
      return;
    }
    _input.clear();
    setState(() {
      _sending = true;
      _error = null;
      _messages.add(<String, String>{'role': 'user', 'content': prompt});
    });
    try {
      await _flushComposerDraft('');
      _startThinking(
        t('📋 기존 일정 목록 비교 준비 중...', '📋 Preparing schedule diff check...'),
      );
      await ModuleUpdateGuard.instance.runGuarded<
        void
      >('ai-schedule-edit-review', () async {
        await _saveHistory();
        _pushThinkingStep(
          t('🧠 AI가 일정 변경안 계산 중...', '🧠 AI calculating schedule edits...'),
        );
        final Map<String, Object?> raw = await _provider.draftScheduleEdit(
          model: model,
          requestText: prompt,
          currentRules: existing,
        );
        final Object? clarification = raw['needsClarification'];
        if (clarification is String && clarification.trim().isNotEmpty) {
          _appendAssistant(clarification.trim());
          await _saveHistory();
          return;
        }
        final AiScheduleEditDraft? draft = AiScheduleEditDraft.tryParse(
          raw,
          existing,
        );
        if (draft == null) {
          throw const FormatException(
            'The schedule edit was incomplete or referred to a rule that no longer exists.',
          );
        }
        final bool conflict = _hasNewOverlap(
          existing,
          draft.rules,
          draft.changedIds,
        );
        final bool approved = await _reviewScheduleEdits(
          existing,
          draft,
          conflict: conflict,
        );
        if (!mounted) return;
        if (!approved) {
          _appendAssistant(
            t(
              '일정 변경을 취소했습니다. 저장된 일정은 그대로입니다.',
              'Schedule change cancelled. Saved schedules are unchanged.',
            ),
          );
          await _saveHistory();
          return;
        }
        if (conflict) {
          _appendAssistant(
            t(
              '변경 일정이 다른 일정과 겹쳐 저장하지 않았습니다. 시간을 조정한 뒤 다시 요청해 주세요.',
              'The proposed time overlaps another schedule, so nothing was saved. Adjust the request and try again.',
            ),
          );
          await _saveHistory();
          return;
        }
        await ref
            .read(durationOverrideRulesProvider.notifier)
            .replaceRulesFromAi(
              expectedRules: existing,
              updatedRules: draft.rules,
            );
        final List<DurationOverrideRule> saved =
            await DurationOverrideService.readRulesStatic();
        if (mounted) setState(() => _scheduleRules = saved);
        _appendAssistant(
          t(
            '확인한 일정 변경을 저장했고 기기 동기화를 요청했습니다. 실행 중인 타이머는 바꾸지 않았습니다.',
            'The approved schedule changes were saved and device sync was queued. The running timer was not changed.',
          ),
        );
        await _saveHistory();
      });
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = t(
            '일정 변경을 적용하지 못했습니다: $error',
            'Could not apply schedule changes: $error',
          ),
        );
      }
    } finally {
      _stopThinking();
      if (mounted) setState(() => _sending = false);
    }
  }

  Widget _scheduleCard(DurationOverrideRule rule, {required bool changed}) {
    final VintageColors v = context.vintage;
    final String day = rule.day == null
        ? t('매일', 'Every day')
        : <String>[
            t('월요일', 'Monday'),
            t('화요일', 'Tuesday'),
            t('수요일', 'Wednesday'),
            t('목요일', 'Thursday'),
            t('금요일', 'Friday'),
            t('토요일', 'Saturday'),
            t('일요일', 'Sunday'),
          ][rule.day!];
    return Card(
      margin: EdgeInsets.zero,
      color: changed ? v.brass.withValues(alpha: .12) : v.paper,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: changed ? v.brass : v.rule),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    day,
                    style: TextStyle(color: v.ink, fontWeight: FontWeight.w700),
                  ),
                ),
                if (changed)
                  Chip(
                    label: Text(t('변경됨', 'Changed')),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${_formatMinute(rule.startMinute)}–${_formatMinute(rule.endMinute)}  ·  ${rule.focusMin}${t('분 집중', 'm focus')} / ${rule.breakMin}${t('분 휴식', 'm break')}',
              style: TextStyle(color: v.ink, fontSize: 15),
            ),
            const SizedBox(height: 3),
            Text(
              '${rule.autoStart ? t('시작 시 자동 집중', 'Auto-start enabled') : t('직접 시작', 'Manual start')}  ·  ${rule.source == 'remote' ? t('다른 기기에서 동기화', 'Synced from another device') : t('이 기기에서 설정', 'Set on this device')}',
              style: TextStyle(color: v.inkSoft, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  String _formatMinute(int minute) => minute == 1440
      ? '24:00'
      : '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';

  List<DurationOverrideRule> _sortSchedules(List<DurationOverrideRule> rules) =>
      rules..sort((a, b) {
        final int dayOrder = (a.day ?? -1).compareTo(b.day ?? -1);
        return dayOrder != 0
            ? dayOrder
            : a.startMinute.compareTo(b.startMinute);
      });

  bool _hasNewOverlap(
    List<DurationOverrideRule> original,
    List<DurationOverrideRule> proposed,
    Set<String> changedIds,
  ) {
    final Map<String, DurationOverrideRule> oldById = {
      for (final DurationOverrideRule rule in original) rule.id: rule,
    };
    for (int left = 0; left < proposed.length; left++) {
      for (int right = left + 1; right < proposed.length; right++) {
        final DurationOverrideRule a = proposed[left];
        final DurationOverrideRule b = proposed[right];
        if (!changedIds.contains(a.id) && !changedIds.contains(b.id)) continue;
        if (!_rulesOverlap(a, b)) continue;
        final DurationOverrideRule? oldA = oldById[a.id];
        final DurationOverrideRule? oldB = oldById[b.id];
        if (oldA == null || oldB == null || !_rulesOverlap(oldA, oldB)) {
          return true;
        }
      }
    }
    return false;
  }

  bool _rulesOverlap(DurationOverrideRule a, DurationOverrideRule b) {
    for (int day = 0; day < 7; day++) {
      final List<(int, int)> aSegments = _segmentsForDay(
        a.startMinute,
        a.endMinute,
        a.day == null || a.day == day,
        a.day == null || a.day == (day + 6) % 7,
      );
      final List<(int, int)> bSegments = _segmentsForDay(
        b.startMinute,
        b.endMinute,
        b.day == null || b.day == day,
        b.day == null || b.day == (day + 6) % 7,
      );
      if (aSegments.any(
        (var x) => bSegments.any((var y) => x.$1 < y.$2 && y.$1 < x.$2),
      )) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _reviewScheduleEdits(
    List<DurationOverrideRule> existing,
    AiScheduleEditDraft draft, {
    required bool conflict,
  }) async {
    final VintageColors v = context.vintage;
    final bool? approved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(t('일정 변경 검토', 'Review schedule changes')),
        content: SizedBox(
          width: 640,
          height: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  t('현재 등록 일정', 'Current schedules'),
                  style: TextStyle(color: v.ink, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                for (final DurationOverrideRule rule in existing) ...<Widget>[
                  _scheduleCard(
                    rule,
                    changed: draft.changedIds.contains(rule.id),
                  ),
                  const SizedBox(height: 6),
                ],
                const Divider(height: 24),
                Text(
                  t('확인 후 적용될 일정', 'Schedules after approval'),
                  style: TextStyle(color: v.ink, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                for (final DurationOverrideRule rule
                    in draft.rules) ...<Widget>[
                  _scheduleCard(
                    rule,
                    changed: draft.changedIds.contains(rule.id),
                  ),
                  const SizedBox(height: 6),
                ],
                if (conflict)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      t(
                        '변경 일정이 기존 일정과 겹칩니다. 겹침을 해결하기 전에는 적용할 수 없습니다.',
                        'The change overlaps another schedule and cannot be applied until the conflict is resolved.',
                      ),
                      style: TextStyle(color: v.breakRed),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    t(
                      '적용은 확인 버튼을 누른 뒤에만 저장됩니다. 실행 중인 타이머는 바뀌지 않습니다.',
                      'Nothing is saved until you confirm. The running timer will not change.',
                    ),
                    style: TextStyle(color: v.inkSoft),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('취소', 'Cancel')),
          ),
          FilledButton.icon(
            onPressed: conflict ? null : () => Navigator.pop(context, true),
            icon: const Icon(Icons.check),
            label: Text(t('확인하고 적용', 'Confirm and apply')),
          ),
        ],
      ),
    );
    return approved == true;
  }

  void _appendAssistant(String content) {
    if (mounted) {
      final List<String> traceCopy = List<String>.from(_thinkingSteps);
      setState(() {
        final int nextIdx = _messages.length;
        _messages.add(<String, String>{'role': 'assistant', 'content': content});
        if (traceCopy.isNotEmpty) {
          _thoughtTraceByIndex[nextIdx] = traceCopy;
        }
      });
    }
  }

  Future<bool> _reviewSchedule(
    AiScheduleDraft draft, {
    required bool conflict,
  }) async {
    final VintageColors v = context.vintage;
    final String days = draft.days
        .map(
          (int d) => <String>[
            t('월', 'Mon'),
            t('화', 'Tue'),
            t('수', 'Wed'),
            t('목', 'Thu'),
            t('금', 'Fri'),
            t('토', 'Sat'),
            t('일', 'Sun'),
          ][d],
        )
        .join(', ');
    String time(int minute) =>
        '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
    final bool? approved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(t('일정 초안 검토', 'Review schedule draft')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('${t('초안 이름', 'Draft title')}: ${draft.name}'),
            Text(
              t(
                '이름은 미리보기용이며 현재 저장 형식에는 요일/시간/집중·휴식 값만 기록됩니다.',
                'The title is for this preview; the current stored rule keeps weekdays, times, and focus/break values only.',
              ),
            ),
            Text(
              '${t('기기 현지 시간', 'Device local time')}: $days, ${time(draft.startMinute)}–${time(draft.endMinute)}',
            ),
            Text(
              '${t('집중 / 휴식', 'Focus / break')}: ${draft.focusMin} / ${draft.breakMin} ${t('분', 'min')}',
            ),
            Text(
              '${t('시작 시 자동 집중', 'Auto-start focus at start')}: ${draft.autoStart ? t('예', 'Yes') : t('아니요', 'No')}',
            ),
            Text(
              t(
                '다음 예정 시간에만 적용되며 실행 중인 타이머는 바꾸지 않습니다.',
                'Applies at a scheduled window only; the running timer will not be changed.',
              ),
            ),
            if (conflict)
              Text(
                t(
                  '기존 규칙과 겹칩니다. 이 초안은 저장할 수 없습니다.',
                  'This overlaps an existing rule and cannot be saved.',
                ),
                style: TextStyle(color: v.breakRed),
              ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('취소', 'Cancel')),
          ),
          FilledButton(
            onPressed: conflict ? null : () => Navigator.pop(context, true),
            child: Text(t('승인 후 저장', 'Approve and save')),
          ),
        ],
      ),
    );
    return approved == true;
  }

  bool _overlaps(AiScheduleDraft draft, List<DurationOverrideRule> rules) {
    for (int day = 0; day < 7; day++) {
      final List<(int, int)> proposed = _segmentsForDay(
        draft.startMinute,
        draft.endMinute,
        draft.days.contains(day),
        draft.days.contains((day + 6) % 7),
      );
      for (final DurationOverrideRule rule in rules) {
        final List<(int, int)> existing = _segmentsForDay(
          rule.startMinute,
          rule.endMinute,
          rule.day == null || rule.day == day,
          rule.day == null || rule.day == (day + 6) % 7,
        );
        if (proposed.any(
          (var a) => existing.any((var b) => a.$1 < b.$2 && b.$1 < a.$2),
        )) {
          return true;
        }
      }
    }
    return false;
  }

  List<(int, int)> _segmentsForDay(
    int start,
    int end,
    bool activeToday,
    bool activeYesterday,
  ) {
    final List<(int, int)> segments = <(int, int)>[];
    if (activeToday) segments.add((start, start < end ? end : 1440));
    if (start > end && activeYesterday && end > 0) segments.add((0, end));
    return segments;
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _clearHistory() async {
    setState(() {
      _messages.clear();
      _thoughtTraceByIndex.clear();
      _error = null;
    });
    await _storage.setString(_historyKey, '[]');
  }

  @override
  void dispose() {
    _thinkingTimer?.cancel();
    if (_ownsProvider && _provider is RouterAiChatAdapter) (_provider as RouterAiChatAdapter).close();
    _refreshEpoch++;
    _draftDebounce?.cancel();
    final int revision = ++_draftRevision;
    _draftLease ??= ModuleUpdateGuard.instance.acquire('ai-chat-draft');
    unawaited(
      _writeComposerDraft(
        revision,
        _input.text,
      ).catchError((Object _) {}).whenComplete(() {
        _draftLease?.release();
        _draftLease = null;
      }),
    );
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _buildThinkingCard(VintageColors v) {
    final Duration elapsed = _thinkingStartedAt == null
        ? Duration.zero
        : DateTime.now().difference(_thinkingStartedAt!);
    final String elapsedText =
        '${(elapsed.inMilliseconds / 1000).toStringAsFixed(1)}s';
    final List<String> steps = _thinkingSteps.isEmpty
        ? <String>[t('AI 에이전트 준비 중...', 'Preparing AI agent...')]
        : _thinkingSteps;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 620),
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: v.brass.withValues(alpha: .08),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: v.brass.withValues(alpha: .45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: v.brass,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t('AI 에이전트 생각 · 탐색 중...', 'AI Agent thinking & scanning...'),
                    style: TextStyle(
                      color: v.ink,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Text(
                  elapsedText,
                  style: TextStyle(
                    color: v.inkSoft,
                    fontSize: 11.5,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (int i = 0; i < steps.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      i == steps.length - 1 ? '› ' : '✓ ',
                      style: TextStyle(
                        color: i == steps.length - 1 ? v.brass : Colors.green,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        steps[i],
                        style: TextStyle(
                          color: i == steps.length - 1 ? v.ink : v.inkSoft,
                          fontSize: 12,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildThoughtAccordion(VintageColors v, List<String> steps) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 6),
          dense: true,
          visualDensity: VisualDensity.compact,
          leading: Icon(Icons.psychology_alt_outlined, size: 16, color: v.brass),
          title: Text(
            t(
              '탐색 · 생각 과정 (${steps.length}단계)',
              'Thinking & scan steps (${steps.length})',
            ),
            style: TextStyle(
              color: v.inkSoft,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          children: <Widget>[
            for (final String step in steps)
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 2),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '• $step',
                    style: TextStyle(color: v.inkSoft, fontSize: 11.5),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    return Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.auto_awesome, color: v.brass),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t('AI 포모도로 채팅', 'AI Pomodoro Chat'),
                  style: TextStyle(
                    color: v.ink,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              IconButton(
                tooltip: t('기록 지우기', 'Clear history'),
                onPressed: _busy || _loading ? null : _clearHistory,
                icon: const Icon(Icons.delete_outline),
              ),
              AiChatFeedbackButton(
                conversationEntries: _messages
                    .map(
                      (Map<String, String> row) =>
                          Map<String, String>.from(row),
                    )
                    .toList(growable: false),
                changeSummary: '',
              ),
            ],
          ),
          Row(
            children: <Widget>[
              Icon(
                Icons.circle,
                size: 10,
                color: _provider.available ? Colors.green : v.inkSoft,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  _provider.available
                      ? (_provider is RouterAiChatAdapter
                          ? t('AI Router 연결됨', 'AI Router Connected')
                          : t('이 기기의 로컬 Ollama · 연결됨', 'Local Ollama on this device · Connected'))
                      : (_provider is RouterAiChatAdapter
                          ? t('Router 계정 연결 필요', 'Router account connection required')
                          : t('로컬 Ollama · 사용 불가', 'Local Ollama · Unavailable')),
                  style: TextStyle(color: v.inkSoft, fontSize: 12),
                ),
              ),
              if (_provider is RouterAiChatAdapter) ...<Widget>[
                OutlinedButton.icon(
                  onPressed: _loading || _busy ? null : _loginWithChatGpt,
                  icon: const Icon(Icons.login, size: 15),
                  label: Text(t('ChatGPT 로그인', 'ChatGPT Login')),
                ),
                const SizedBox(width: 6),
                AiRouterConnectButton(
                  adapter: _provider as RouterAiChatAdapter,
                  enabled: !_loading && !_busy,
                  onBusyChanged: (bool busy) {
                    if (mounted) setState(() => _connecting = busy);
                  },
                  onConnected: (String model) async {
                    if (!mounted) return;
                    setState(() {
                      _selectedModel = model;
                      _error = null;
                    });
                    await _storage.setString(_modelKey, model);
                  },
                ),
              ],
              IconButton(
                tooltip: t('모델 다시 확인', 'Refresh models'),
                onPressed: _loading || _busy ? null : () => _refresh(),
                icon: const Icon(Icons.refresh),
              ),
              if (_provider.models.isNotEmpty)
                SizedBox(
                  width: 210,
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: _selectedModel,
                    items: _provider.models
                        .map(
                          (String model) => DropdownMenuItem<String>(
                            value: model,
                            child: Text(_provider is RouterAiChatAdapter ? (_provider as RouterAiChatAdapter).modelLabel(model) : model, overflow: TextOverflow.ellipsis),
                          ),
                        )
                        .toList(),
                    onChanged: _busy
                        ? null
                        : (String? value) async {
                            if (value == null) return;
                            setState(() => _selectedModel = value);
                            await _storage.setString(_modelKey, value);
                          },
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                ? Center(
                    child: Text(
                      t(
                        '집중 시간이나 휴식 루틴을 자연어로 물어보세요.\nAI Router 계정으로 대화하며 기록은 이 PC에 저장됩니다.',
                        'Ask about focus sessions or break routines.\nThis chat uses an AI Router account and stores its history on this PC.',
                      ),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: v.inkSoft),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    itemCount: _messages.length + (_sending ? 1 : 0),
                    itemBuilder: (BuildContext context, int index) {
                      if (_sending && index == _messages.length) {
                        return _buildThinkingCard(v);
                      }
                      final Map<String, String> message = _messages[index];
                      final bool user = message['role'] == 'user';
                      final List<String>? trace = user
                          ? null
                          : _thoughtTraceByIndex[index];
                      return Align(
                        alignment: user
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 620),
                          margin: const EdgeInsets.symmetric(vertical: 5),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: user
                                ? v.brass.withValues(alpha: .14)
                                : v.paper,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: v.rule),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              if (trace != null && trace.isNotEmpty)
                                _buildThoughtAccordion(v, trace),
                              SelectableText(
                                message['content']!,
                                style: TextStyle(color: v.ink),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (_error != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_error!, style: TextStyle(color: v.breakRed)),
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _input,
                  onChanged: _queueComposerDraftSave,
                  minLines: 1,
                  maxLines: 5,
                  enabled: !_sending,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) {
                    if (!_sending) unawaited(_send());
                  },
                  decoration: InputDecoration(
                    hintText: t(
                      '일정을 물어보거나, 바꿀 내용을 적어주세요…',
                      'Ask about schedules or describe a change…',
                    ),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : _send,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send),
                label: Text(t('보내기', 'Send')),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: _busy ? null : _showSchedules,
                icon: const Icon(Icons.view_agenda_outlined),
                label: Text(
                  t(
                    '일정 보기 (${_scheduleRules.length})',
                    'Schedules (${_scheduleRules.length})',
                  ),
                ),
              ),
              OutlinedButton.icon(
                onPressed: _busy || _scheduleRules.isEmpty
                    ? null
                    : _editSchedulesFromChat,
                icon: const Icon(Icons.edit_calendar_outlined),
                label: Text(t('일정 변경', 'Edit schedules')),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : _createSchedule,
                icon: const Icon(Icons.event_available),
                label: Text(t('일정 초안', 'New schedule')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

extension _FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

