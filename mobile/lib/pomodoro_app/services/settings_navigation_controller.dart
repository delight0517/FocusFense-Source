import 'package:flutter_riverpod/flutter_riverpod.dart';

/// One-shot signal for "jump to 설정 탭 and open/scroll to this group" —
/// used by [TimerTab]'s lock-info popover (탭하면 설정으로 이동) so it doesn't
/// need a BuildContext reference into MainView's TabController. MainView
/// listens and switches tabs; SettingsTab listens and expands+scrolls to
/// the matching `_collapsibleGroup` title, then both consume it back to
/// null so it never re-fires on its own (e.g. after a hot-reload/rebuild).
final StateProvider<String?> settingsSectionRequestProvider = StateProvider<String?>((Ref ref) => null);
