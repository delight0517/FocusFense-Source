import 'package:flutter_test/flutter_test.dart';
import 'package:six_clean_room/models/chat_schedule_intent.dart';
import 'package:six_clean_room/services/ai_account_router_client.dart';
import 'package:six_clean_room/services/ai_router_schedule_interpreter.dart';
import 'package:six_clean_room/services/chat_schedule_intent_parser.dart';
import 'package:six_clean_room/services/ff_agent_context_reader.dart';

final class _FakePrefs implements AiRouterPreferences {
  @override
  Future<Map<String, Object?>> read() async => <String, Object?>{};
  @override
  Future<void> write(Map<String, Object?> value) async {}
}

void main() {
  test(
    'FfAgentContextReader finds running, installed, and Korean alias apps',
    () async {
      final FfAgentContextReader reader = FfAgentContextReader(
        schedulesLoader: () async => const <FfScheduleSummary>[
          FfScheduleSummary(
            id: 's1',
            name: 'Game',
            enabled: true,
            daysMask: 0x7F,
            startMinute: 1320,
            endMinute: 120,
            locked: false,
            slots: <String>['매일 22:00-02:00'],
            apps: <String>['Steam (steam.exe)'],
            domains: <String>['twitch.tv'],
            keywords: <String>[],
          ),
        ],
        runningLoader: ({bool onlyWithWindow = true}) async => const <FfAppEntry>[
          FfAppEntry(
            displayName: 'Battle.net',
            exeName: 'battle.net.exe',
            source: 'running',
            windowTitle: 'Battle.net',
          ),
        ],
        installedLoader: () async => const <FfAppEntry>[
          FfAppEntry(
            displayName: 'Discord',
            exeName: 'discord.exe',
            source: 'installed',
          ),
        ],
      );

      final schedules = await reader.readSchedules();
      final running = await reader.readRunningApps();
      final installed = await reader.readInstalledApps();
      expect(schedules.single.name, 'Game');

      final discordMatches = reader.searchApps(
        query: '디스코드',
        runningApps: running,
        installedApps: installed,
      );
      expect(discordMatches.any((a) => a.normalizedExe == 'discord.exe'), isTrue);

      final battleMatches = reader.searchApps(
        query: '배틀넷',
        runningApps: running,
        installedApps: installed,
      );
      expect(
        battleMatches.any((a) => a.normalizedExe == 'battle.net.exe'),
        isTrue,
      );
      expect(
        reader.inspectScheduleText('Game', schedules),
        contains('Steam (steam.exe)'),
      );
    },
  );

  test(
    'AiRouterScheduleInterpreter executes ReAct tool call and emits live progress steps',
    () async {
      final FfAgentContextReader reader = FfAgentContextReader(
        schedulesLoader: () async => const <FfScheduleSummary>[
          FfScheduleSummary(
            id: 's_game',
            name: '야간 게임',
            enabled: true,
            daysMask: 0x7F,
            startMinute: 1320,
            endMinute: 120,
            locked: false,
            slots: <String>['매일 22:00-02:00'],
            apps: <String>[],
            domains: <String>[],
            keywords: <String>[],
          ),
        ],
        runningLoader: ({bool onlyWithWindow = true}) async => const <FfAppEntry>[
          FfAppEntry(
            displayName: 'Discord',
            exeName: 'discord.exe',
            source: 'running',
            windowTitle: 'Discord',
          ),
        ],
        installedLoader: () async => const <FfAppEntry>[
          FfAppEntry(
            displayName: 'Battle.net',
            exeName: 'battle.net.exe',
            source: 'installed',
          ),
        ],
      );
      final AiRouterScheduleInterpreter interpreter = AiRouterScheduleInterpreter(
        AiAccountRouterClient(preferences: _FakePrefs()),
        contextReader: reader,
      );
      final List<String> progressSteps = <String>[];
      int turn = 0;

      final MiniOnlyChatAgentResult result = await interpreter.runAgent(
        message: '컴퓨터에 깔린 배틀넷 매일 밤 10시부터 차단해줘',
        recentConversation: '',
        currentSchedule: '',
        onProgress: progressSteps.add,
        sendOverride: (List<Map<String, String>> messages) async {
          turn++;
          if (turn == 1) {
            expect(messages.last['content'], contains('야간 게임'));
            expect(messages.last['content'], contains('Discord'));
            return '''[THOUGHT] 설치된 앱에서 배틀넷 실행 파일명을 정확히 조회합니다.
[TOOL:search_apps] 배틀넷''';
          }
          expect(messages.last['content'], contains('battle.net.exe'));
          return '''[THOUGHT] "야간 게임" 스케줄에 Battle.net(battle.net.exe)을 추가하도록 준비합니다.
[APPS] Battle.net=battle.net.exe
[REPLY:ko] PC에 설치된 Battle.net(battle.net.exe)을 확인했고 "야간 게임" 스케줄에 매일 밤 10시 차단 규칙으로 준비했습니다.
[COMMAND] 스케줄 "야간 게임"에서 매일 밤 10시부터 새벽 2시까지 battle.net.exe 완전차단''';
        },
      );

      expect(turn, 2);
      expect(progressSteps.any((s) => s.contains('스케줄 1개')), isTrue);
      expect(progressSteps.any((s) => s.contains('열려 있는 창 1개')), isTrue);
      expect(progressSteps.any((s) => s.contains('설치된 앱 1개')), isTrue);
      expect(progressSteps.any((s) => s.contains('search_apps("배틀넷")')), isTrue);
      expect(result.hasCommand, isTrue);
      expect(result.resolvedApps.single.exeName, 'battle.net.exe');
      expect(result.commandText, contains('battle.net.exe'));

      final ChatScheduleIntent intent = ChatScheduleIntentParser.instance.parse(
        result.commandText!,
        resolvedApps: result.resolvedApps,
      );
      expect(intent.resolvedAppTargets.single.exeName, 'battle.net.exe');
      expect(intent.mode, ChatScheduleMode.block);
    },
  );

  test(
    'AiRouterScheduleInterpreter answers read-only PC questions cleanly without command',
    () async {
      final FfAgentContextReader reader = FfAgentContextReader(
        schedulesLoader: () async => const <FfScheduleSummary>[],
        runningLoader: ({bool onlyWithWindow = true}) async => const <FfAppEntry>[
          FfAppEntry(
            displayName: '3F Browser',
            exeName: '3f.browser.exe',
            source: 'running',
            windowTitle: 'Steamworks - 3F Browser',
          ),
        ],
        installedLoader: () async => const <FfAppEntry>[],
      );
      final AiRouterScheduleInterpreter interpreter = AiRouterScheduleInterpreter(
        AiAccountRouterClient(preferences: _FakePrefs()),
        contextReader: reader,
      );

      final MiniOnlyChatAgentResult result = await interpreter.runAgent(
        message: '지금 내 컴에 뭐 열려있어?',
        recentConversation: '',
        currentSchedule: '',
        sendOverride: (_) async => '''[THOUGHT] 현재 실행 중인 창 목록을 정리합니다.
[REPLY:ko] 현재 PC에는 3F Browser(3f.browser.exe) 창이 열려 있습니다.''',
      );

      expect(result.hasCommand, isFalse);
      expect(result.replyText, contains('3F Browser'));
    },
  );
}
