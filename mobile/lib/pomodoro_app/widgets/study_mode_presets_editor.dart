import 'package:flutter/material.dart';

import '../models/study_mode_preset.dart';
import '../screens/running_apps_picker_screen.dart';
import '../services/i18n_service.dart';
import '../services/session_repository.dart';
import '../services/study_mode_preset_service.dart';
import '../theme/vintage_theme.dart';

/// "공부모드1 공부모드2 가능하게 해주고 그 안에도 여러 태그 가능하게 해줘" (2026-08-04) —
/// replaces the old single-tag study-mode picker in 설정 tab with a list of
/// named presets, each with its own multi-tag set. See StudyModePreset /
/// StudyModeService for the model + matching logic.
class StudyModePresetsEditor extends StatefulWidget {
  const StudyModePresetsEditor({super.key});

  @override
  State<StudyModePresetsEditor> createState() => _StudyModePresetsEditorState();
}

class _StudyModePresetsEditorState extends State<StudyModePresetsEditor> {
  final StudyModePresetService _service = StudyModePresetService.instance;
  List<StudyModePreset> _presets = <StudyModePreset>[];
  List<String> _allTags = <String>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<StudyModePreset> presets = await _service.readPresets();
    final List<String> tags = await SessionRepository.instance.allTags();
    if (!mounted) return;
    setState(() {
      _presets = presets;
      _allTags = tags;
      _loading = false;
    });
  }

  Future<void> _addPreset() async {
    await _service.addPreset('공부모드${_presets.length + 1}');
    await _load();
  }

  Future<void> _removePreset(String id) async {
    await _service.removePreset(id);
    await _load();
  }

  Future<void> _update(StudyModePreset preset) async {
    await _service.updatePreset(preset);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    if (_loading) return const SizedBox(height: 40, child: Center(child: CircularProgressIndicator()));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (_presets.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(t('아직 공부모드가 없습니다', 'No study modes yet'), style: TextStyle(fontSize: 12, color: v.inkSoft)),
          ),
        ..._presets.map((StudyModePreset p) => _PresetCard(
              key: ValueKey<String>(p.id),
              preset: p,
              allTags: _allTags,
              onChanged: _update,
              onRemove: () => _removePreset(p.id),
            )),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _addPreset,
          icon: const Icon(Icons.add, size: 16),
          label: Text(t('공부모드 추가', 'Add study mode')),
        ),
      ],
    );
  }
}

class _PresetCard extends StatefulWidget {
  const _PresetCard({
    super.key,
    required this.preset,
    required this.allTags,
    required this.onChanged,
    required this.onRemove,
  });

  final StudyModePreset preset;
  final List<String> allTags;
  final ValueChanged<StudyModePreset> onChanged;
  final VoidCallback onRemove;

  @override
  State<_PresetCard> createState() => _PresetCardState();
}

class _PresetCardState extends State<_PresetCard> {
  late final TextEditingController _nameController = TextEditingController(text: widget.preset.name);
  List<Map<String, Object?>> _appTagRules = <Map<String, Object?>>[];

  @override
  void initState() {
    super.initState();
    _refreshAppRules();
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _refreshAppRules() async {
    final List<Map<String, Object?>> rules = await SessionRepository.instance.allAppTagRules();
    if (mounted) setState(() => _appTagRules = rules);
  }

  List<String> _appsForTags(Set<String> tags) => _appTagRules
      .where((Map<String, Object?> r) =>
          parseAppTagsCsv(r['tag'] as String?).any(tags.contains) && (r['enabled'] as int? ?? 0) == 1)
      .map((Map<String, Object?> r) => r['app_exe'] as String)
      .toList();

  Future<void> _openAppPicker() async {
    final Set<String> presetTags = widget.preset.tags.toSet();
    if (presetTags.isEmpty) return;
    final Set<String> already = _appsForTags(presetTags).toSet();
    final List<String>? picked = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute<List<String>>(
        builder: (_) => RunningAppsPickerScreen(alreadyChosenExeNames: already),
      ),
    );
    if (picked == null || !mounted) return;
    // 프리셋의 태그 "전체"가 아니라, 그 앱에 프리셋 태그 중 아직 없는 것만 추가 —
    // 다른 태그를 지우지 않음.
    for (final String exe in picked) {
      final Map<String, Object?>? existing = await SessionRepository.instance.getAppTagRule(exe);
      final List<String> tags = parseAppTagsCsv(existing?['tag'] as String?);
      for (final String t in presetTags) {
        if (!tags.contains(t)) tags.add(t);
      }
      await SessionRepository.instance.setAppTagRule(appExe: exe, tag: joinAppTagsCsv(tags), enabled: true);
    }
    for (final String exe in already.difference(picked.toSet())) {
      final Map<String, Object?>? existing = await SessionRepository.instance.getAppTagRule(exe);
      final List<String> tags = parseAppTagsCsv(existing?['tag'] as String?)..removeWhere(presetTags.contains);
      await SessionRepository.instance.setAppTagRule(
        appExe: exe,
        tag: tags.isEmpty ? null : joinAppTagsCsv(tags),
        enabled: true,
      );
    }
    await _refreshAppRules();
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final Set<String> selectedTags = widget.preset.tags.toSet();
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: v.bg2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _nameController,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: v.ink),
                  decoration: const InputDecoration(isDense: true, border: InputBorder.none),
                  onSubmitted: (String text) {
                    if (text.trim().isEmpty) return;
                    widget.onChanged(widget.preset.copyWith(name: text.trim()));
                  },
                ),
              ),
              Switch(
                value: widget.preset.enabled,
                onChanged: (bool val) => widget.onChanged(widget.preset.copyWith(enabled: val)),
              ),
              IconButton(
                icon: Icon(Icons.delete_outline, size: 18, color: v.breakRed),
                onPressed: widget.onRemove,
                tooltip: t('이 공부모드 삭제', 'Delete this study mode'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(t('대상 태그 (탭해서 여러 개 선택)', 'Target tags (tap to select multiple)'), style: TextStyle(fontSize: 11, color: v.inkSoft)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: widget.allTags
                .map((String t) => FilterChip(
                      label: Text(t, style: const TextStyle(fontSize: 12)),
                      selected: selectedTags.contains(t),
                      selectedColor: v.brass.withValues(alpha: 0.35),
                      backgroundColor: v.paper,
                      onSelected: (bool sel) {
                        final Set<String> next = <String>{...selectedTags};
                        if (sel) {
                          next.add(t);
                        } else {
                          next.remove(t);
                        }
                        widget.onChanged(widget.preset.copyWith(tags: next.toList()));
                      },
                    ))
                .toList(),
          ),
          if (selectedTags.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: _appsForTags(selectedTags)
                        .map((String exe) => Chip(
                              label: Text(exe, style: const TextStyle(fontSize: 10)),
                              backgroundColor: v.paper,
                            ))
                        .toList(),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _openAppPicker,
                  child: Text(t('실행 중인 앱에서 추가', 'Add from running apps'), style: const TextStyle(fontSize: 11)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
