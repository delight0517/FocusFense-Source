import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'app_logger.dart';
import 'settings_service.dart';
import 'six_vpn_bridge_service.dart';

const int _kKeyRead = 0x20019; // KEY_READ
const int _kErrorSuccess = 0;
const int _kErrorNoMoreItems = 259;

/// "통화 중 강제 잠금 해제" — 2026-08-03 user request, prompted by @incident
/// "디코로 액티브하게 통화 중이었는데 컴터를 잠갔다": screen-lock and strict-lock
/// (keyboard block) both fired mid-Discord-call because no mechanism ever
/// checked what app the user was actually using before locking. The existing
/// exemptions (LockExceptionService's chat/API intents, NoLockScheduleService's
/// recurring weekly windows) both require the user to have proactively set
/// something up in advance — neither reacts to "I am, right now, in a call".
///
/// @incident 2026-08-03b ("통화 중인데 대체 왜 휴식을 강제로 한거야"): this used to
/// check ONLY the current foreground app — documented as a known tradeoff at
/// the time, but it recurred almost immediately: the break that locked the
/// PC was mirrored in from Mac (`mac_sync: remote started break -> mirroring
/// locally`) while the user was on a call running in the BACKGROUND (call app
/// not focused — most calls run this way, since you're usually alt-tabbed
/// into whatever you're actually doing). A foreground-only check structurally
/// cannot catch that. Now checks every RUNNING process (not just the focused
/// one) via `K32EnumProcesses` + `QueryFullProcessImageName` — no new
/// polling loop, called only at the exact moment a lock decision is made,
/// same as before.
class CallExemptionService {
  CallExemptionService._();
  static final CallExemptionService instance = CallExemptionService._();

  final SettingsService _settings = SettingsService.instance;

  // Added KakaoTalk (very commonly used for voice/video calls in Korea —
  // the exact gap that caused the 2026-08-03b incident) plus a few other
  // widely-used call apps missing from the original list.
  static const String _kDefaultApps = 'Discord.exe,Zoom.exe,Teams.exe,ms-teams.exe,Skype.exe,'
      'KakaoTalk.exe,Slack.exe,WhatsApp.exe,Telegram.exe,Line.exe,FaceTime.exe';

  /// True if a call app is exempting the current lock decision — callers
  /// should skip locking (and log why) when this returns true.
  ///
  /// @incident 2026-08-21 ("디스코드가 실행중인 것만으로 통화중이라고 생각해서
  /// 난처해"): the original version below exempted on mere *process presence*
  /// (foreground app, or any matching exe running in the background) —
  /// Discord sitting open all day with no active voice channel was
  /// indistinguishable from an actual call, so the timer refused to ever
  /// lock/enforce a break while Discord was simply open. Now requires the
  /// *microphone* to actually be in use by that process, via Windows' own
  /// mic-privacy consent store (`CapabilityAccessManager\ConsentStore`,
  /// updated by the OS itself whenever an app opens/closes a mic capture
  /// stream — `LastUsedTimeStop == 0` means still recording right now). This
  /// is a real "on a call" signal instead of "has the app open".
  /// Falls back to the old process-presence check only if the mic-usage
  /// registry key is entirely unreadable (e.g. some non-default privacy
  /// config) — a call still gets *some* protection rather than none, but the
  /// mic check is tried first and is what actually fires in the normal case.
  Future<bool> isInCallNow() async {
    final bool enabled = await _settings.getBool(SettingsService.kCallExemptionEnabled, true);
    if (!enabled) return false;

    final String csv = await _settings.getString(SettingsService.kCallExemptionApps, _kDefaultApps) ?? _kDefaultApps;
    final Set<String> exemptExes = csv
        .split(',')
        .map((String s) => s.trim().toLowerCase())
        .where((String s) => s.isNotEmpty)
        .toSet();
    if (exemptExes.isEmpty) return false;

    // Primary signal: is a matching app's exe actually recording right now?
    final _MicCheckResult micResult = _findExemptProcessUsingMic(exemptExes);
    if (micResult.matchedExe != null) {
      AppLogger.instance.info(
        'call_exemption: "${micResult.matchedExe}" is actively using the microphone — suppressing lock',
      );
      return true;
    }
    // Secondary signal: an exempt app has a live Windows render-audio session.
    // This catches receive-only or muted-microphone calls without treating a merely
    // running Discord process as a call. COM inspection runs out of process so an
    // audio driver/session failure cannot stall the lock decision or Flutter UI.
    final String? audioExe = await _findExemptProcessWithActiveAudio(exemptExes);
    if (audioExe != null) {
      AppLogger.instance.info(
        'call_exemption: "$audioExe" has an active audio session — suppressing lock',
      );
      return true;
    }
    if (micResult.registryReadable) {
      AppLogger.instance.info(
        'call_exemption: no exempt app has active microphone or output audio — not suppressing lock',
      );
      return false;
    }

    // Registry unreadable (rare) — fall back to the old, weaker signal so a
    // real call still gets some protection instead of none.
    //
    // @incident 2026-08-21c (found while debugging "lock 이 파손적이야" mid-break):
    // this used to also fall back to [_findRunningExemptProcess] — exempting
    // on mere background presence, e.g. KakaoTalk sitting open with no call —
    // which is exactly the 2026-08-21 "Discord just being open" bug above,
    // just re-introduced one branch down. The registry can go unreadable for
    // reasons that have nothing to do with a real call (observed: two rapid
    // app kill/restarts in a row), so falling back all the way to
    // process-presence defeats the whole point of the mic check. Foreground
    // is still trusted here (the user is actively looking at the call app
    // right now, a much stronger signal than "it's merely running").
    AppLogger.instance.warn('call_exemption: mic-usage registry unreadable, falling back to foreground-app check only');
    final String? fg = await SixVpnBridgeService.instance.foregroundAppExeName();
    if (fg != null && exemptExes.contains(fg.toLowerCase())) {
      AppLogger.instance.info('call_exemption: foreground app "$fg" matches call-exempt list — suppressing lock');
      return true;
    }

    return false;
  }

  Future<String?> _findExemptProcessWithActiveAudio(Set<String> exemptExes) async {
    if (!Platform.isWindows || exemptExes.isEmpty) return null;
    final String probe = '${File(Platform.resolvedExecutable).parent.path}\\call_session_probe.exe';
    if (!await File(probe).exists()) {
      AppLogger.instance.warn('call_exemption: audio-session probe is unavailable');
      return null;
    }
    Process? child;
    try {
      child = await Process.start(
        probe,
        exemptExes.toList(growable: false),
        runInShell: false,
      );
      final Future<String> stdout = child.stdout.transform(systemEncoding.decoder).join();
      child.stderr.drain<void>();
      final int exitCode = await child.exitCode.timeout(const Duration(seconds: 2));
      if (exitCode != 0) {
        AppLogger.instance.warn('call_exemption: audio-session probe exited with $exitCode');
        return null;
      }
      for (final String line in (await stdout).split(RegExp(r'[\\r\\n]+'))) {
        final String exe = line.trim().toLowerCase();
        if (exemptExes.contains(exe)) return exe;
      }
    } on TimeoutException {
      child?.kill();
      AppLogger.instance.warn('call_exemption: audio-session probe timed out and was stopped');
    } on ProcessException catch (e) {
      AppLogger.instance.warn('call_exemption: unable to run audio-session probe: $e');
    } catch (e) {
      AppLogger.instance.warn('call_exemption: audio-session probe failed: $e');
    }
    return null;
  }

  /// Scans `HKCU\...\CapabilityAccessManager\ConsentStore\microphone\NonPackaged`
  /// — the registry tree Windows itself maintains, one subkey per exe path
  /// that has ever captured audio, updated live as apps start/stop
  /// recording. A subkey's `LastUsedTimeStop` value is `0` while that app is
  /// actively recording, and a nonzero FILETIME once it stops. Only covers
  /// classic Win32 apps (Discord, Zoom, Skype desktop, …) — packaged/MSIX
  /// apps live under a sibling `microphone\<PackageFamilyName>` key instead,
  /// out of scope here since none of [_kDefaultApps] are packaged.
  _MicCheckResult _findExemptProcessUsingMic(Set<String> exemptExes) {
    const String subKeyPath =
        r'Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged';
    final Pointer<Utf16> keyPath = TEXT(subKeyPath);
    final Pointer<IntPtr> hKey = calloc<IntPtr>();
    try {
      final int openResult = RegOpenKeyEx(HKEY_CURRENT_USER, keyPath, 0, _kKeyRead, hKey);
      if (openResult != _kErrorSuccess) {
        // Key doesn't exist at all on this machine/build — can't use this signal.
        return const _MicCheckResult(matchedExe: null, registryReadable: false);
      }

      int index = 0;
      while (true) {
        final Pointer<Uint16> nameBuf = calloc<Uint16>(512);
        final Pointer<Uint32> nameLen = calloc<Uint32>()..value = 512;
        try {
          final int enumResult = RegEnumKeyEx(
            hKey.value,
            index,
            nameBuf.cast<Utf16>(),
            nameLen,
            nullptr,
            nullptr,
            nullptr,
            nullptr,
          );
          if (enumResult == _kErrorNoMoreItems) break;
          if (enumResult != _kErrorSuccess) break; // best-effort — stop rather than loop forever
          index++;

          // Subkey names are the full exe path with `\` replaced by `#`,
          // e.g. "C:#Users#..#Discord#app-1.0.9254#Discord.exe".
          final String subName = nameBuf.cast<Utf16>().toDartString();
          final int lastHash = subName.lastIndexOf('#');
          final String exeName = (lastHash == -1 ? subName : subName.substring(lastHash + 1)).toLowerCase();
          if (!exemptExes.contains(exeName)) continue;

          if (_readLastUsedTimeStopIsActive(hKey.value, subName)) {
            return _MicCheckResult(matchedExe: exeName, registryReadable: true);
          }
        } finally {
          calloc.free(nameBuf);
          calloc.free(nameLen);
        }
      }
      return const _MicCheckResult(matchedExe: null, registryReadable: true);
    } catch (e) {
      AppLogger.instance.warn('call_exemption: mic registry scan failed: $e');
      return const _MicCheckResult(matchedExe: null, registryReadable: false);
    } finally {
      RegCloseKey(hKey.value);
      calloc.free(keyPath);
      calloc.free(hKey);
    }
  }

  /// Opens `<parentKey>\<subKeyName>` and reads its `LastUsedTimeStop`
  /// QWORD — returns true only if the value exists and is exactly `0`
  /// (still recording). Any failure to open/read is treated as "not active"
  /// (best-effort, matches the rest of this file's error handling).
  bool _readLastUsedTimeStopIsActive(int parentKey, String subKeyName) {
    final Pointer<Utf16> subKeyPtr = TEXT(subKeyName);
    final Pointer<IntPtr> hSub = calloc<IntPtr>();
    try {
      final int openResult = RegOpenKeyEx(parentKey, subKeyPtr, 0, _kKeyRead, hSub);
      if (openResult != _kErrorSuccess) return false;

      final Pointer<Utf16> valueName = TEXT('LastUsedTimeStop');
      final Pointer<Uint8> data = calloc<Uint8>(8);
      final Pointer<Uint32> dataLen = calloc<Uint32>()..value = 8;
      final Pointer<Uint32> valueType = calloc<Uint32>();
      try {
        final int queryResult = RegQueryValueEx(hSub.value, valueName, nullptr, valueType, data, dataLen);
        if (queryResult != _kErrorSuccess || dataLen.value < 8) return false;
        final int lastUsedTimeStop = data.cast<Uint64>().value;
        return lastUsedTimeStop == 0;
      } finally {
        calloc.free(valueName);
        calloc.free(data);
        calloc.free(dataLen);
        calloc.free(valueType);
      }
    } finally {
      RegCloseKey(hSub.value);
      calloc.free(subKeyPtr);
      calloc.free(hSub);
    }
  }

}

/// Result of a mic-usage registry scan — kept separate from a plain
/// nullable String so callers can tell "checked, nobody's recording" apart
/// from "couldn't check at all" (the latter should fall back to the weaker
/// process-presence signal; the former should not).
class _MicCheckResult {
  const _MicCheckResult({required this.matchedExe, required this.registryReadable});
  final String? matchedExe;
  final bool registryReadable;
}
