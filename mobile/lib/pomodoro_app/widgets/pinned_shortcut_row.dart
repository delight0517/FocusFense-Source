// Requirement 5 ("많이 쓰면 상단에 그 기능만 따로 넣어둬"): a persistent,
// always-outside-the-normal-list shortcut to whichever single item in a
// scope has crossed the "pinned" threshold (see AdaptiveScopeConfig in
// usage_tracker_engine.dart). Renders nothing if no item has qualified yet
// — never forces a pin.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/ui_usage_service.dart';
import '../services/usage_tracker_engine.dart';
import '../theme/vintage_theme.dart';

class PinnedShortcutSpec {
  const PinnedShortcutSpec({required this.id, required this.label, required this.icon});
  final String id;
  final String label;
  final IconData icon;
}

class PinnedShortcutRow extends ConsumerWidget {
  const PinnedShortcutRow({
    super.key,
    required this.scope,
    required this.config,
    required this.specsById,
    required this.onSelect,
  });

  final String scope;
  final AdaptiveScopeConfig config;
  final Map<String, PinnedShortcutSpec> specsById;
  final void Function(String id) onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ScopeSpec spec = ScopeSpec(scope, config);
    final TierResult tier = ref.watch(usageScopeProviderFamily(spec));
    final String? pinnedId = tier.pinnedId;
    if (pinnedId == null) return const SizedBox.shrink();
    final PinnedShortcutSpec? shortcut = specsById[pinnedId];
    if (shortcut == null) return const SizedBox.shrink();

    final VintageColors v = context.vintage;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => onSelect(pinnedId),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: v.brass.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: v.brass.withValues(alpha: 0.4)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(shortcut.icon, size: 14, color: v.brass2),
              const SizedBox(width: 6),
              // 2026-08-23: same RenderFlex-overflow pattern as
              // adaptive_tier_wrapper.dart's collapsed-drawer row — a long
              // label under a narrow width (window-mode transitions) can
              // overflow a bare Text. Flexible+ellipsis lets it shrink
              // instead, without changing the min-size hug this row wants
              // when the label is short.
              Flexible(
                child: Text(
                  shortcut.label,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: v.brass2),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
