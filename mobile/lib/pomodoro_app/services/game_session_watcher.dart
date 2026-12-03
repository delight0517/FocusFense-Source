import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_logger.dart';
import 'game_reward_service.dart';
import 'scheduled_lock_controller.dart';
import 'six_vpn_bridge_service.dart';

/// 게임 보상 모드 실행기 ("살아있는 PC방", 2026-07-28) — 지정된 게임 exe가
/// 포그라운드에 있는 동안 [GameRewardController]의 지갑에서 초 단위로 잔액을
/// 깎으면서, 6VPN 쪽에는 짧게(1분) 갱신되는 임시 해제 요청을 계속 보낸다.
///
/// 왜 매번 짧게 갱신하나: Pomodoro가 죽거나 크래시해도 6VPN의 임시 해제는
/// 최대 1분 뒤 스스로 만료돼 다시 차단된다 — 지갑 잔액과 무관하게 게임이 계속
/// 풀려 있는 상태가 남는 사고를 방지(자체 치유). 실제 차단/해제는 항상 6VPN이
/// 소유하고 이 서비스는 "지금 풀어도 되는지"만 판단해 요청만 보낸다.
///
/// 새 Timer.periodic 추가 대신 이 서비스 자신의 하나뿐인 10초 tick으로 포그라운드
/// 확인 + 지갑 소모 + 6VPN 요청을 전부 처리 — CLAUDE.md 성능 예산 원칙(불필요한
/// watchdog 난립 방지)과 같은 이유.
class GameSessionState {
  const GameSessionState({this.active = false, this.remainingSec = 0, this.exeName});
  final bool active;
  final int remainingSec;
  final String? exeName;
}

class GameSessionWatcher extends StateNotifier<GameSessionState> {
  GameSessionWatcher(this._ref) : super(const GameSessionState());

  static const Duration _kPollInterval = Duration(seconds: 10);
  static const int _kExemptionMinutes = 1;

  final Ref _ref;
  Timer? _timer;
  bool _ticking = false;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(_kPollInterval, (_) => unawaited(_tick()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _tick() async {
    if (_ticking) return;
    _ticking = true;
    try {
      final GameRewardConfig config = _ref.read(gameRewardConfigProvider);
      final ScheduledLockState scheduledLock = _ref.read(scheduledLockProvider);
      final bool strictLockActive =
          scheduledLock.isEnforced ||
          SixVpnBridgeService.instance.isStrictScheduledLockActive?.call() ==
              true;
      if (strictLockActive) {
        if (state.active) {
          if (SixVpnBridgeService.instance.isConnected &&
              config.exeNames.isNotEmpty) {
            await SixVpnBridgeService.instance.gameReblock(config.exeNames);
          }
          AppLogger.instance.info(
            'game_session: reblocking ${config.exeNames} while strict scheduled lock is active',
          );
          state = const GameSessionState();
        }
        return;
      }
      if (!config.enabled || config.exeNames.isEmpty) {
        if (state.active) state = const GameSessionState();
        return;
      }
      if (!SixVpnBridgeService.instance.isConnected) {
        if (state.active) state = const GameSessionState();
        return;
      }

      final String? fg = await SixVpnBridgeService.instance.foregroundAppExeName();
      final bool matches = fg != null && config.exeNames.contains(fg.toLowerCase());

      final GameRewardController wallet = _ref.read(gameRewardConfigProvider.notifier);

      if (!matches) {
        if (state.active) {
          AppLogger.instance.info('game_session: $fg left foreground, pausing wallet drain');
          state = const GameSessionState();
        }
        return;
      }

      GameRewardWallet w = await wallet.refresh();
      int availableSec = w.availableSec(config.dailyCapSec);
      if (availableSec <= 0) {
        if (state.active) {
          await SixVpnBridgeService.instance.gameReblock(config.exeNames);
          AppLogger.instance.info('game_session: wallet empty, reblocking ${config.exeNames}');
        }
        state = const GameSessionState();
        return;
      }

      // 지금 켜져 있는 동안 실제로 소모한 만큼만 차감 — 이번 tick 간격만큼.
      final int spend = _kPollInterval.inSeconds < availableSec ? _kPollInterval.inSeconds : availableSec;
      await wallet.consumeSeconds(spend);
      w = await wallet.refresh();
      availableSec = w.availableSec(config.dailyCapSec);

      await SixVpnBridgeService.instance.gameUnblock(config.exeNames, minutes: _kExemptionMinutes);

      state = GameSessionState(active: availableSec > 0, remainingSec: availableSec, exeName: fg);

      if (availableSec <= 0) {
        await SixVpnBridgeService.instance.gameReblock(config.exeNames);
        AppLogger.instance.info('game_session: wallet just ran out, reblocking ${config.exeNames}');
      }
    } catch (e) {
      AppLogger.instance.warn('game_session: tick failed: $e');
    } finally {
      _ticking = false;
    }
  }
}

final StateNotifierProvider<GameSessionWatcher, GameSessionState> gameSessionProvider =
    StateNotifierProvider<GameSessionWatcher, GameSessionState>((Ref ref) => GameSessionWatcher(ref));
