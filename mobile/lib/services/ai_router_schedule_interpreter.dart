import '../models/block_app.dart';
import '../models/chat_schedule_intent.dart';
import 'ai_account_router_client.dart';
import 'ff_agent_context_reader.dart';

/// Structured result of one Mini OnlyChat agent turn inside FocusFence.
final class MiniOnlyChatAgentResult {
  const MiniOnlyChatAgentResult({
    required this.thoughtSteps,
    required this.replyText,
    required this.rawText,
    this.commandText,
    this.resolvedApps = const <ChatResolvedAppTarget>[],
  });

  final List<String> thoughtSteps;
  final String replyText;
  final String? commandText;
  final List<ChatResolvedAppTarget> resolvedApps;
  final String rawText;

  bool get hasCommand =>
      (commandText != null && commandText!.trim().isNotEmpty) ||
      resolvedApps.isNotEmpty;
}

/// ReAct-capable embedded Mini OnlyChat interpreter for FocusFence.
/// Reads live FocusFence schedules, open windows, and installed PC apps so
/// reasoning is grounded in real local state rather than blind guesses.
/// Interpretation only — local preview/apply still owns writes and locks.
final class AiRouterScheduleInterpreter {
  AiRouterScheduleInterpreter(this.client, {FfAgentContextReader? contextReader})
    : _contextReader = contextReader ?? FfAgentContextReader.instance;

  final AiAccountRouterClient client;
  final FfAgentContextReader _contextReader;

  static const int _maxToolTurns = 4;

  static String _systemPrompt() => '''You are 'Mini OnlyChat', the intelligent embedded AI Agent inside FocusFence (FF) on Windows.
You have REAL read-only visibility into the user's FocusFence schedules, currently open windows/apps, and installed PC applications provided in the context, PLUS read tools when you need deeper details.
Always reason carefully from the actual PC context rather than guessing blindly.

[Available Read Tools]
If you need more detail before answering or picking exact `.exe` apps, output ONE tool request line and nothing else yet:
- [TOOL:inspect_schedule] <schedule name or id>
- [TOOL:search_apps] <keyword in Korean or English>
- [TOOL:list_running_processes]
- [TOOL:list_installed_apps] <optional filter>

You may precede a [TOOL:...] line with one brief [THOUGHT] line in Korean explaining what you are checking next.

[Final Output Format (when ready to answer)]
Always include `[THOUGHT]` (1-2 concise Korean sentences explaining how you reasoned from the user's schedules/apps) and `[REPLY:<lang>]` (user's language, usually `ko`).
Include `[APPS]` and `[COMMAND]` ONLY when configuring/creating/modifying/limiting a schedule!

1. General Questions, PC Status, Schedule Inspection ("내 컴에 뭐 켜져있어?", "스케줄 뭐 있어?", "왜 안돼?", "인사"):
   [THOUGHT] 사용자의 현재 스케줄과 열려 있는 창 목록을 비교해 요약합니다.
   [REPLY:<lang>] Clear, helpful multi-line answer grounded in the real context observed.
   (Do NOT output [COMMAND] or [APPS] for read-only questions!)

2. Schedule Changes / App Blocking / Website Blocking / Usage Limits:
   [THOUGHT] <1-2 sentences explaining which existing schedule & PC apps/sites were matched>
   [APPS] <Comma-separated `DisplayName=exeName` ONLY for PC apps to block/limit, e.g. `Battle.net=battle.net.exe, Discord=discord.exe`. Omit if site-only.>
   [REPLY:<lang>] Concise explanation of what will be prepared in the preview card.
   [COMMAND] A single canonical Korean command line for local parser validation:
   - App block example: `[COMMAND] 스케줄 "게임"에서 매일 하루 종일 battle.net.exe 완전차단`
   - App interval limit ("10분마다 3분만"): `[COMMAND] 스케줄 "메신저"에서 매일 밤 9시부터 밤 12시까지 카카오톡 10분마다 3분만`
   - Website block example: `[COMMAND] 스케줄 "업무"에서 평일 09:00-18:00 유튜브 인스타그램 완전차단`
   - Website daily limit example: `[COMMAND] 스케줄 "youtube.com"에서 매일 youtube.com 하루 1시간 30분 한도 제한`
   - Specific app burst: `[COMMAND] 카카오톡 10분만`

3. Strict Scoping Constraint:
   - Universal unlock / unblocking ALL apps ("다 풀어줘", "전체 차단 해제해줘", "unblock all") is STRICTLY FORBIDDEN.
     Politely refuse in `[REPLY:<lang>]` and do NOT output `[COMMAND]` or `[APPS]`.
   - Never output JSON, markdown code fences, or fabricated app names not found in context/tools.
   - If critical info is missing and cannot be inferred from context, return `질문: <short question>` or `[QUESTION:<lang>] <short question>`.''';

  Future<MiniOnlyChatAgentResult> runAgent({
    required String message,
    required String recentConversation,
    required String currentSchedule,
    void Function(String stepSentence)? onProgress,
    Future<String> Function(List<Map<String, String>> messages)? sendOverride,
  }) async {
    if (message.trim().isEmpty ||
        message.length > 4000 ||
        recentConversation.length > 16000 ||
        currentSchedule.length > 4000) {
      throw const FormatException('요청이나 대화 길이를 확인해주세요.');
    }

    final List<String> trace = <String>[];
    void record(String step) {
      trace.add(step);
      onProgress?.call(step);
    }

    record('📋 FocusFence에 등록된 스케줄과 차단 규칙을 읽는 중...');
    final List<FfScheduleSummary> schedules = await _contextReader
        .readSchedules();
    record('📋 등록된 스케줄 ${schedules.length}개를 확인했습니다.');

    record('🪟 현재 PC에서 열려 있는 창과 실행 중인 앱을 확인하는 중...');
    final List<FfAppEntry> runningApps = await _contextReader.readRunningApps(
      onlyWithWindow: true,
    );
    final String sampleRunning = runningApps
        .take(3)
        .map((FfAppEntry a) => a.displayName)
        .join(', ');
    record(
      '🪟 열려 있는 창 ${runningApps.length}개'
      '${sampleRunning.isEmpty ? '' : ' ($sampleRunning)'}를 확인했습니다.',
    );

    record('💻 PC에 설치된 앱 목록을 탐색하는 중...');
    final List<FfAppEntry> installedApps = await _contextReader
        .readInstalledApps();
    record('💻 설치된 앱 ${installedApps.length}개를 확인했습니다.');

    final FfAgentContextSnapshot snapshot = FfAgentContextSnapshot(
      schedules: schedules,
      runningApps: runningApps,
      installedApps: installedApps,
    );
    final String contextSummary = _contextReader.formatSnapshotForPrompt(
      snapshot,
      userMessage: message,
    );

    final List<Map<String, String>> conversation = <Map<String, String>>[
      <String, String>{'role': 'system', 'content': _systemPrompt()},
      <String, String>{
        'role': 'user',
        'content': <String>[
          contextSummary,
          if (currentSchedule.isNotEmpty) '현재 편집 중인 스케줄: $currentSchedule',
          if (recentConversation.isNotEmpty) '최근 대화:\n$recentConversation',
          '사용자 새 요청: $message',
        ].join('\n\n'),
      },
    ];

    String finalRaw = '';
    for (int step = 0; step < _maxToolTurns; step++) {
      record(
        step == 0
            ? '🧠 Mini OnlyChat이 PC 환경과 스케줄을 바탕으로 추론하는 중...'
            : '🧠 Mini OnlyChat이 추가 조회 결과를 검토하고 답변을 정리하는 중...',
      );
      final String replyText = sendOverride != null
          ? (await sendOverride(conversation)).trim()
          : (await client.send(conversation)).text.trim();

      if (replyText.isEmpty) {
        throw const FormatException('AI 응답을 받지 못했습니다. 다시 요청해주세요.');
      }

      for (final String thought in extractThoughts(replyText)) {
        record('💭 $thought');
      }

      final _ToolCall? toolCall = _parseToolCall(replyText);
      if (toolCall == null || step == _maxToolTurns - 1) {
        finalRaw = replyText;
        break;
      }

      final String observation = await _executeReadTool(toolCall, snapshot);
      record('🔍 ${toolCall.summary}: ${_firstLine(observation, 72)}');

      conversation.add(<String, String>{
        'role': 'assistant',
        'content': replyText,
      });
      conversation.add(<String, String>{
        'role': 'user',
        'content':
            '[TOOL_RESULT:${toolCall.name}]\n$observation\n\n'
            '위 조회 결과를 반영해서 이제 최종 [THOUGHT] / [APPS] / [REPLY:ko] / [COMMAND] 형식으로 답하세요.',
      });
    }

    return parseFinalAgentOutput(
      finalRaw,
      trace: trace,
      snapshot: snapshot,
      contextReader: _contextReader,
    );
  }

  Future<String> _executeReadTool(
    _ToolCall call,
    FfAgentContextSnapshot snapshot,
  ) async {
    switch (call.name) {
      case 'inspect_schedule':
        return _contextReader.inspectScheduleText(
          call.argument,
          snapshot.schedules,
        );
      case 'search_apps':
        final List<FfAppEntry> found = _contextReader.searchApps(
          query: call.argument,
          runningApps: snapshot.runningApps,
          installedApps: snapshot.installedApps,
        );
        if (found.isEmpty) {
          return '"${call.argument}"와 일치하는 실행/설치 앱을 찾지 못했습니다.';
        }
        return found
            .take(15)
            .map(
              (FfAppEntry a) =>
                  '- ${a.displayName} => ${a.normalizedExe} [${a.source}]',
            )
            .join('\n');
      case 'list_running_processes':
        final List<FfAppEntry> allRunning = await _contextReader
            .readRunningApps(onlyWithWindow: false);
        if (allRunning.isEmpty) return '실행 중인 프로세스를 가져오지 못했습니다.';
        return allRunning
            .take(40)
            .map((FfAppEntry a) => '- ${a.displayName} (${a.normalizedExe})')
            .join('\n');
      case 'list_installed_apps':
        final String q = call.argument.trim().toLowerCase();
        final Iterable<FfAppEntry> filtered = q.isEmpty
            ? snapshot.installedApps
            : snapshot.installedApps.where(
                (FfAppEntry a) =>
                    a.displayName.toLowerCase().contains(q) ||
                    a.normalizedExe.contains(q),
              );
        final List<FfAppEntry> list = filtered.take(35).toList();
        if (list.isEmpty) return '일치하는 설치 앱이 없습니다.';
        return list
            .map((FfAppEntry a) => '- ${a.displayName} (${a.normalizedExe})')
            .join('\n');
      default:
        return '지원되지 않는 읽기 도구입니다: ${call.name}';
    }
  }

  /// Backward-compatible wrapper returning normalized `[REPLY:...]\n[COMMAND]...`.
  Future<String> normalize({
    required String message,
    required String recentConversation,
    required String currentSchedule,
  }) async {
    final MiniOnlyChatAgentResult res = await runAgent(
      message: message,
      recentConversation: recentConversation,
      currentSchedule: currentSchedule,
    );
    if (res.commandText != null && res.commandText!.isNotEmpty) {
      return '[REPLY:ko] ${res.replyText}\n[COMMAND] ${res.commandText}';
    }
    return '[REPLY:ko] ${res.replyText}';
  }

  static List<String> extractThoughts(String raw) {
    final List<String> thoughts = <String>[];
    final RegExp re = RegExp(
      r'^\[THOUGHT\]\s*(.+)$',
      multiLine: true,
      caseSensitive: false,
    );
    for (final RegExpMatch m in re.allMatches(raw)) {
      final String t = (m.group(1) ?? '').trim();
      if (t.isNotEmpty) thoughts.add(t);
    }
    return thoughts;
  }

  static _ToolCall? _parseToolCall(String raw) {
    final RegExp re = RegExp(
      r'^\[TOOL:([a-zA-Z0-9_]+)\]\s*(.*)$',
      multiLine: true,
    );
    final RegExpMatch? m = re.firstMatch(raw);
    if (m == null) return null;
    final String name = (m.group(1) ?? '').trim().toLowerCase();
    final String arg = (m.group(2) ?? '').trim();
    return _ToolCall(name: name, argument: arg);
  }

  static MiniOnlyChatAgentResult parseFinalAgentOutput(
    String raw, {
    required List<String> trace,
    FfAgentContextSnapshot? snapshot,
    FfAgentContextReader? contextReader,
  }) {
    final String text = raw.trim();
    if (text.startsWith('질문:')) {
      final String q = text.substring('질문:'.length).trim();
      throw FormatException(q.isEmpty ? '설정할 요일과 시간을 알려주세요.' : q);
    }
    if (text.startsWith('[QUESTION')) {
      final String q = text
          .replaceFirst(RegExp(r'^\[QUESTION(?::[a-zA-Z-]+)?\]\s*'), '')
          .trim();
      throw FormatException(
        q.isEmpty ? 'Please specify the days and hours to configure.' : q,
      );
    }
    if (text.isEmpty ||
        text.length > 8000 ||
        text.contains('```') ||
        text.startsWith('{')) {
      throw const FormatException('AI 해석을 명령으로 확인하지 못했습니다. 다시 요청해주세요.');
    }

    final List<String> lines = text.split(RegExp(r'\r?\n'));
    final StringBuffer replyBuf = StringBuffer();
    String? commandText;
    final List<ChatResolvedAppTarget> resolvedApps = <ChatResolvedAppTarget>[];
    String? activeSection;

    for (final String line in lines) {
      final String trimmed = line.trim();
      if (trimmed.isEmpty) {
        if (activeSection == 'reply' && replyBuf.isNotEmpty) {
          replyBuf.writeln();
        }
        continue;
      }
      if (RegExp(r'^\[THOUGHT\]', caseSensitive: false).hasMatch(trimmed)) {
        activeSection = 'thought';
        continue;
      }
      if (RegExp(r'^\[TOOL:', caseSensitive: false).hasMatch(trimmed)) {
        activeSection = 'tool';
        continue;
      }
      if (RegExp(r'^\[APPS\]', caseSensitive: false).hasMatch(trimmed)) {
        activeSection = 'apps';
        final String rest = trimmed
            .replaceFirst(RegExp(r'^\[APPS\]\s*', caseSensitive: false), '')
            .trim();
        resolvedApps.addAll(_parseAppsSpec(rest));
        continue;
      }
      if (RegExp(
        r'^\[REPLY(?::[a-zA-Z-]+)?\]',
        caseSensitive: false,
      ).hasMatch(trimmed)) {
        activeSection = 'reply';
        final String rest = trimmed
            .replaceFirst(
              RegExp(r'^\[REPLY(?::[a-zA-Z-]+)?\]\s*', caseSensitive: false),
              '',
            )
            .trim();
        if (rest.isNotEmpty) {
          if (replyBuf.isNotEmpty) replyBuf.writeln();
          replyBuf.write(rest);
        }
        continue;
      }
      if (RegExp(r'^\[COMMAND\]', caseSensitive: false).hasMatch(trimmed)) {
        activeSection = 'command';
        final String rest = trimmed
            .replaceFirst(RegExp(r'^\[COMMAND\]\s*', caseSensitive: false), '')
            .trim();
        if (rest.isNotEmpty) commandText = rest;
        continue;
      }

      if (activeSection == 'reply') {
        if (replyBuf.isNotEmpty) replyBuf.writeln();
        replyBuf.write(trimmed);
      } else if (activeSection == 'command' && commandText == null) {
        commandText = trimmed;
      } else if (activeSection == 'apps') {
        resolvedApps.addAll(_parseAppsSpec(trimmed));
      } else if (activeSection == null) {
        if (replyBuf.isNotEmpty) replyBuf.writeln();
        replyBuf.write(trimmed);
      }
    }

    // If model cited any .exe inside [COMMAND] without putting it in [APPS], enrich it.
    if (commandText != null && snapshot != null && contextReader != null) {
      final RegExp exeRegex = RegExp(
        r'\b([a-z0-9._-]{2,64}\.exe)\b',
        caseSensitive: false,
      );
      final Set<String> knownExes = resolvedApps
          .map((ChatResolvedAppTarget a) => a.exeName.toLowerCase())
          .toSet();
      for (final RegExpMatch m in exeRegex.allMatches(commandText)) {
        final String exe = BlockApp.normalizeExeName(m.group(1) ?? '');
        if (exe.isNotEmpty && knownExes.add(exe)) {
          final List<FfAppEntry> match = contextReader.searchApps(
            query: exe,
            runningApps: snapshot.runningApps,
            installedApps: snapshot.installedApps,
          );
          resolvedApps.add(
            ChatResolvedAppTarget(
              displayName: match.isNotEmpty ? match.first.displayName : exe,
              exeName: exe,
            ),
          );
        }
      }
    }

    final String cleanReply = replyBuf.toString().trim();
    if (cleanReply.isEmpty && (commandText == null || commandText.isEmpty)) {
      throw const FormatException('AI 해석을 명령으로 확인하지 못했습니다. 다시 요청해주세요.');
    }

    return MiniOnlyChatAgentResult(
      thoughtSteps: List<String>.unmodifiable(trace),
      replyText: cleanReply.isEmpty ? (commandText ?? '') : cleanReply,
      commandText: commandText,
      resolvedApps: List<ChatResolvedAppTarget>.unmodifiable(resolvedApps),
      rawText: text,
    );
  }

  static List<ChatResolvedAppTarget> _parseAppsSpec(String spec) {
    if (spec.isEmpty) return const <ChatResolvedAppTarget>[];
    final List<ChatResolvedAppTarget> out = <ChatResolvedAppTarget>[];
    for (final String rawToken in spec.split(',')) {
      final String token = rawToken.trim();
      if (token.isEmpty) continue;
      if (token.contains('=')) {
        final int idx = token.indexOf('=');
        final String name = token.substring(0, idx).trim();
        final String exeRaw = token.substring(idx + 1).trim();
        final String exe = BlockApp.normalizeExeName(exeRaw);
        if (exe.isNotEmpty && exe.endsWith('.exe')) {
          out.add(
            ChatResolvedAppTarget(
              displayName: name.isEmpty ? exe : name,
              exeName: exe,
            ),
          );
        }
      } else {
        final String exe = BlockApp.normalizeExeName(token);
        if (exe.isNotEmpty && exe.endsWith('.exe')) {
          out.add(ChatResolvedAppTarget(displayName: exe, exeName: exe));
        }
      }
    }
    return out;
  }

  static String _firstLine(String s, int maxLen) {
    final String first = s.split(RegExp(r'\r?\n')).first.trim();
    return first.length <= maxLen ? first : '${first.substring(0, maxLen)}…';
  }
}

final class _ToolCall {
  const _ToolCall({required this.name, required this.argument});
  final String name;
  final String argument;

  String get summary => argument.isEmpty ? name : '$name("$argument")';
}
