/// A single named "공부모드" preset — a set of trigger tags that, when
/// sampled back-to-back via app detection, auto-extends the running focus
/// session. Replaces the old single global tag (2026-08-04 user request:
/// "공부모드는 태그 하나만 할 수 있는게 아쉽고... 공부모드1 공부모드2 가능하게 해주고
/// 그 안에도 여러 태그 가능하게 해줘") — multiple named presets, each triggered
/// by any of ITS OWN set of tags (e.g. "공부모드1" = {글쓰기, 독서}, "공부모드2" =
/// {코딩, 디자인}), instead of one fixed tag for the whole app.
class StudyModePreset {
  const StudyModePreset({
    required this.id,
    required this.name,
    required this.tags,
    this.enabled = true,
  });

  final String id;
  final String name;
  final List<String> tags;
  final bool enabled;

  StudyModePreset copyWith({String? name, List<String>? tags, bool? enabled}) {
    return StudyModePreset(
      id: id,
      name: name ?? this.name,
      tags: tags ?? this.tags,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'tags': tags,
        'enabled': enabled,
      };

  static StudyModePreset? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['id'];
    final Object? name = raw['name'];
    if (id is! String || name is! String) return null;
    final Object? rawTags = raw['tags'];
    final List<String> tags = rawTags is List
        ? rawTags.whereType<String>().toList()
        : <String>[];
    return StudyModePreset(
      id: id,
      name: name,
      tags: tags,
      enabled: raw['enabled'] != false,
    );
  }
}
