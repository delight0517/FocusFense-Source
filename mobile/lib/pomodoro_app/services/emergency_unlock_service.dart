import 'dart:async';

import 'package:flutter/material.dart';

import 'app_logger.dart';
import 'cloud_account_service.dart';
import 'keyboard_block_service.dart';
import 'settings_service.dart';

/// In-app "panic button" for the strict keyboard lock (2026-07-31,
/// MVP_LAUNCH_CHECKLIST.md Q4-2) — the only way someone WITHOUT Claude Code
/// (a family member, a friend the app is shared with) can get out of a
/// strict-lock break on their own. `KeyboardBlockService`'s `WH_KEYBOARD_LL`
/// hook deliberately swallows every real hardware keystroke while active
/// (see its doc), so no keyboard shortcut can ever reach this — only the
/// tray context menu (mouse clicks aren't blocked) can trigger it.
///
/// Three layers of deliberate friction, same idea as `emergency_unlock.ps1`
/// but reachable without an external script or Claude Code:
///   1. A confirm dialog.
///   2. A press-and-hold button (can't be fired by an accidental click).
///   3. The actual unlock only takes effect [_kUnlockDelay] later, not
///      immediately — so a self-imposed lock (the whole point of the
///      feature) can't be undone by one impulsive decision either.
/// Persisted to settings so a pending unlock survives an app restart (e.g.
/// the watchdog reviving a crashed instance) — [resumeIfPending] re-arms the
/// timer for whatever time is left.
class EmergencyUnlockService {
  EmergencyUnlockService._();
  static final EmergencyUnlockService instance = EmergencyUnlockService._();

  static const Duration kUnlockDelay = Duration(minutes: 5);

  final SettingsService _settings = SettingsService.instance;

  DateTime? _pendingApplyAt;
  Timer? _timer;

  bool get isPending => _pendingApplyAt != null;

  Duration get remaining {
    final DateTime? at = _pendingApplyAt;
    if (at == null) return Duration.zero;
    final Duration d = at.difference(DateTime.now());
    return d.isNegative ? Duration.zero : d;
  }

  /// Call once at startup (after settings/DB init) — re-arms a pending
  /// unlock left over from before a restart.
  Future<void> resumeIfPending() async {
    final int applyAtMs = await _settings.getInt(SettingsService.kEmergencyUnlockApplyAtEpochMs, 0);
    if (applyAtMs <= 0) return;
    final DateTime applyAt = DateTime.fromMillisecondsSinceEpoch(applyAtMs);
    _pendingApplyAt = applyAt;
    final Duration remainingNow = applyAt.difference(DateTime.now());
    AppLogger.instance.info('emergency_unlock: resuming pending unlock, ${remainingNow.inSeconds}s left');
    _timer?.cancel();
    _timer = Timer(remainingNow.isNegative ? Duration.zero : remainingNow, _applyUnlock);
  }

  /// Shows the confirm → hold-to-confirm flow. No-op if already pending
  /// (the tray menu should show the cancel item instead in that case).
  Future<void> requestUnlock(BuildContext context) async {
    if (isPending) return;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('비상 해제할까요?'),
        content: Text(
          '지금 확인하면 ${kUnlockDelay.inMinutes}분 뒤에 실제로 잠금이 풀립니다(즉시 풀리지 '
          '않습니다). 그동안 마음이 바뀌면 트레이 메뉴에서 취소할 수 있습니다.',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('계속')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final bool held = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (BuildContext ctx) => const _HoldToConfirmDialog(),
        ) ??
        false;
    if (!held) return;

    _schedule(kUnlockDelay);
  }

  /// Called from the tray menu's "취소" item while a request is pending.
  Future<void> cancelPending() async {
    if (!isPending) return;
    _timer?.cancel();
    _timer = null;
    _pendingApplyAt = null;
    await _settings.setInt(SettingsService.kEmergencyUnlockApplyAtEpochMs, 0);
    AppLogger.instance.info('emergency_unlock: pending request cancelled');
  }

  void _schedule(Duration delay) {
    final DateTime applyAt = DateTime.now().add(delay);
    _pendingApplyAt = applyAt;
    unawaited(_settings.setInt(SettingsService.kEmergencyUnlockApplyAtEpochMs, applyAt.millisecondsSinceEpoch));
    AppLogger.instance.info('emergency_unlock: scheduled for $applyAt');
    _timer?.cancel();
    _timer = Timer(delay, _applyUnlock);
  }

  Future<void> _applyUnlock() async {
    AppLogger.instance.warn('emergency_unlock: applying — disabling lock features');

    final bool prevLockFeatureDisabled = await _settings.getBool(SettingsService.kLockFeatureDisabled, false);
    final bool prevBreakStrictLockEnabled = await _settings.getBool(SettingsService.kBreakStrictLockEnabled, false);
    final bool prevAutoTimerEnabled = await _settings.getBool(SettingsService.kAutoTimerEnabled, false);
    await _settings.setBool(SettingsService.kEmergencyPrevLockFeatureDisabled, prevLockFeatureDisabled);
    await _settings.setBool(SettingsService.kEmergencyPrevBreakStrictLockEnabled, prevBreakStrictLockEnabled);
    await _settings.setBool(SettingsService.kEmergencyPrevAutoTimerEnabled, prevAutoTimerEnabled);

    await _settings.setBool(SettingsService.kLockFeatureDisabled, true);
    await _settings.setBool(SettingsService.kBreakStrictLockEnabled, false);
    await _settings.setBool(SettingsService.kAutoTimerEnabled, false);
    // Bump + push immediately — an emergency unlock on THIS device turning
    // strict lock off is exactly the kind of change that must reach the
    // other device too (see settings_tab.dart's _setStrictLockEnabledSynced
    // doc — same updatedAt-gated field, so a panic-unlock here doesn't get
    // silently overwritten by a stale remote value later, and does clear
    // the other side's copy of the setting).
    await _settings.setInt(SettingsService.kBreakStrictLockUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    CloudAccountService.instance.schedulePush();

    KeyboardBlockService.instance.uninstall(forBreakEnd: true);

    _pendingApplyAt = null;
    _timer = null;
    await _settings.setInt(SettingsService.kEmergencyUnlockApplyAtEpochMs, 0);
    AppLogger.instance.warn('emergency_unlock: applied — keyboard hook released, lock features disabled');
  }
}

class _HoldToConfirmDialog extends StatefulWidget {
  const _HoldToConfirmDialog();

  @override
  State<_HoldToConfirmDialog> createState() => _HoldToConfirmDialogState();
}

class _HoldToConfirmDialogState extends State<_HoldToConfirmDialog> with SingleTickerProviderStateMixin {
  static const Duration _holdDuration = Duration(seconds: 4);

  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: _holdDuration);
    _controller.addStatusListener((AnimationStatus status) {
      if (status == AnimationStatus.completed && mounted) {
        Navigator.of(context).pop(true);
      }
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('버튼을 계속 눌러 유지하세요'),
      content: SizedBox(
        width: 260,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('실수로 시작한 게 아닌지 확인하기 위한 절차입니다.'),
            const SizedBox(height: 16),
            GestureDetector(
              onLongPressStart: (_) => _controller.forward(),
              onLongPressEnd: (_) => _controller.reverse(),
              onLongPressCancel: () => _controller.reverse(),
              child: Container(
                height: 56,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    AnimatedBuilder(
                      animation: _controller,
                      builder: (BuildContext context, Widget? child) {
                        return FractionallySizedBox(
                          alignment: Alignment.centerLeft,
                          widthFactor: _controller.value,
                          child: Container(
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.error,
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                        );
                      },
                    ),
                    const Text('꾹 누르고 있기'),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('취소')),
      ],
    );
  }
}
