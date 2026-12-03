import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../models/study_mode_preset.dart';
import 'settings_service.dart';

const Uuid _uuid = Uuid();

/// CRUD storage for named "공부모드" presets — see StudyModePreset's doc.
/// Plain settings-JSON-backed, no Riverpod dependency (StudyModeService,
/// which reads these every sample, is itself a plain singleton like
/// AutoTimerService/FocusIdleGuardService).
class StudyModePresetService {
  StudyModePresetService._();
  static final StudyModePresetService instance = StudyModePresetService._();

  final SettingsService _settings = SettingsService.instance;

  Future<List<StudyModePreset>> readPresets() async {
    final String? raw = await _settings.getString(SettingsService.kStudyModePresetsJson);
    if (raw == null || raw.isEmpty) {
      return _migrateLegacyIfAny();
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <StudyModePreset>[];
      return decoded.map(StudyModePreset.fromJson).whereType<StudyModePreset>().toList();
    } catch (_) {
      return const <StudyModePreset>[];
    }
  }

  /// One-time migration (2026-08-04): an existing install's single
  /// kStudyModeEnabled/kStudyModeTag setting becomes preset #1 instead of
  /// silently vanishing the first time this ships. Only runs once — once
  /// kStudyModePresetsJson has ANY value (even `[]`), this is never
  /// consulted again.
  Future<List<StudyModePreset>> _migrateLegacyIfAny() async {
    final bool legacyEnabled = await _settings.getBool(SettingsService.kStudyModeEnabled, false);
    final String legacyTag = await _settings.getString(SettingsService.kStudyModeTag, '공부') ?? '공부';
    final List<StudyModePreset> migrated = legacyEnabled
        ? <StudyModePreset>[StudyModePreset(id: _uuid.v4(), name: '공부모드1', tags: <String>[legacyTag])]
        : <StudyModePreset>[];
    await _save(migrated);
    return migrated;
  }

  Future<void> _save(List<StudyModePreset> presets) async {
    await _settings.setString(
      SettingsService.kStudyModePresetsJson,
      jsonEncode(presets.map((StudyModePreset p) => p.toJson()).toList()),
    );
  }

  Future<StudyModePreset> addPreset(String name) async {
    final List<StudyModePreset> current = await readPresets();
    final StudyModePreset preset = StudyModePreset(id: _uuid.v4(), name: name, tags: const <String>[]);
    await _save(<StudyModePreset>[...current, preset]);
    return preset;
  }

  Future<void> updatePreset(StudyModePreset preset) async {
    final List<StudyModePreset> current = await readPresets();
    await _save(<StudyModePreset>[
      for (final StudyModePreset p in current) if (p.id == preset.id) preset else p,
    ]);
  }

  Future<void> removePreset(String id) async {
    final List<StudyModePreset> current = await readPresets();
    await _save(current.where((StudyModePreset p) => p.id != id).toList());
  }
}
