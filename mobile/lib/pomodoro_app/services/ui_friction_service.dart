// UI Friction Detection — Phase 1 (2026-08-20).
//
// User's insight: if someone scrolls a lot on a MENU/SETTINGS screen (never
// on a video/content-consumption screen — scrolling there is normal, not a
// sign of anything broken) and THEN lands on and uses a setting, that's a
// real signal the setting is buried in a bad spot. This service is the
// "detect it locally" half of that idea — see TODO.md's Phase 1/2/3 plan for
// the rest (Phase 2 = human-confirmed structural fixes, Phase 3 = recurring
// check).
//
// Deliberately separate from `usage_tracker_engine.dart` (the existing
// Adaptive Usage-Based UI feature, 23_app_Releaser/files/
// Adaptive_UI_Usage_Blueprint.md): that system asks "how often is this used"
// (frequency/recency -> reorder/collapse). This one asks a different
// question — "did the user have to hunt for it right before using it"
// (a struggle signal, independent of how often they come back later). A
// setting can be used often AND still be buried (found once with effort,
// then everyone accepts the pain). Kept as two files on purpose so neither
// blueprint has to be bent to also mean the other thing.
//
// Storage mirrors AppLogger's convention (same `getApplicationSupportDirectory()`
// base, i.e. `%APPDATA%\Vintage Pomodoro\Vintage Pomodoro\` on Windows) —
// `ui_friction_log.json` sits next to `logs/` there.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_logger.dart';

/// Below this many scrolled pixels immediately before an interaction, we
/// don't even bother logging — that's just normal browsing, not friction.
/// ~600px is roughly "scrolled past 2-3 of this screen's group headers";
/// tuned conservatively so the log stays signal, not noise.
const double kFrictionScrollThresholdPx = 600.0;

class FrictionEvent {
  const FrictionEvent({
    required this.settingId,
    required this.scrollPixelsBefore,
    required this.msSinceScreenEntered,
    required this.recordedAtUtc,
  });

  final String settingId;
  final double scrollPixelsBefore;
  final int msSinceScreenEntered;
  final String recordedAtUtc;

  Map<String, Object?> toJson() => <String, Object?>{
        'settingId': settingId,
        'scrollPixelsBefore': scrollPixelsBefore,
        'msSinceScreenEntered': msSinceScreenEntered,
        'recordedAtUtc': recordedAtUtc,
      };

  static FrictionEvent? fromJson(Map<String, Object?> j) {
    try {
      final Object? id = j['settingId'];
      final Object? px = j['scrollPixelsBefore'];
      final Object? ms = j['msSinceScreenEntered'];
      final Object? at = j['recordedAtUtc'];
      if (id is! String || px is! num || ms is! num || at is! String) return null;
      return FrictionEvent(
        settingId: id,
        scrollPixelsBefore: px.toDouble(),
        msSinceScreenEntered: ms.toInt(),
        recordedAtUtc: at,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Local-only, best-effort friction event log. Never throws, never blocks
/// the UI thread caller for long — a failure here must not be able to break
/// the settings screen it's instrumenting.
class UiFrictionService {
  UiFrictionService._();
  static final UiFrictionService instance = UiFrictionService._();

  static const int _kMaxEvents = 500;
  static const String _kLogFileName = 'ui_friction_log.json';

  File? _file;
  Future<void>? _initFuture;
  List<FrictionEvent> _cache = <FrictionEvent>[];
  bool _loadedFromDisk = false;

  Future<void> _ensureInit() => _initFuture ??= _init();

  Future<void> _init() async {
    try {
      final Directory base = await getApplicationSupportDirectory();
      if (!await base.exists()) {
        await base.create(recursive: true);
      }
      _file = File(p.join(base.path, _kLogFileName));
      if (await _file!.exists()) {
        final String raw = await _file!.readAsString();
        final Object? decoded = raw.trim().isEmpty ? null : jsonDecode(raw);
        if (decoded is List) {
          _cache = decoded
              .whereType<Map>()
              .map((Map m) => FrictionEvent.fromJson(Map<String, Object?>.from(m)))
              .whereType<FrictionEvent>()
              .toList();
        }
      }
      _loadedFromDisk = true;
    } catch (e) {
      AppLogger.instance.info('ui_friction: init failed ($e) — starting with an empty log');
      _loadedFromDisk = true;
    }
  }

  /// Call right when a setting/menu item is actually interacted with (tap,
  /// toggle, value change) — never on a passive view. Only persists an
  /// event if [scrollPixelsBefore] clears [kFrictionScrollThresholdPx];
  /// sub-threshold interactions are the normal case and aren't logged.
  ///
  /// [settingId] should be a stable id (this app's existing `sec.*` /
  /// `study_mode_*` ids — see settings_tab.dart), never a Korean label, for
  /// the same reason the usage tracker avoids label-keyed ids (label edits
  /// would silently orphan accumulated history).
  Future<void> recordInteraction({
    required String settingId,
    required double scrollPixelsBefore,
    required Duration sinceScreenEntered,
  }) async {
    if (scrollPixelsBefore < kFrictionScrollThresholdPx) return;
    await _ensureInit();
    _cache.add(FrictionEvent(
      settingId: settingId,
      scrollPixelsBefore: scrollPixelsBefore,
      msSinceScreenEntered: sinceScreenEntered.inMilliseconds,
      recordedAtUtc: DateTime.now().toUtc().toIso8601String(),
    ));
    if (_cache.length > _kMaxEvents) {
      _cache = _cache.sublist(_cache.length - _kMaxEvents);
    }
    await _persist();
    AppLogger.instance.info(
      'ui_friction: "$settingId" used after ${scrollPixelsBefore.toStringAsFixed(0)}px of scrolling '
      '(${sinceScreenEntered.inSeconds}s on screen)',
    );
  }

  Future<void> _persist() async {
    final File? f = _file;
    if (f == null) return;
    try {
      await f.writeAsString(
        const JsonEncoder.withIndent('  ').convert(_cache.map((FrictionEvent e) => e.toJson()).toList()),
      );
    } catch (e) {
      AppLogger.instance.info('ui_friction: persist failed ($e) — best-effort only, not fatal');
    }
  }

  Future<List<FrictionEvent>> loadAll() async {
    await _ensureInit();
    return List<FrictionEvent>.unmodifiable(_cache);
  }

  Future<String?> get logFilePath async {
    await _ensureInit();
    return _file?.path;
  }

  /// True once an init attempt (success or failure) has completed — lets
  /// callers avoid a redundant "loading..." flash on the diagnostics button.
  bool get isReady => _loadedFromDisk;
}
