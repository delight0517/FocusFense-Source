// Adaptive Usage-Based UI — rendering widgets.
//
// Two widgets share the same UsageTrackerEngine/TierResult (see
// ../services/usage_tracker_engine.dart, ../services/ui_usage_service.dart):
//
// - [AdaptiveTierList]: for a list of interchangeable, separable things
//   (tabs, settings groups, sidebar tiles, toolbox rows, repeatable "mode"
//   cards). Frequently-used items float to the top and grow; rarely-used
//   ones fold into a trailing "더보기" drawer, still reachable.
// - [AdaptiveInlinePanel]: for a FIXED set of controls inside one section
//   (a switch next to sliders next to tag chips) where pulling an item out
//   of its declared position would break the section's own layout/meaning.
//   Order never changes; unused controls just shrink in place instead of
//   moving to a drawer — this is the "맥락상 분리할 수 없다면 minimize"
//   behavior the user asked for explicitly.
//
// Neither widget intercepts taps — callers add `onVisit: () =>
// notifier.recordVisit(id)` inside their OWN existing onTap/onChanged, so
// existing feature logic is never touched by this feature.

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/app_settings_controller.dart';
import '../services/i18n_service.dart';
import '../services/ui_usage_service.dart';
import '../services/usage_tracker_engine.dart';
import '../theme/vintage_theme.dart';

class AdaptiveItem {
  const AdaptiveItem({
    required this.id,
    required this.builder,
    this.label,
  });

  final String id;

  /// Renders this item at the given emphasis step (0..3, always 0 for
  /// AdaptiveInlinePanel items that have folded down to minimum size).
  final Widget Function(BuildContext context, int emphasisStep) builder;

  /// Shown in the collapsed drawer's summary row (AdaptiveTierList only).
  /// Falls back to [id] if omitted.
  final String? label;
}

/// Watches a scope's [TierResult] and keeps the engine's `liveIds` in sync
/// with the ids currently declared by [items]. Shared by both widgets below
/// via mixin-style composition (kept as a small base class to avoid
/// duplicating the initState/didUpdateWidget wiring).
abstract class _ScopeAwareState<T extends ConsumerStatefulWidget> extends ConsumerState<T> {
  String get scope;
  AdaptiveScopeConfig get config;
  List<AdaptiveItem> get items;

  late ScopeSpec _spec;

  @override
  void initState() {
    super.initState();
    _spec = ScopeSpec(scope, config);
    _syncLiveIds();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _spec = ScopeSpec(scope, config);
    _syncLiveIds();
  }

  void _syncLiveIds() {
    final List<String> ids = items.map((AdaptiveItem e) => e.id).toList();
    // Deferred to next frame: mutating provider state synchronously during
    // an ancestor's build (this widget's own build hasn't run yet on the
    // very first frame) trips Riverpod's "don't modify a provider while the
    // widget tree is building" guard.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(usageScopeProviderFamily(_spec).notifier).setLiveIds(ids);
    });
  }

  void recordVisit(String id) {
    ref.read(usageScopeProviderFamily(_spec).notifier).recordVisit(id);
  }

  TierResult watchTier() => ref.watch(usageScopeProviderFamily(_spec));
}

/// Full reorder + emphasize + collapse-to-drawer, for lists of separable
/// items (tabs, settings groups, sidebar tiles, toolbox rows).
class AdaptiveTierList extends ConsumerStatefulWidget {
  const AdaptiveTierList({
    super.key,
    required this.scope,
    required this.items,
    this.config = const AdaptiveScopeConfig(),
    this.collapsedLabel,
    this.spacing = 8,
  });

  final String scope;
  final List<AdaptiveItem> items;
  final AdaptiveScopeConfig config;
  final String? collapsedLabel;
  final double spacing;

  @override
  ConsumerState<AdaptiveTierList> createState() => _AdaptiveTierListState();
}

class _AdaptiveTierListState extends _ScopeAwareState<AdaptiveTierList> {
  @override
  String get scope => widget.scope;
  @override
  AdaptiveScopeConfig get config => widget.config;
  @override
  List<AdaptiveItem> get items => widget.items;

  bool _drawerOpen = false;

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final VintageColors v = context.vintage;
    final TierResult tier = watchTier();
    final Map<String, AdaptiveItem> byId = <String, AdaptiveItem>{
      for (final AdaptiveItem it in widget.items) it.id: it,
    };

    final List<Widget> children = <Widget>[];
    for (final String id in tier.normalOrderedIds) {
      final AdaptiveItem? item = byId[id];
      if (item == null) continue;
      final int step = tier.emphasisStepById[id] ?? 0;
      children.add(
        AnimatedContainer(
          key: ValueKey<String>(id),
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeInOut,
          child: item.builder(context, step),
        ),
      );
      if (id != tier.normalOrderedIds.last) children.add(SizedBox(height: widget.spacing));
    }

    final List<AdaptiveItem> collapsedItems = tier.collapsedIds
        .map((String id) => byId[id])
        .whereType<AdaptiveItem>()
        .toList();

    if (collapsedItems.isNotEmpty) {
      if (children.isNotEmpty) children.add(SizedBox(height: widget.spacing));
      children.add(_collapsedDrawer(v, collapsedItems));
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }

  /// Opens the drawer and expands to reveal [id] — used when a request
  /// (e.g. settingsSectionRequestProvider) targets an item that has folded
  /// away, so it's never truly unreachable.
  void forceReveal(String id) {
    if (widget.items.any((AdaptiveItem it) => it.id == id)) {
      setState(() => _drawerOpen = true);
    }
  }

  Widget _collapsedDrawer(VintageColors v, List<AdaptiveItem> collapsedItems) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeInOut,
      decoration: BoxDecoration(
        color: v.paper,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: v.rule),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            onTap: () => setState(() => _drawerOpen = !_drawerOpen),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: <Widget>[
                  Icon(
                    _drawerOpen ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                    color: v.inkSoft,
                  ),
                  const SizedBox(width: 6),
                  // 2026-08-23 @incident: was a bare Text with no flex — during
                  // window-mode transitions (main -> widget etc.) this Row's
                  // available width can shrink below what the label+count
                  // needs, producing a RenderFlex overflow that crashed the
                  // app mid-break-lock (bug_reports.json 2026-08-22 21:46~21:48,
                  // then a hard crash 2026-08-23 10:01~10:02). Expanded +
                  // ellipsis lets it shrink instead of overflowing.
                  Expanded(
                    child: Text(
                      '${widget.collapsedLabel ?? t('안 쓰는 기능', 'Rarely used')} (${collapsedItems.length})',
                      style: TextStyle(color: v.inkSoft, fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedCrossFade(
            duration: const Duration(milliseconds: 180),
            crossFadeState: _drawerOpen ? CrossFadeState.showFirst : CrossFadeState.showSecond,
            firstChild: Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final AdaptiveItem it in collapsedItems) it.builder(context, 0),
                ],
              ),
            ),
            secondChild: const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

/// Fixed order, no drawer — controls inside one section shrink in place
/// when unused instead of being pulled out of their declared position.
class AdaptiveInlinePanel extends ConsumerStatefulWidget {
  const AdaptiveInlinePanel({
    super.key,
    required this.scope,
    required this.items,
    this.config = const AdaptiveScopeConfig(),
    this.spacing = 6,
  });

  final String scope;
  final List<AdaptiveItem> items;
  final AdaptiveScopeConfig config;
  final double spacing;

  @override
  ConsumerState<AdaptiveInlinePanel> createState() => _AdaptiveInlinePanelState();
}

class _AdaptiveInlinePanelState extends _ScopeAwareState<AdaptiveInlinePanel> {
  @override
  String get scope => widget.scope;
  @override
  AdaptiveScopeConfig get config => widget.config;
  @override
  List<AdaptiveItem> get items => widget.items;

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    final TierResult tier = watchTier();
    final List<Widget> children = <Widget>[];
    for (int i = 0; i < widget.items.length; i++) {
      final AdaptiveItem item = widget.items[i];
      // Collapsed tier still renders (never removed for inline items) — it
      // just maps to the minimum emphasis step, i.e. "shrink in place."
      final int step = tier.collapsedIds.contains(item.id) ? 0 : (tier.emphasisStepById[item.id] ?? 0);
      children.add(
        AnimatedSize(
          key: ValueKey<String>(item.id),
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeInOut,
          alignment: Alignment.topCenter,
          child: item.builder(context, step),
        ),
      );
      if (i != widget.items.length - 1) children.add(SizedBox(height: widget.spacing));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}
