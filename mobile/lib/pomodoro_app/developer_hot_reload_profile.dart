import 'package:flutter/foundation.dart';

/// Safety switch for the isolated all-Dart-feature Flutter development host.
/// Never enable this in Profile/Release builds.
abstract final class DeveloperHotReloadProfile {
  static const bool enabled =
      kDebugMode && bool.fromEnvironment('VINTAGE_POMODORO_HOT_RELOAD_PROFILE');

  static const String windowTitle = 'Vintage Pomodoro Dev';

  static void requireEnabled() {
    if (!enabled) {
      throw StateError(
        'Use lib/main_dev.dart with '
        '--dart-define=VINTAGE_POMODORO_HOT_RELOAD_PROFILE=true in Debug mode.',
      );
    }
  }
}
