import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/i18n_service.dart';
import '../services/settings_service.dart';
import '../services/app_settings_controller.dart';
import '../services/keyboard_block_service.dart';
import '../services/timer_engine.dart';
import '../services/window_mode_controller.dart';
import '../services/settings_navigation_controller.dart';
import '../utils/time_format.dart';
import '../services/pomodoro_game_rest_bridge.dart';
import '../widgets/game_rest_status.dart';

/// Keeps the real break deadline visible while the desktop is available.
class BreakCompactView extends ConsumerStatefulWidget {
  const BreakCompactView({super.key});

  @override
  ConsumerState<BreakCompactView> createState() => _BreakCompactViewState();
}

class _BreakCompactViewState extends ConsumerState<BreakCompactView> {
  bool _strictLockExpected = false;

  @override
  void initState() {
    super.initState();
    PomodoroGameRestBridge.instance.activityChanges.addListener(_restChanged);
    _loadStrictLockExpectation();
  }

  Future<void> _loadStrictLockExpectation() async {
    final SettingsService settings = SettingsService.instance;
    final bool enabled = await settings.getBool(
      SettingsService.kBreakStrictLockEnabled,
      false,
    );
    final bool disabled = await settings.getBool(
      SettingsService.kLockFeatureDisabled,
      false,
    );
    if (!mounted) return;
    setState(() => _strictLockExpected = enabled && !disabled);
  }

  void _restChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _openLockSettings() async {
    final timer = ref.read(timerEngineProvider);
    if (KeyboardBlockService.instance.isInstalled || timer.strictLockEnforced) {
      await ref.read(windowModeProvider.notifier).applyBreakMode();
      return;
    }
    await ref.read(windowModeProvider.notifier).applyMainMode();
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    ref.read(settingsSectionRequestProvider.notifier).state = '휴식 & 잠금';
  }

  @override
  void dispose() {
    PomodoroGameRestBridge.instance.activityChanges.removeListener(
      _restChanged,
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final timer = ref.watch(timerEngineProvider);
    if (PomodoroGameRestBridge.instance.restInProgress &&
        timer.blockReasonLabel == null) {
      return GameRestStatus(
        elapsedSeconds: PomodoroGameRestBridge.instance.restElapsedSec,
        activityActive: PomodoroGameRestBridge.instance.active,
        remainingSeconds: PomodoroGameRestBridge.instance.restRemainingSec,
        forecast: PomodoroGameRestBridge.instance.gameForecast,
      );
    }
    return BreakCompactTile(
      remainingSeconds: timer.remainingSec,
      saveGraceRemainingSeconds:
          KeyboardBlockService.instance.saveGraceRemainingSeconds,
      inputLocked: KeyboardBlockService.instance.isInstalled,
      lockExpected: _strictLockExpected,
      onOpenSettings: () => _openLockSettings(),
    );
  }
}

class BreakCompactTile extends StatelessWidget {
  const BreakCompactTile({
    super.key,
    required this.remainingSeconds,
    this.saveGraceRemainingSeconds = 0,
    this.inputLocked = false,
    this.lockExpected = false,
    required this.onOpenSettings,
  });
  final int remainingSeconds;
  final int saveGraceRemainingSeconds;
  final bool inputLocked;
  final bool lockExpected;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final bool saving = saveGraceRemainingSeconds > 0;
    final bool lockFailed = lockExpected && !inputLocked;
    return Material(
      color: const Color(0xFF9D222B),
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: SizedBox.expand(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onOpenSettings,
            child: Semantics(
              button: true,
              label: t('클릭해서 휴식 설정 열기', 'Open break settings'),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    saving
                        ? t('저장 허용 시간', 'Save time remaining')
                        : inputLocked
                        ? t('쉬는 시간 · 잠금 중', 'Break · input locked')
                        : lockFailed
                        ? t('휴식 중 · 잠금 복구 실패', 'Break · lock restore failed')
                        : t('쉬는 시간', 'Break'),
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                  Text(
                    formatMmSs(
                      saving ? saveGraceRemainingSeconds : remainingSeconds,
                    ),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (saving)
                    Text(
                      '${t('휴식 남음', 'Break left')}: ${formatMmSs(remainingSeconds)}',
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  Text(
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    saving
                        ? t('키보드 잠금 해제 중', 'Keyboard lock is released')
                        : lockFailed
                        ? t(
                            '키보드·마우스 입력이 차단되지 않음',
                            'Keyboard and mouse input are not blocked',
                          )
                        : inputLocked
                        ? t('클릭하면 잠금 설정 열기', 'Click to open lock settings')
                        : t('클릭하면 휴식 설정 열기', 'Click to open break settings'),
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}