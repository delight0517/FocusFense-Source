import 'dart:io';
import 'dart:ffi';
import 'package:win32/win32.dart';
import 'app_logger.dart';
import 'notification_service.dart';
import 'settings_service.dart';
import 'timer_engine.dart';

bool needsSaveBeforeBreak(TimerState state, {required bool restActive}) =>
    state.phase == TimerPhase.focusRunning &&
    !state.isPaused &&
    state.blockReasonLabel == null &&
    state.currentSessionId != null &&
    state.remainingSec > 0 &&
    state.remainingSec <= 120 &&
    !restActive;

class PreBreakWarningService {
  PreBreakWarningService({
    required this.readMarked,
    required this.writeMarked,
    required this.notify,
  });
  final Future<String?> Function() readMarked;
  final Future<void> Function(String) writeMarked;
  final Future<void> Function(int) notify;
  final Set<String> _pending = {};
  static const key = 'pre_break_warning_session_v1';
  static final instance = PreBreakWarningService(
    readMarked: () => SettingsService.instance.getString(key),
    writeMarked: (id) => SettingsService.instance.setString(key, id),
    notify: (remaining) async {
      if (Platform.isWindows) {
        final beep = DynamicLibrary.open('user32.dll')
            .lookupFunction<Int32 Function(Uint32), int Function(int)>(
              'MessageBeep',
            );
        final delivered = beep(MB_ICONEXCLAMATION) != 0;
        AppLogger.instance.info(
          'pre_break_warning: native alert requested=$delivered',
        );
      }
      await NotificationService.instance.show(
        '2분 뒤 쉬는 시간이 시작됩니다',
        '휴식 시작까지 약 ${(remaining / 60).ceil()}분 남았습니다. 작업을 저장해 주세요.',
      );
    },
  );

  Future<void> observe(TimerState state, {required bool restActive}) async {
    if (!needsSaveBeforeBreak(state, restActive: restActive)) return;
    // Strict scheduled locks intentionally keep the Pomodoro clock and its
    // synced phases running. Windows may queue these per-session toasts while
    // the user is asleep/locked, then deliver the backlog together on wake.
    // The red lock surface already communicates the active state, so suppress
    // both the toast and its accompanying beep until that occurrence ends.
    if (await SettingsService.instance.getString('scheduled_lock_active_v1') ==
        'true') {
      return;
    }
    final id = state.currentSessionId!;
    if (!_pending.add(id)) return;
    try {
      if (await readMarked() == id) return;
      // Mark before delivery, so a restart within this same countdown never
      // repeats the sound. The persistent red widget remains visible.
      await writeMarked(id);
      await notify(state.remainingSec);
    } catch (error) {
      AppLogger.instance.warn('pre_break_warning: delivery failed: $error');
    } finally {
      _pending.remove(id);
    }
  }
}
