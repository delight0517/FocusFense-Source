import 'package:tray_manager/tray_manager.dart';

import 'app_logger.dart';
import 'emergency_unlock_service.dart';

/// Thin wrapper around `tray_manager` — sets the icon + context menu.
/// Actual menu-click handling is wired up in main.dart via a
/// TrayListener so it has access to the WindowModeController/TimerEngine.
class TrayService {
  TrayService._();
  static final TrayService instance = TrayService._();

  Future<void> init({
    required bool onBreak,
    bool breakPauseEnabled = true,
  }) async {
    try {
      // Same generated icon used for the exe/taskbar (see
      // windows/runner/resources/app_icon.ico, produced by
      // flutter_launcher_icons from assets/app_icon.png) — mirrored into
      // the Flutter asset bundle as assets/app_icon.ico so tray_manager
      // can resolve it the same way the sibling 6VPN app does.
      await trayManager.setIcon('assets/app_icon.ico');
      await setMenu(onBreak: onBreak, breakPauseEnabled: breakPauseEnabled);
      AppLogger.instance.info('tray: initialized');
    } catch (e) {
      AppLogger.instance.warn('tray: init failed: $e');
    }
  }

  Future<void> setMenu({
    required bool onBreak,
    bool breakPauseEnabled = true,
  }) async {
    final bool unlockPending = EmergencyUnlockService.instance.isPending;
    final List<MenuItem> items = <MenuItem>[
      MenuItem(key: 'open_main', label: '타이머 열기'),
      // 2026-09-03: hide skip option when breakPauseEnabled is false
      // (synced from Mac via cloud_account_service). Showing a menu item
      // that then silently does nothing is confusing — just don't show it.
      if (onBreak && breakPauseEnabled)
        MenuItem(key: 'skip_break', label: '지금 쉬는 시간 건너뛰기'),
      MenuItem.separator(),
      // Always present (not gated on onBreak/strict-lock state) — the
      // whole point is being findable in a hurry without hunting through
      // settings first. See EmergencyUnlockService's doc for why this is
      // the only in-app escape that a keyboard block can't swallow.
      if (unlockPending)
        MenuItem(
          key: 'emergency_unlock_cancel',
          label:
              '비상 해제 대기중 (${EmergencyUnlockService.instance.remaining.inMinutes + 1}분) — 취소',
        )
      else
        MenuItem(key: 'emergency_unlock', label: '비상 해제'),
      MenuItem.separator(),
      MenuItem(key: 'force_quit', label: '강제 종료 (타이머 저장)'),
      MenuItem(key: 'quit', label: '종료'),
    ];
    await trayManager.setContextMenu(Menu(items: items));
  }
}
