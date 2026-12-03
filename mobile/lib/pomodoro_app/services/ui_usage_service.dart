// Riverpod glue for the Adaptive Usage-Based UI feature — see
// usage_tracker_engine.dart for the framework-agnostic scoring core, and
// 23_app_Releaser/files/Adaptive_Usage_UI_Blueprint.md for the full design.

import 'dart:async' show unawaited;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_service.dart';
import 'usage_tracker_engine.dart';

class _SettingsServiceKvStore implements KvStore {
  const _SettingsServiceKvStore();

  @override
  Future<String?> get(String key) => SettingsService.instance.getString(key);

  @override
  Future<void> set(String key, String value) => SettingsService.instance.setString(key, value);
}

/// Owns one [UsageTrackerEngine] per scope, lazily loaded. A thin singleton
/// so widgets in different parts of the tree can share the same engine
/// instance for a given scope without threading it through constructors.
class UiUsageService {
  UiUsageService._();
  static final UiUsageService instance = UiUsageService._();

  final Map<String, UsageTrackerEngine> _engines = <String, UsageTrackerEngine>{};
  final Map<String, Future<void>> _loading = <String, Future<void>>{};

  Future<UsageTrackerEngine> engineFor(String scope, AdaptiveScopeConfig config) async {
    final UsageTrackerEngine engine = _engines.putIfAbsent(
      scope,
      () => UsageTrackerEngine(scope: scope, config: config, store: const _SettingsServiceKvStore()),
    );
    await (_loading[scope] ??= engine.load());
    return engine;
  }
}

/// Identifies which scope + config a widget subtree wants tiered. Passed as
/// the `.family` argument so different scopes get independent providers.
class ScopeSpec {
  const ScopeSpec(this.scope, this.config);
  final String scope;
  final AdaptiveScopeConfig config;

  @override
  bool operator ==(Object other) => other is ScopeSpec && other.scope == scope;

  @override
  int get hashCode => scope.hashCode;
}

/// Riverpod-friendly per-scope reactive wrapper. Holds the latest
/// [TierResult] for its scope and exposes [recordVisit]/[setLiveIds] so
/// callers never touch [UsageTrackerEngine] directly. Rebuilds only the
/// widgets watching this specific scope's provider (Riverpod family
/// semantics), not the whole tree.
class UsageScopeNotifier extends StateNotifier<TierResult> {
  UsageScopeNotifier(this._spec) : super(TierResult.empty) {
    unawaited(_init());
  }

  final ScopeSpec _spec;
  UsageTrackerEngine? _engine;
  List<String> _liveIds = const <String>[];

  // 블루프린트 부품 C — "진입 시 1회만 계산." This notifier's lifetime IS
  // that one entry (Riverpod keeps the provider alive for the scope's
  // widget's lifetime; a fresh instance only spins up when that widget
  // remounts, e.g. app restart or navigating away and back) — so "compute
  // once" means: compute once per THIS instance, then never again, no
  // matter how many more visits/setLiveIds calls arrive afterward.
  bool _computed = false;

  Future<void> _init() async {
    _engine = await UiUsageService.instance.engineFor(_spec.scope, _spec.config);
    _maybeRecompute();
  }

  /// Declares which ids are currently rendered by the caller this pass.
  /// Safe to call every build — cheap no-op if unchanged. Registers any
  /// brand-new id immediately (so it exists for the dev panel / next
  /// entry's tiering) but, per the "compute once" rule, does NOT re-tier
  /// already-visible items just because the live set grew.
  void setLiveIds(List<String> ids) {
    if (_listEquals(_liveIds, ids)) return;
    _liveIds = ids;
    if (_engine == null) return;
    for (final String id in ids) {
      _engine!.ensureRegistered(id);
      // §1.5 개정 — scope의 기본 kind로 등록(이미 recordOutcome으로 더 구체적
      // 분류가 됐다면 registerKind는 putIfAbsent라 덮어쓰지 않는다).
      _engine!.registerKind(id, _spec.config.kind);
    }
    _maybeRecompute();
  }

  /// Records a genuine use — persists to the engine, but per the "never
  /// move things under the user's cursor" rule this deliberately does NOT
  /// trigger a re-tier. The new data is picked up on the next fresh entry.
  void recordVisit(String id) => _engine?.recordVisit(id);

  /// §1.5 개정 (2026-08-20) — records a genuine "실사용"(outcome), a signal
  /// SEPARATE from navigation. Never affects tiering. See
  /// [UsageTrackerEngine.recordOutcome] for the full rationale. Call sites
  /// typically call both [recordVisit] AND this for the same interaction —
  /// the control was both "visited" (navigation/tiering signal) and "used to
  /// make a real change" (outcome signal).
  void recordOutcome(String id) => _engine?.recordOutcome(id);

  void _maybeRecompute() {
    if (_computed) return;
    final UsageTrackerEngine? engine = _engine;
    if (engine == null || _liveIds.isEmpty) return;
    _computed = true;
    state = engine.tiersFor(_liveIds);
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

final StateNotifierProviderFamily<UsageScopeNotifier, TierResult, ScopeSpec> usageScopeProviderFamily =
    StateNotifierProvider.family<UsageScopeNotifier, TierResult, ScopeSpec>(
  (Ref ref, ScopeSpec spec) => UsageScopeNotifier(spec),
);
