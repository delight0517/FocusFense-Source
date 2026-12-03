import 'package:flutter_test/flutter_test.dart';
import 'package:six_clean_room/models/active_app_block_entry.dart';
import 'package:six_clean_room/models/block_app.dart';
import 'package:six_clean_room/services/windows_app_block_service.dart';

ActiveAppBlockEntry _entry(
  BlockApp app, {
  List<String> labels = const <String>['테스트 스케줄'],
  String? maintenanceTitle,
}) => ActiveAppBlockEntry(
  app: app,
  context: AppBlockContext(
    source: maintenanceTitle == null
        ? AppBlockSource.schedule
        : AppBlockSource.maintenance,
    scheduleLabels: labels,
    maintenanceTitle: maintenanceTitle,
  ),
);

void main() {
  group('WindowsAppBlockService non-game minimize vs game termination', () {
    const Set<String> alwaysProtected = <String>{
      'explorer.exe',
      'dwm.exe',
      'focusfense.exe',
    };

    test('classifies games vs non-game apps accurately', () {
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(const BlockApp(exeName: 'robloxplayerbeta.exe', displayName: 'Roblox')),
        ),
        isTrue,
      );
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(const BlockApp(exeName: 'sc2_x64.exe', displayName: 'StarCraft II')),
        ),
        isTrue,
      );
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(const BlockApp(exeName: 'custom_game.exe', displayName: 'Custom')),
        ),
        isFalse,
      );
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(const BlockApp(exeName: 'custom_game.exe', displayName: 'Custom')),
          extraGameExes: const <String>{'custom_game.exe'},
        ),
        isTrue,
      );
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(
            const BlockApp(exeName: 'chatgpt.exe', displayName: 'ChatGPT 데스크톱'),
            labels: const <String>['ChatGPT 데스크톱 (하루 2시간 한도)'],
          ),
        ),
        isFalse,
      );
      expect(
        WindowsAppBlockService.isGameBlockTarget(
          _entry(const BlockApp(exeName: 'notion.exe', displayName: 'Notion')),
        ),
        isFalse,
      );
    });

    test('gamesOnly IFEO filter keeps games and excludes non-game apps like chatgpt.exe', () {
      final Map<String, String> out =
          WindowsAppBlockService.ifeoEligibleDisplayNames(
        <ActiveAppBlockEntry>[
          _entry(const BlockApp(exeName: 'chatgpt.exe', displayName: 'ChatGPT')),
          _entry(const BlockApp(exeName: 'notion.exe', displayName: 'Notion')),
          _entry(const BlockApp(exeName: 'robloxplayerbeta.exe', displayName: 'Roblox')),
          _entry(const BlockApp(exeName: 'sc2_x64.exe', displayName: 'StarCraft II')),
        ],
        alwaysProtected,
        gamesOnly: true,
        extraGameExes: const <String>{'robloxplayerbeta.exe', 'sc2_x64.exe'},
      );
      expect(out, <String, String>{
        'robloxplayerbeta.exe': 'Roblox',
        'sc2_x64.exe': 'StarCraft II',
      });
      expect(out.containsKey('chatgpt.exe'), isFalse);
      expect(out.containsKey('notion.exe'), isFalse);
    });
  });
}
