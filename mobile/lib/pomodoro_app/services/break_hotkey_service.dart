import 'package:flutter/services.dart';
import 'package:hotkey_manager/hotkey_manager.dart';

import 'app_logger.dart';

/// Global "skip this break" hotkey (Ctrl+Alt+S) — registered as a real
/// OS-level hotkey (`HotKeyScope.system`), so it fires no matter what:
/// full block screen, the click-through border reminder (where there is
/// no clickable UI at all), or even another app in focus. This is the
/// answer to "there's no way to cancel a break" — previously the only
/// escape hatches were buttons that either didn't exist yet in every
/// state, or were unreachable once the window went click-through.
class BreakHotkeyService {
  BreakHotkeyService._();
  static final BreakHotkeyService instance = BreakHotkeyService._();

  static final HotKey _skipHotKey = HotKey(
    key: PhysicalKeyboardKey.keyS,
    modifiers: <HotKeyModifier>[HotKeyModifier.control, HotKeyModifier.alt],
    scope: HotKeyScope.system,
  );

  bool _registered = false;

  Future<void> registerSkip(void Function() onSkip) async {
    if (_registered) return;
    try {
      await hotKeyManager.register(_skipHotKey, keyDownHandler: (_) => onSkip());
      _registered = true;
      AppLogger.instance.info('break_hotkey: registered Ctrl+Alt+S skip-break hotkey');
    } catch (e) {
      AppLogger.instance.warn('break_hotkey: register failed: $e');
    }
  }

  Future<void> unregisterSkip() async {
    if (!_registered) return;
    try {
      await hotKeyManager.unregister(_skipHotKey);
    } catch (e) {
      AppLogger.instance.warn('break_hotkey: unregister failed: $e');
    }
    _registered = false;
  }
}
