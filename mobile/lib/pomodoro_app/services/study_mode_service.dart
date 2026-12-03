import '../models/study_mode_preset.dart';
import 'app_logger.dart';
import 'duration_override_service.dart';
import 'session_repository.dart';
import 'settings_service.dart';
import 'study_mode_preset_service.dart';

/// "앱 감지 기반 자동 공부 모드" (2026-07-28, 사용자 요청, Windows 우선 구현 — Mac 이식
/// 계획은 MAC_SYNC_HANDOFF.md 참고): 공부 태그가 붙은 앱(설정 탭에서 지정, 예: 섭페,
/// 3ds Max)을 연달아 계속 쓰고 있으면 진행 중인 집중 세션을 자동으로 늘려준다.
///
/// 감지는 [TimerEngine]이 이미 3분(`_appUsagePollEveryNTicks`)마다 하는 foreground-app
/// 샘플링에 얹혀서 동작 — 별도 폴링을 새로 만들지 않는다.
///
/// 2026-08-04부터 여러 개의 이름 붙은 프리셋(예: "공부모드1"={글쓰기,독서},
/// "공부모드2"={코딩,디자인})을 동시에 지원 — 각 프리셋은 자기 자신의 태그 목록과
/// streak을 독립적으로 갖고, 그중 하나라도 먼저 커밋 기준에 도달하면 그 프리셋이
/// 커밋된다(세션당 한 번만). 기존 "태그 하나만" 제한과 "모드 하나만" 제한을 동시에
/// 없앰 — see StudyModePresetService/StudyModePreset.
///
/// 시간대별 안전장치([DurationOverrideService])가 활성 중이면(예: 밤 10시 이후 25/5
/// 고정 규칙) 이 기능은 그 구간에서 아예 관여하지 않는다 — 안전장치가 항상 우선.
class StudyModeService {
  StudyModeService._();
  static final StudyModeService instance = StudyModeService._();

  final SettingsService _settings = SettingsService.instance;
  final StudyModePresetService _presets = StudyModePresetService.instance;

  final Map<String, int> _streaks = <String, int>{};
  bool _committedForCurrentSession = false;
  String? _committedPresetName;

  /// True once this service has already extended the current focus session
  /// — [TimerEngine._effectiveBreakDurationSec] checks this to decide
  /// whether the break that follows should also use the extended length.
  bool get committedForCurrentSession => _committedForCurrentSession;

  /// Which preset committed (for logging/UI) — null until one does.
  String? get committedPresetName => _committedPresetName;

  /// Call once whenever a new focus session starts (including restores) so
  /// a previous session's streaks/commit never leak into the next one.
  void resetForNewSession() {
    _streaks.clear();
    _committedForCurrentSession = false;
    _committedPresetName = null;
  }

  /// Feed one foreground-app sample's resolved tag(s) (comma-joined, or
  /// null if untagged). [onCommit] fires exactly once per session, the
  /// instant ANY preset's streak reaches its commit threshold.
  Future<void> onSample(String? sampledTag, {required Future<void> Function() onCommit}) async {
    if (_committedForCurrentSession) return;

    final List<StudyModePreset> presets = (await _presets.readPresets())
        .where((StudyModePreset p) => p.enabled && p.tags.isNotEmpty)
        .toList();
    if (presets.isEmpty) {
      _streaks.clear();
      return;
    }

    // Safety ceiling wins outright: if a time-based override window is
    // active right now (e.g. the nightly 25/5 lock), don't even evaluate
    // the streak — mirrors SYNC_BLUEPRINT.md's "시간 기반 안전장치가 항상 이긴다"
    // rule for the lock feature, applied here to duration.
    if (await DurationOverrideService.activeRuleAt() != null) {
      _streaks.clear();
      return;
    }

    // "한 앱에 여러 태그" — sampledTag can itself be several CSV-joined tags.
    final Set<String> sampledTags = sampledTag == null ? const <String>{} : parseAppTagsCsv(sampledTag).toSet();
    final int commitSamples = await _settings.getInt(SettingsService.kStudyModeCommitSamples, 2);

    for (final StudyModePreset preset in presets) {
      final bool hit = preset.tags.any(sampledTags.contains);
      final int streak = hit ? (_streaks[preset.id] ?? 0) + 1 : 0;
      _streaks[preset.id] = streak;

      if (streak >= commitSamples) {
        _committedForCurrentSession = true;
        _committedPresetName = preset.name;
        AppLogger.instance.info('study_mode: "${preset.name}" committed (streak=$streak, tags=${preset.tags})');
        await onCommit();
        return; // one commit per session — first preset to reach threshold wins
      } else if (streak > 0) {
        AppLogger.instance.info('study_mode: "${preset.name}" pending (streak=$streak/$commitSamples)');
      }
    }
  }
}
