import 'windows_process_lister.dart';

/// Human-readable labels for the running-apps picker rows — same idea as
/// 6VPN_Image_Blocker's `WindowsProcessDisplay`: show "Battle.net" instead of
/// "battle.net.exe" or a cryptic window title, so the user recognizes the
/// game/launcher at a glance instead of having to know its exact process name.
abstract final class WindowsProcessDisplay {
  static String friendlyName(RunningProcessInfo p) {
    final String path = p.executablePath?.toLowerCase() ?? '';

    if (p.exeName == 'sc2_x64.exe' || path.contains('starcraft ii')) {
      return 'StarCraft II';
    }
    if (p.exeName == 'battle.net.exe') return 'Battle.net';
    if (p.exeName == 'agent.exe' && path.contains('battle.net')) {
      return 'Battle.net (Agent)';
    }
    if (p.exeName == 'steamwebhelper.exe') return 'Steam (Helper)';
    if (p.exeName == 'steam.exe') return 'Steam';
    if (p.exeName == 'epicgameslauncher.exe') return 'Epic Games Launcher';
    if (p.exeName == 'riotclientservices.exe') return 'Riot Client';

    if (p.hasWindow) return p.windowTitle;
    return _prettifyExeName(p.exeName);
  }

  static String subtitle(RunningProcessInfo p) {
    final String label = friendlyName(p);
    if (p.hasWindow && p.windowTitle.isNotEmpty && p.windowTitle != label) {
      return '${p.exeName} · ${p.windowTitle}';
    }
    return p.exeName;
  }

  static String _prettifyExeName(String exeName) {
    final String base = exeName.endsWith('.exe')
        ? exeName.substring(0, exeName.length - 4)
        : exeName;
    final String spaced = base.replaceAll(RegExp('[_-]+'), ' ').trim();
    if (spaced.isEmpty) return exeName;
    return spaced
        .split(' ')
        .map((String w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
  }
}
