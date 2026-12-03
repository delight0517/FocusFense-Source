import 'package:flutter/material.dart';

import '../services/i18n_service.dart';
import '../services/session_repository.dart';
import '../theme/vintage_theme.dart';

/// Small popup shown when the user taps the focus label/button while idle.
/// Lets the user pick one or more genre tags — with more than one selected,
/// a percentage split editor appears (defaults to an even split, e.g. 50/50)
/// so a session can count toward multiple tags at once. Returns a tag name
/// -> percentage map, or null if the user dismisses without choosing
/// ("태그 없이 시작").
Future<Map<String, double>?> showTagPickerDialog(BuildContext context) {
  return showDialog<Map<String, double>>(
    context: context,
    builder: (BuildContext context) => const _TagPickerDialog(),
  );
}

class _TagPickerDialog extends StatefulWidget {
  const _TagPickerDialog();

  @override
  State<_TagPickerDialog> createState() => _TagPickerDialogState();
}

class _TagPickerDialogState extends State<_TagPickerDialog> {
  final TextEditingController _controller = TextEditingController();
  List<String> _tags = <String>[];
  Set<String> _linked = <String>{};
  final List<String> _selected = <String>[];
  final Map<String, double> _pct = <String, double>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<String> tags = await SessionRepository.instance.allTags();
    final Set<String> linked = await SessionRepository.instance.tagsWithLinks();
    if (!mounted) return;
    setState(() {
      _tags = tags;
      _linked = linked;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _rebalance() {
    if (_selected.isEmpty) return;
    final double even = 100.0 / _selected.length;
    for (final String t in _selected) {
      _pct[t] = even;
    }
  }

  void _toggle(String tag) {
    setState(() {
      if (_selected.contains(tag)) {
        _selected.remove(tag);
        _pct.remove(tag);
      } else {
        _selected.add(tag);
      }
      _rebalance();
    });
  }

  void _addFromField() {
    final String trimmed = _controller.text.trim();
    if (trimmed.isEmpty) return;
    _controller.clear();
    if (!_tags.contains(trimmed)) {
      setState(() => _tags = <String>[trimmed, ..._tags]);
    }
    if (!_selected.contains(trimmed)) _toggle(trimmed);
  }

  void _setPct(String tag, double value) {
    setState(() {
      final double clamped = value.clamp(0.0, 100.0);
      final double delta = clamped - (_pct[tag] ?? 0);
      _pct[tag] = clamped;
      final List<String> others = _selected.where((String t) => t != tag).toList();
      if (others.isEmpty || delta == 0) return;
      // Distribute the opposite delta across the other selected tags,
      // proportional to their current share, so the total stays ~100.
      final double othersTotal = others.fold(0.0, (double s, String t) => s + (_pct[t] ?? 0));
      for (final String t in others) {
        final double share = othersTotal > 0 ? (_pct[t] ?? 0) / othersTotal : 1.0 / others.length;
        _pct[t] = ((_pct[t] ?? 0) - delta * share).clamp(0.0, 100.0);
      }
    });
  }

  Future<void> _openLinkEditor(String tag) async {
    await showTagLinkEditorDialog(context, tag, _tags);
    if (!mounted) return;
    await _load();
  }

  void _submit() {
    if (_selected.isEmpty) return;
    Navigator.of(context).pop(Map<String, double>.from(_pct));
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final double total = _pct.values.fold(0.0, (double a, double b) => a + b);
    return Dialog(
      backgroundColor: v.paper,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360, maxHeight: 560),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                t('무엇에 집중할까요?', 'What will you focus on?'),
                style: TextStyle(
                  fontFamily: context.vintageSerifFont,
                  fontFamilyFallback: kSerifFallback,
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                  color: v.ink,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                  t('여러 태그를 골라 비율로 나눌 수 있어요 (예: 글쓰기 50% + 코딩 50%)',
                      'Pick multiple tags and split them by percentage (e.g. Writing 50% + Coding 50%)'),
                  style: TextStyle(fontSize: 11, color: v.inkSoft)),
              const SizedBox(height: 16),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_tags.isNotEmpty)
                Flexible(
                  child: SingleChildScrollView(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: _tags.map((String t) {
                        final bool sel = _selected.contains(t);
                        final bool linked = _linked.contains(t);
                        return GestureDetector(
                          onLongPress: () => _openLinkEditor(t),
                          child: FilterChip(
                            label: Text(linked ? '$t 🔗' : t),
                            selected: sel,
                            selectedColor: v.brass.withValues(alpha: 0.35),
                            backgroundColor: v.bg2,
                            onSelected: (bool _) => _toggle(t),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Text(
                  t('태그를 길게 누르면 다른 태그와 연결(자동 분할)할 수 있어요',
                      'Long-press a tag to link it with other tags (auto-split)'),
                  style: TextStyle(fontSize: 10, color: v.inkSoft)),
              const SizedBox(height: 12),
              TextField(
                controller: _controller,
                autofocus: _tags.isEmpty,
                decoration: InputDecoration(
                  hintText: t('새 태그 입력 후 Enter (예: 공부, 독서, 코딩)',
                      'Type a new tag and press Enter (e.g. Study, Reading, Coding)'),
                  isDense: true,
                  border: const OutlineInputBorder(),
                  hintStyle: TextStyle(color: v.inkSoft),
                ),
                onSubmitted: (_) => _addFromField(),
              ),
              if (_selected.length > 1) ...<Widget>[
                const SizedBox(height: 14),
                Text(
                    '${t('비율 조정', 'Adjust split')} · ${t('합계', 'Total')} ${total.toStringAsFixed(0)}%',
                    style: TextStyle(fontSize: 11, color: total.round() == 100 ? v.focusGreen : v.breakRed)),
                ..._selected.map((String t) => Row(
                      children: <Widget>[
                        SizedBox(width: 70, child: Text(t, style: TextStyle(fontSize: 12, color: v.ink))),
                        Expanded(
                          child: Slider(
                            value: (_pct[t] ?? 0).clamp(0.0, 100.0),
                            min: 0,
                            max: 100,
                            activeColor: v.brass,
                            onChanged: (double val) => _setPct(t, val),
                          ),
                        ),
                        SizedBox(
                          width: 40,
                          child: Text('${(_pct[t] ?? 0).round()}%',
                              textAlign: TextAlign.right, style: TextStyle(fontSize: 12, color: v.inkSoft)),
                        ),
                      ],
                    )),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(null),
                    child: Text(t('태그 없이 시작', 'Start without a tag')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: v.brass),
                    onPressed: _selected.isEmpty ? null : _submit,
                    child: Text(t('시작', 'Start')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens a dialog to define (or clear) [parentTag]'s composition — the set
/// of other tags it auto-splits into (e.g. "노션" -> 50% "글쓰기" + 50%
/// "코딩"). Returns the saved child->percentage map, or an empty map if the
/// user cancelled/cleared without saving anything new.
Future<Map<String, double>> showTagLinkEditorDialog(
  BuildContext context,
  String parentTag,
  List<String> allTags,
) async {
  final Map<String, double> existing = await SessionRepository.instance.getTagLinks(parentTag);
  if (!context.mounted) return <String, double>{};
  final Map<String, double>? result = await showDialog<Map<String, double>>(
    context: context,
    builder: (BuildContext context) => _TagLinkEditorDialog(
      parentTag: parentTag,
      allTags: allTags.where((String t) => t != parentTag).toList(),
      initial: existing,
    ),
  );
  if (result == null) return <String, double>{};
  await SessionRepository.instance.setTagLinks(parentTag, result);
  return result;
}

class _TagLinkEditorDialog extends StatefulWidget {
  const _TagLinkEditorDialog({required this.parentTag, required this.allTags, required this.initial});

  final String parentTag;
  final List<String> allTags;
  final Map<String, double> initial;

  @override
  State<_TagLinkEditorDialog> createState() => _TagLinkEditorDialogState();
}

class _TagLinkEditorDialogState extends State<_TagLinkEditorDialog> {
  late final Map<String, double> _pct = Map<String, double>.from(widget.initial);

  void _rebalance() {
    if (_pct.isEmpty) return;
    final double even = 100.0 / _pct.length;
    for (final String k in _pct.keys.toList()) {
      _pct[k] = even;
    }
  }

  @override
  Widget build(BuildContext context) {
    final VintageColors v = context.vintage;
    final double total = _pct.values.fold(0.0, (double a, double b) => a + b);
    return AlertDialog(
      backgroundColor: v.paper,
      title: Text(
          t('"${widget.parentTag}" 태그 연결', 'Link "${widget.parentTag}" tag'),
          style: TextStyle(color: v.ink, fontSize: 16)),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
                t('이 태그를 고르면 아래 태그들로 자동 분할됩니다',
                    'Picking this tag will auto-split into the tags below'),
                style: TextStyle(fontSize: 11, color: v.inkSoft)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: widget.allTags.map((String t) {
                final bool sel = _pct.containsKey(t);
                return FilterChip(
                  label: Text(t),
                  selected: sel,
                  selectedColor: v.brass.withValues(alpha: 0.35),
                  backgroundColor: v.bg2,
                  onSelected: (bool on) => setState(() {
                    if (on) {
                      _pct[t] = 0;
                    } else {
                      _pct.remove(t);
                    }
                    _rebalance();
                  }),
                );
              }).toList(),
            ),
            if (_pct.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Text('합계 ${total.toStringAsFixed(0)}%',
                  style: TextStyle(fontSize: 11, color: total.round() == 100 ? v.focusGreen : v.breakRed)),
              ..._pct.keys.map((String t) => Row(
                    children: <Widget>[
                      SizedBox(width: 70, child: Text(t, style: TextStyle(fontSize: 12, color: v.ink))),
                      Expanded(
                        child: Slider(
                          value: (_pct[t] ?? 0).clamp(0.0, 100.0),
                          min: 0,
                          max: 100,
                          activeColor: v.brass,
                          onChanged: (double val) => setState(() => _pct[t] = val),
                        ),
                      ),
                      SizedBox(
                        width: 40,
                        child: Text('${(_pct[t] ?? 0).round()}%',
                            textAlign: TextAlign.right, style: TextStyle(fontSize: 12, color: v.inkSoft)),
                      ),
                    ],
                  )),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(<String, double>{}),
          child: const Text('연결 해제 (그대로 사용)'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: v.brass),
          onPressed: () => Navigator.of(context).pop(Map<String, double>.from(_pct)),
          child: const Text('저장'),
        ),
      ],
    );
  }
}
