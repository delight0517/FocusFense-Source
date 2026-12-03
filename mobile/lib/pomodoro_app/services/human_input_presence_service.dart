import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';
import 'shared_presence_policy.dart';

/// Fixed address of the genuine-input counter, reserved by [
/// HumanInputPresenceService.install] via `VirtualAlloc`.
///
/// It has to be a `const` rather than a normal field because
/// [_lowLevelKeyboardProc] runs under [NativeCallable.isolateGroupBound],
/// which forbids the callback from touching any static or global field that
/// is not shared across the isolate group — reading a `Pointer` out of a
/// Dart field would throw on every keystroke. A `const` int is shareable, so
/// the callback reconstitutes the pointer from it with no field access at
/// all. Deliberately different from any address used elsewhere so two
/// processes/hooks can never contend for the same page.
const int _kGenuineInputSlotAddr = 0x00004B0000000000;

Map<String, Object?> buildHumanInputPresenceSnapshot({
  required bool hookInstalled,
  required bool hasObservedGenuineInput,
  required int nowEpochMs,
  required int idleMs,
  String inputSource = 'physical-input',
}) {
  if ((!hookInstalled && inputSource != 'controller-input') ||
      !hasObservedGenuineInput ||
      idleMs < 0 ||
      (inputSource != 'physical-input' && inputSource != 'controller-input')) {
    return <String, Object?>{'source': 'unavailable'};
  }
  return <String, Object?>{
    'source': inputSource,
    'lastHumanInputAt': nowEpochMs - idleMs,
  };
}

/// Observer hook: counts REAL hardware keystrokes, never blocks anything.
///
/// Rewritten 2026-08-24 to satisfy `isolateGroupBound`'s "trivially
/// shareable" contract — see [HumanInputPresenceService.install]. It now only
/// compares a `const` and does one read-modify-write through a `const`
/// address; it no longer calls back into the service (a static field access)
/// nor `CallNextHookEx` (a lazy top-level final in package:win32). Both of
/// those would throw here, and the throw is silent: the callback would just
/// return `exceptionalReturn` and the counter would never move, leaving the
/// feature looking healthy while reporting "no input, ever".
///
/// Returning 0 is the documented "not handled" result, so the keystroke still
/// reaches every other hook (including KeyboardBlockService's strict lock)
/// and the foreground app.
int _lowLevelKeyboardProc(int nCode, int wParam, int lParam) {
  if (nCode >= 0) {
    final Pointer<KBDLLHOOKSTRUCT> info = Pointer<KBDLLHOOKSTRUCT>.fromAddress(lParam);
    // LLKHF_INJECTED (bit 4): set for SendInput/keybd_event-originated
    // events — exactly what an AI agent driving its own terminal/editor
    // uses. Unset means a real hardware keypress.
    if (info.ref.flags & LLKHF_INJECTED == 0) {
      final Pointer<Uint32> slot = Pointer<Uint32>.fromAddress(_kGenuineInputSlotAddr);
      slot.value = slot.value + 1;
    }
  }
  return 0;
}

int _lowLevelMouseProc(int nCode, int wParam, int lParam) {
  if (nCode >= 0) {
    // MSLLHOOKSTRUCT.flags follows POINT and mouseData (three DWORDs).
    // LLMHF_INJECTED marks SendInput/mouse_event traffic.
    final int flags = Pointer<Uint32>.fromAddress(lParam + 12).value;
    if (flags & 0x1 == 0) {
      final Pointer<Uint32> slot =
          Pointer<Uint32>.fromAddress(_kGenuineInputSlotAddr);
      slot.value = slot.value + 1;
    }
  }
  return 0;
}

/// System-wide "is a human physically at the keyboard right now" signal —
/// the fix for @incident 2026-07-27g/i: `GetLastInputInfo` (what
/// [AutoTimerService]/[FocusIdleGuardService]/[BreakWorkThroughController]
/// used before) reports the last input tick regardless of origin, so an AI
/// coding assistant's own `SendInput` calls (typing into its own terminal,
/// moving the mouse to click something, etc.) look byte-for-byte identical
/// to a real keypress. That made "AI 앱을 켜두면 자동으로 집중이 시작된다" (AI activity
/// alone triggers auto-start) and "AI가 작업하는 동안 내가 자리비움으로 처리된다" (can't
/// tell AI-driven activity apart from genuine absence either) both
/// impossible to fix correctly with foreground-app exclusion heuristics —
/// those wrongly penalized the user's own real typing into an AI app too.
///
/// `WH_KEYBOARD_LL` and `WH_MOUSE_LL` receive injected flags per event —
/// Windows itself marks which events came from `SendInput` vs physical input.
/// This is the actual, reliable signal; downstream consumers read
/// [msSinceLastGenuineInput] instead of calling `GetLastInputInfo` directly.
///
/// @incident 2026-07-28: this used to ALSO install a `WH_MOUSE_LL` hook.
/// Both hooks crashed because their callbacks used `NativeCallable.isolateLocal`
/// from a Windows hook thread, which violates that API's thread contract.
/// That was corrected on 2026-08-24 with `isolateGroupBound` callbacks that
/// touch only the fixed native counter page. The mouse hook is required so
/// mouse-only activity resumes a focus timer paused by [FocusIdleGuardService].
///
/// Earlier analysis blamed callback volume, but the root cause was the
/// `NativeCallable.isolateLocal` API contract: Windows invokes low-level hook
/// callbacks off the Dart mutator thread, and that API deliberately aborts
/// when called from another thread. The same issue affected
/// [KeyboardBlockService].
///
/// The fix has two halves, both required:
///  1. `isolateGroupBound` instead of `isolateLocal` — its contract is "can be
///     invoked from any thread" and it still returns a value synchronously,
///     which a hook proc must. (`.listener`, the old TODO suggestion, cannot
///     work: it is void-only, so it can never hand Windows an `LRESULT`.)
///  2. The callback keeps NO Dart state. `isolateGroupBound` also requires the
///     callback be trivially shareable — touching a static/global field throws.
///     The old proc did exactly that (it reached the singleton to stamp
///     [_lastGenuineInputTickMs]), and the throw is SILENT: it would just
///     return `exceptionalReturn` forever, so the feature would look healthy
///     while reporting "no genuine input, ever". So the proc now only bumps a
///     counter in a page reserved at a `const` address, and [_sampleCounter]
///     turns "the counter moved" into a timestamp from the Dart side.
///
/// Keyboard callback behavior was verified end-to-end in an isolated harness
/// that never blocked a key:
/// `isolateLocal` reproduced `0xC0000409` exactly; `isolateGroupBound`
/// survived; a deliberate-fault probe proved the callback really executes on
/// Windows' thread; and the counter build recorded 60 injected events (exactly
/// what the driver script sent) alongside 74 genuine hardware keystrokes —
/// i.e. the injected-vs-real split this service exists for works.
///
/// If the counter page can't be reserved at its fixed base, [install] declines
/// to hook at all and [msSinceLastGenuineInput] keeps using its
/// `GetLastInputInfo` fallback — the pre-revival behavior.
class HumanInputPresenceService {
  HumanInputPresenceService._();
  static final HumanInputPresenceService instance = HumanInputPresenceService._();

  int _hKeyboardHook = 0;
  int _hMouseHook = 0;
  bool _counterPageReserved = false;
  bool _suspendedForEmergencyDesktop = false;
  NativeCallable<HOOKPROC>? _keyboardCallable;
  NativeCallable<HOOKPROC>? _mouseCallable;
  int _lastGenuineInputTickMs = 0;
  int _genuineInputGeneration = 0;
  int _lastSeenCounter = 0;
  bool _hasObservedGenuineInput = false;
  String _lastGenuineInputSource = 'physical-input';
  final XInputPacketTracker _xInputPacketTracker = XInputPacketTracker();
  Timer? _sampler;

  bool get isInstalled => _hKeyboardHook != 0 || _hMouseHook != 0;

  /// True only after the injected-input-filtered hardware hook observes an event.
  bool get hasObservedGenuineInput => _hasObservedGenuineInput;
  String get lastGenuineInputSource => _lastGenuineInputSource;
  int get genuineInputGeneration => _genuineInputGeneration;

  /// Input tick used to distinguish work that starts after Task Manager
  /// gives the desktop back. When the injection-aware hooks are unavailable,
  /// fall back to the system's last-input tick.
  int get latestEmergencyInputTick {
    if (isInstalled) return _lastGenuineInputTickMs;
    return (GetTickCount() - _msSinceAnyInputFallback()) & 0xFFFFFFFF;
  }

  bool hasEmergencyInputSince({
    required int generation,
    required int fallbackTick,
  }) {
    if (isInstalled) return _genuineInputGeneration > generation;
    return latestEmergencyInputTick != fallbackTick;
  }

  void install() {
    if (_suspendedForEmergencyDesktop) return;
    if (isInstalled) return;
    _lastGenuineInputTickMs = GetTickCount();
    try {
      final int hMod = GetModuleHandle(nullptr);

      // Reserve the counter page the hook writes to. It must land at exactly
      // the const address, because that const is the only way the callback
      // can reach it (see _kGenuineInputSlotAddr). If the OS hands back a
      // different base, don't install at all — msSinceLastGenuineInput()
      // then keeps using its GetLastInputInfo fallback, which is the same
      // behavior as before this service was revived.
      final Pointer<NativeType> slot = VirtualAlloc(
        Pointer<Void>.fromAddress(_kGenuineInputSlotAddr),
        8,
        MEM_COMMIT | MEM_RESERVE,
        PAGE_READWRITE,
      );
      if (slot.address != _kGenuineInputSlotAddr) {
        if (slot.address != 0) VirtualFree(slot, 0, MEM_RELEASE);
        AppLogger.instance.warn(
          'human_input_presence: could not reserve counter page at the fixed base '
          '(got 0x${slot.address.toRadixString(16)}) — staying on the GetLastInputInfo fallback',
        );
        _startSampler();
        return;
      }
      _counterPageReserved = true;
      Pointer<Uint32>.fromAddress(_kGenuineInputSlotAddr).value = 0;
      _lastSeenCounter = 0;

      final NativeCallable<HOOKPROC> kCallable = NativeCallable<HOOKPROC>.isolateGroupBound(
        _lowLevelKeyboardProc,
        exceptionalReturn: 0,
      );
      final int kHook = SetWindowsHookEx(WH_KEYBOARD_LL, kCallable.nativeFunction, hMod, 0);
      if (kHook == 0) {
        AppLogger.instance.warn('human_input_presence: keyboard SetWindowsHookEx failed');
        kCallable.close();
      } else {
        _keyboardCallable = kCallable;
        _hKeyboardHook = kHook;
      }

      final NativeCallable<HOOKPROC> mCallable =
          NativeCallable<HOOKPROC>.isolateGroupBound(
        _lowLevelMouseProc,
        exceptionalReturn: 0,
      );
      final int mHook = SetWindowsHookEx(14, mCallable.nativeFunction, hMod, 0);
      if (mHook == 0) {
        AppLogger.instance.warn('human_input_presence: mouse SetWindowsHookEx failed');
        mCallable.close();
      } else {
        _mouseCallable = mCallable;
        _hMouseHook = mHook;
      }

      // Both callbacks only bump the shared native counter; Dart samples it
      // on the main isolate once per second.
      _startSampler();
      AppLogger.instance.info(
        'human_input_presence: installed (keyboard=${_hKeyboardHook != 0}, mouse=${_hMouseHook != 0})',
      );
    } catch (e) {
      AppLogger.instance.warn('human_input_presence: install failed: $e');
      _startSampler();
    }
  }

  void _startSampler() {
    _sampler?.cancel();
    _sampler = Timer.periodic(
      // The native low-level hooks count every input event without waking
      // Dart. Sampling once per second is enough to refresh the timestamp and
      // XInput state while avoiding nine of every ten polling rounds.
      const Duration(seconds: 1),
      (_) => _sampleCounter(),
    );
  }

  void uninstall() {
    _sampler?.cancel();
    _sampler = null;
    if (_hKeyboardHook != 0) {
      try {
        UnhookWindowsHookEx(_hKeyboardHook);
      } catch (_) {}
      _hKeyboardHook = 0;
      _keyboardCallable?.close();
      _keyboardCallable = null;
    }
    if (_hMouseHook != 0) {
      try {
        UnhookWindowsHookEx(_hMouseHook);
      } catch (_) {}
      _hMouseHook = 0;
      _mouseCallable?.close();
      _mouseCallable = null;
    }
    _xInputPacketTracker.reset();
    if (_counterPageReserved) {
      VirtualFree(Pointer<Void>.fromAddress(_kGenuineInputSlotAddr), 0, MEM_RELEASE);
      _counterPageReserved = false;
    }
  }

  /// A low-level mouse hook must not remain on the system input path while
  /// Task Manager starts or the user is recovering from an unresponsive game.
  /// The existing GetLastInputInfo fallback keeps idle detection functional.
  void suspendForEmergencyDesktop() {
    if (_suspendedForEmergencyDesktop) return;
    _suspendedForEmergencyDesktop = true;
    uninstall();
    AppLogger.instance.warn('human_input_presence: hooks suspended for emergency desktop');
  }

  void resumeAfterEmergencyDesktop() {
    if (!_suspendedForEmergencyDesktop) return;
    _suspendedForEmergencyDesktop = false;
    install();
    AppLogger.instance.info('human_input_presence: hooks resumed after emergency desktop');
  }

  /// Reads the hook's counter; any increase since the last sample means real
  /// hardware input arrived during that window.
  void _sampleCounter() {
    if (isInstalled) {
      final int now = Pointer<Uint32>.fromAddress(_kGenuineInputSlotAddr).value;
      if (now != _lastSeenCounter) {
        _lastSeenCounter = now;
        _recordHumanInput('physical-input');
      }
    }
    for (int index = 0; index < 4; index++) {
      final Pointer<XINPUT_STATE> state = calloc<XINPUT_STATE>();
      try {
        if (XInputGetState(index, state) != 0) {
          _xInputPacketTracker.observe(
            controllerIndex: index,
            packetNumber: null,
            hasActiveState: false,
          );
          continue;
        }
        if (_xInputPacketTracker.observe(
          controllerIndex: index,
          packetNumber: state.ref.dwPacketNumber,
          hasActiveState: _hasActiveXInputState(state.ref.Gamepad),
        )) {
          _recordHumanInput('controller-input');
        }
      } catch (_) {
        _xInputPacketTracker.observe(
          controllerIndex: index,
          packetNumber: null,
          hasActiveState: false,
        );
      } finally {
        calloc.free(state);
      }
    }
  }

  void _recordHumanInput(String source) {
    _lastGenuineInputTickMs = GetTickCount();
    _genuineInputGeneration++;
    _hasObservedGenuineInput = true;
    _lastGenuineInputSource = source;
  }

  bool _hasActiveXInputState(XINPUT_GAMEPAD gamepad) =>
      gamepad.wButtons != 0 ||
      gamepad.bLeftTrigger > 30 ||
      gamepad.bRightTrigger > 30 ||
      gamepad.sThumbLX.abs() > 7849 ||
      gamepad.sThumbLY.abs() > 7849 ||
      gamepad.sThumbRX.abs() > 8689 ||
      gamepad.sThumbRY.abs() > 8689;

  /// Milliseconds since the last keyboard/mouse input.
  ///
  /// When either hook is installed this is the precise, injection-aware
  /// signal (physical keyboard or mouse input only). When neither hook is
  /// installed this falls back to `GetLastInputInfo`.
  ///
  /// @incident 2026-07-28 ("애초에 시작이 안돼"): this used to return a
  /// sentinel `1 << 30` ("effectively forever ago") whenever the hook
  /// wasn't installed, on the reasoning that callers should fail safe
  /// toward "treat as idle". But once the hook had to be disabled for
  /// crash-looping, that sentinel meant [AutoTimerService] saw a
  /// ~12-day idle gap on every single tick and reset its activity streak
  /// every 2 seconds forever — so auto-start could never fire under any
  /// circumstances, and the user's "오늘 누적" stayed 00:00 permanently
  /// because no session was ever created. Failing safe toward "idle" is
  /// the right call for a feature that BLOCKS on this signal (never lock
  /// someone out based on a signal you don't have), but this signal's
  /// consumers are the opposite — they START things — so an unavailable
  /// signal silently disabled the whole feature instead. The fallback
  /// counts AI-injected input as activity (which is exactly what this
  /// service exists to avoid), so it is a real accuracy regression — but
  /// a feature that works with a known caveat beats one that provably
  /// cannot fire at all.
  int msSinceLastGenuineInput() {
    if (!isInstalled) {
      final int fallbackIdleMs = _msSinceAnyInputFallback();
      if (!_hasObservedGenuineInput) return fallbackIdleMs;
      final int observedIdleMs =
          (GetTickCount() - _lastGenuineInputTickMs) & 0xFFFFFFFF;
      return observedIdleMs < fallbackIdleMs ? observedIdleMs : fallbackIdleMs;
    }
    // GetTickCount wraps to 0 after ~49.7 days uptime — mask to unsigned
    // 32-bit arithmetic same as the GetLastInputInfo call sites this
    // replaces, so a wrap mid-session doesn't read as a huge fake gap.
    return (GetTickCount() - _lastGenuineInputTickMs) & 0xFFFFFFFF;
  }

  /// `GetLastInputInfo`-based fallback: last input of ANY origin, including
  /// `SendInput` from an AI assistant. Used only while the hook is
  /// unavailable — see [msSinceLastGenuineInput].
  int _msSinceAnyInputFallback() {
    final Pointer<LASTINPUTINFO> info = calloc<LASTINPUTINFO>();
    try {
      info.ref.cbSize = sizeOf<LASTINPUTINFO>();
      if (GetLastInputInfo(info) == 0) return 1 << 30;
      return (GetTickCount() - info.ref.dwTime) & 0xFFFFFFFF;
    } catch (_) {
      return 1 << 30;
    } finally {
      calloc.free(info);
    }
  }
}
