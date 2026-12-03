// Adaptive Usage-Based UI — shared scoring engine.
//
// Framework-agnostic on purpose: pure Dart, no Flutter/Riverpod imports.
// This file is designed to be copy-pasted verbatim into any other app that
// wants the same "frequently-used rises & grows, unused sinks & shrinks"
// behavior — see 23_app_Releaser/files/Adaptive_Usage_UI_Blueprint.md for
// the full design rationale, the per-control "visit" event definitions,
// and the app-specific adapter each target app must write around this
// engine (a Riverpod StateNotifier here in timer1, a ChangeNotifier
// singleton in 6VPN Blocker, etc).
//
// The engine itself only knows about flat (scope, id) records — it has no
// concept of "tabs" vs "settings sections" vs "a single switch inside a
// section." Recursive/nested application (e.g. tiering a settings group,
// AND separately tiering the switches inside that group) is achieved by
// the caller instantiating one UsageTrackerEngine per scope string, not by
// anything special in this class.

// ALIGNED 2026-08-18 with the cross-app canonical blueprint
// (23_app_Releaser/files/Adaptive_UI_Usage_Blueprint.md), first implemented
// and verified in 브레인와이어 (web) and rolled out to 8 sibling apps via the
// shared hub. This file was originally written independently before that
// blueprint's existence was discovered mid-session; it has been reconciled
// to match: same score formula (부품 B), same "recompute once per app
// entry, never move things under the user's cursor" rule (부품 C), and adds
// the required developer usage panel (블루프린트 §2). Kept as the Flutter
// reference implementation for that document's §5/§6.
//
// UPDATED 2026-08-18b per the blueprint's "부품 B 개정" section — user
// feedback was that the reorder felt too sluggish (halfLifeDays=14 meant ~4
// weeks to fall out of pin) and that raw cumulative score can't tell a
// genuinely-cooling old favorite apart from a brand-new rising feature (both
// just looked like "mid score"). Two changes: (1) halfLifeDays default
// dropped 14 -> 5 for a snappier feel, still overridable per scope; (2) a
// separate trend axis (RISING/DECLINING/STEADY/DORMANT/DEAD) computed from
// day-bucketed recent-vs-prior window counts, deliberately NOT gated by the
// "compute once per entry" rule (that rule protects the visible tier/order
// from moving under the user — trend is pure dev-panel information, safe to
// recompute anytime).
//
// UPDATED 2026-08-20 per the blueprint's §1.5/§1.6/§1.7 revision (a brainwire
// data-loss incident led to a broader philosophy change, retrofitted here):
// (1) §1.5 — `recordVisit`/`count` alone conflates exploring (opened a tab,
// tapped to look) with genuine use (a real, non-trivial, non-undo-needing
// change). Added `UsageKind` (tab/section/action/outcome) + `recordOutcome`
// as an ADDITIONAL signal alongside the unchanged navigation counter — never
// a replacement, since navigation still legitimately drives tiering (부품
// C). (2) §1.6 — this data must never be end-user-reachable; timer1's dev
// panel is removed from the normal 진단 tab and replaced with a periodic/
// on-quit export to `%LocalAppData%\LaunchPad\usage_export_timer1.json` (see
// usage_export_service.dart). (3) §1.7 — audited: SQLite `settings` table is
// never touched by onUpgrade, and no install script deletes the data
// directory, so persistence across updates was already sound; the one real
// gap found was settings_tab.dart using a Korean group TITLE as the tracked
// key (label-based, banned by 부품 A) — fixed by introducing stable
// `sec.*` ids there.

import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:math' as math;

/// Minimal key-value persistence seam. Each app implements this with a
/// 3-line adapter over whatever generic settings store it already has
/// (timer1: SettingsService.getString/setString; 6VPN:
/// LocalDatabase.getSettingValue/setSettingValue). No new DB tables.
abstract class KvStore {
  Future<String?> get(String key);
  Future<void> set(String key, String value);
}

/// Per-scope tunables. Defaults match the values worked out in the
/// blueprint's design pass; override per scope if a container's usage
/// pattern genuinely warrants different thresholds.
class AdaptiveScopeConfig {
  const AdaptiveScopeConfig({
    this.halfLifeDays = 5,
    this.pinnedMinScore = 6.0,
    this.pinnedMinVisits = 8,
    this.collapsedMaxScore = 0.5,
    this.collapsedMinVisits = 3,
    this.graceDays = 7,
    this.graceMinExposure = 3,
    this.minSampleSizeForCollapse = 5,
    this.maxCollapsedFraction = 0.5,
    this.emphasisT1 = 2.0,
    this.emphasisT2 = 4.0,
    this.emphasisT3 = 6.0,
    this.debounce = const Duration(seconds: 2),
    this.neverCollapseIds = const <String>{},
    this.trendShortWindowDays = 3,
    this.trendPriorWindowDays = 3,
    this.trendRiseRatio = 1.8,
    this.trendFallRatio = 0.4,
    this.trendMinSignal = 2,
    this.dailyBucketRetentionDays = 14,
    this.kind = UsageKind.action,
  });

  /// 부품 B 개정 (2026-08-18b): 14 -> 5. "안 쓴 지 2주면 눈에 띄게 가라앉는다"는
  /// 체감이 되도록 단축 — 기존 14일 기준으로는 pin에서 완전히 빠지기까지 실측 약
  /// 4주가 걸려 "둔하다"는 피드백을 받음. 여전히 스코프별 오버라이드 가능.
  final int halfLifeDays;
  final double pinnedMinScore;
  final int pinnedMinVisits;
  final double collapsedMaxScore;
  final int collapsedMinVisits;
  final int graceDays;
  final int graceMinExposure;
  final int minSampleSizeForCollapse;
  final double maxCollapsedFraction;
  final double emphasisT1;
  final double emphasisT2;
  final double emphasisT3;
  final Duration debounce;

  /// Ids that must never be tiered into the collapsed drawer, no matter how
  /// low their score (e.g. an app's de-facto home screen). Documented
  /// exception, not a silent hardcode — see blueprint §"알려진 제약".
  final Set<String> neverCollapseIds;

  // 부품 B 개정 (2026-08-18b) — 추세(트렌드) 판정 파라미터. 블루프린트 §1 "부품 B
  // 개정" 표와 동일한 기본값. "최근" 구간(trendShortWindowDays)과 그 직전 구간
  // (trendPriorWindowDays)의 방문 수를 비교해 RISING/DECLINING을 가른다.
  final int trendShortWindowDays;
  final int trendPriorWindowDays;
  final double trendRiseRatio;
  final double trendFallRatio;
  final int trendMinSignal;

  /// 일별 방문 버킷(dailyBuckets) 보관 기간 — 추세 계산에 필요한 두 창의 합
  /// (trendShortWindowDays + trendPriorWindowDays)보다 여유 있게 잡아 무한정
  /// 커지지 않게 저장/로드 시점마다 이보다 오래된 버킷을 정리한다.
  final int dailyBucketRetentionDays;

  /// §1.5 개정 — 이 스코프에 속한 id들의 기본 [UsageKind]. 개별 id가
  /// [UsageTrackerEngine.recordOutcome]으로 실사용이 기록되면 그 id만
  /// [UsageKind.outcome]으로 승격되고, 이 기본값은 나머지(탐색성) id에만
  /// 적용된다 — 스코프 전체를 outcome으로 선언하는 용도가 아니다.
  final UsageKind kind;
}

/// §1.5 개정 (2026-08-20) — "탐색(navigation)"과 "실사용(outcome)"을 분리하는
/// 축. tab/section/action은 전부 기존 부품 A/B/C(재편용 usageScore)가 그대로
/// 쓰는 탐색 신호이고, outcome만 "이 사용자가 이 기능으로 실제 이득을
/// 봤는가"를 answering하는 별도 지표다. 판정 기준(블루프린트 §1.5): "이 행동
/// 이후 사용자의 데이터/진행 상태에 되돌릴 필요가 없는 유의미한 변화가
/// 남았는가?" — 애매하면 기본은 action(탐색).
enum UsageKind {
  /// 탭 진입.
  tab,

  /// 섹션/그룹 펼치기 등 화면 구획 단위 탐색.
  section,

  /// 버튼/컨트롤 조작이지만 결과가 없는 것(열기/보기/스킵/취소).
  action,

  /// 실제 결과/변화를 만든 조작(설정 실제 변경 반영, 저장, 채점 완료 등).
  outcome,
}

/// 부품 B 개정 (2026-08-18b) — 누적 점수 하나로 줄세우는 대신, 방향성을 별도
/// 축으로 분류한다. 재편(부품 C, "진입 시 1회 계산")과는 무관 — 순전히 개발자
/// 패널의 정보 표시용이라 아무 때나 다시 계산해도 안전하다.
enum UsageTrend {
  /// 최근 짧은 창의 사용량이 그 직전 창보다 뚜렷이 늘어난 경우.
  rising,

  /// 최근 짧은 창의 사용량이 그 직전 창보다 뚜렷이 줄어든 경우.
  declining,

  /// 방향성 변화 없이 꾸준히 쓰이는 중 (score가 유의미하게 있음).
  steady,

  /// score ≈ 0이고 아직 유예기간 이내 — 신규 등록이라 판단 보류.
  dormant,

  /// score ≈ 0이고 유예기간이 지남 — 삭제 후보.
  dead,
}

/// Milliseconds-since-epoch -> whole-day index (UTC-agnostic on purpose —
/// only relative day differences matter here, not calendar alignment).
int _dayKey(int ms) => ms ~/ 86400000;

class _Entry {
  _Entry({
    required this.count,
    required this.lastVisitedAt,
    required this.firstSeenAt,
    Map<int, int>? dailyBuckets,
    this.outcomeCount = 0,
  }) : dailyBuckets = dailyBuckets ?? <int, int>{};

  int count;
  int lastVisitedAt;
  final int firstSeenAt;

  /// §1.5 개정 (2026-08-20) — `count`(탐색/방문)와 별도로 세는 "진짜 사용"
  /// 횟수. 재편(부품 C)의 usageScore에는 절대 섞여 들어가지 않는다 — 순전히
  /// 개발자 패널/LaunchPad 내보내기용 별도 신호.
  int outcomeCount;

  /// 부품 B 개정 (2026-08-18b) — dayKey -> that day's visit count, used only
  /// for trend classification (recent-window-vs-prior-window). Trimmed on
  /// every persist to [AdaptiveScopeConfig.dailyBucketRetentionDays] so this
  /// never grows unbounded.
  final Map<int, int> dailyBuckets;

  Map<String, Object?> toJson() => <String, Object?>{
        'count': count,
        'outcomeCount': outcomeCount,
        'lastVisitedAt': lastVisitedAt,
        'firstSeenAt': firstSeenAt,
        'dailyBuckets': dailyBuckets.map((int k, int v) => MapEntry<String, Object?>(k.toString(), v)),
      };

  static _Entry fromJson(Map<String, Object?> json, int now) {
    final Map<int, int> buckets = <int, int>{};
    final Object? rawBuckets = json['dailyBuckets'];
    if (rawBuckets is Map) {
      rawBuckets.forEach((Object? k, Object? v) {
        final int? dayKey = int.tryParse('$k');
        final int? count = (v as num?)?.toInt();
        if (dayKey != null && count != null) buckets[dayKey] = count;
      });
    }
    return _Entry(
      count: (json['count'] as num?)?.toInt() ?? 0,
      outcomeCount: (json['outcomeCount'] as num?)?.toInt() ?? 0,
      lastVisitedAt: (json['lastVisitedAt'] as num?)?.toInt() ?? now,
      firstSeenAt: (json['firstSeenAt'] as num?)?.toInt() ?? now,
      dailyBuckets: buckets,
    );
  }
}

class TierResult {
  const TierResult({
    required this.pinnedId,
    required this.emphasisStepById,
    required this.collapsedIds,
    required this.normalOrderedIds,
  });

  static const TierResult empty = TierResult(
    pinnedId: null,
    emphasisStepById: <String, int>{},
    collapsedIds: <String>{},
    normalOrderedIds: <String>[],
  );

  final String? pinnedId;

  /// Emphasis step (0..3) for every id that is NOT collapsed and NOT the
  /// pinned id (pinned items render via their own dedicated shortcut UI).
  final Map<String, int> emphasisStepById;

  final Set<String> collapsedIds;

  /// Every non-collapsed, non-pinned id, sorted by descending score (ties
  /// broken by original declaration order so untouched-but-freshly-added
  /// items don't jump around arbitrarily).
  final List<String> normalOrderedIds;
}

/// Scope-local usage tracker: owns one JSON blob (`ui_usage:<scope>`) in the
/// host app's KV store, tracks per-id visit stats, and computes tiers.
class UsageTrackerEngine {
  UsageTrackerEngine({
    required this.scope,
    required this.config,
    required this.store,
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final String scope;
  final AdaptiveScopeConfig config;
  final KvStore store;
  final int Function() _nowMs;

  final Map<String, _Entry> _entries = <String, _Entry>{};
  final Map<String, int> _lastRecordedAt = <String, int>{};

  /// §1.5 개정 (2026-08-20) — id별 [UsageKind] 분류. In-memory only (not
  /// persisted) — call sites re-declare kind on every app start via
  /// [registerKind]/[recordOutcome], so this always reflects the current
  /// code's classification rather than a possibly-stale saved value.
  final Map<String, UsageKind> _kindById = <String, UsageKind>{};
  bool _loaded = false;
  bool _dirty = false;

  String get _key => 'ui_usage:$scope';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final String? raw = await store.get(_key);
    if (raw == null) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        final Object? entries = decoded['entries'];
        if (entries is Map) {
          final int now = _nowMs();
          entries.forEach((Object? id, Object? value) {
            if (id is String && value is Map) {
              _entries[id] = _Entry.fromJson(Map<String, Object?>.from(value), now);
            }
          });
        }
      }
    } catch (_) {
      // Corrupt/unexpected blob — start clean rather than throwing; usage
      // stats are best-effort, never load-bearing for app correctness.
    }
  }

  /// Registers an id's existence without counting it as a visit. Sets
  /// `firstSeenAt` the first time this id is ever seen — this timestamp
  /// (not lastVisitedAt) drives the cold-start grace period in §tiersFor.
  void ensureRegistered(String id) {
    if (_entries.containsKey(id)) return;
    final int now = _nowMs();
    _entries[id] = _Entry(count: 0, lastVisitedAt: now, firstSeenAt: now);
    _dirty = true;
  }

  /// §1.5 개정 — sets [id]'s [UsageKind] IF it hasn't already been
  /// classified this session. Called every pass from the scope notifier
  /// with the scope's default kind, so it must never clobber a more
  /// specific classification an earlier [recordOutcome] call already set —
  /// that's why this is `putIfAbsent`, not an overwrite.
  void registerKind(String id, UsageKind kind) {
    _kindById.putIfAbsent(id, () => kind);
  }

  /// The [UsageKind] currently on record for [id] — the scope's default
  /// [AdaptiveScopeConfig.kind] until/unless [recordOutcome] has upgraded it.
  UsageKind kindOf(String id) => _kindById[id] ?? config.kind;

  /// 부품 B (블루프린트 §1) — recency-weighted frequency:
  /// `score = count * 0.5^(daysSinceLastUse / halfLifeDays)`. A
  /// never-visited id scores 0 and is handled entirely by the cold-start
  /// grace rule in [tiersFor], not by this formula.
  double _score(_Entry e, int now) {
    if (e.count <= 0) return 0.0;
    final double daysSinceLastUse = (now - e.lastVisitedAt) / 86400000.0;
    return e.count * math.pow(0.5, daysSinceLastUse / config.halfLifeDays).toDouble();
  }

  /// Records a genuine "use" of [id] — a real interaction (toggled a
  /// switch, released a slider, tapped a button), never a passive view.
  /// Debounced per-id so a rapid double-fire doesn't inflate the score.
  /// This only updates the underlying data — it does NOT recompute the
  /// visible tiers (see [tiersFor]'s "compute once per entry" contract).
  void recordVisit(String id) {
    final int now = _nowMs();
    final int? last = _lastRecordedAt[id];
    if (last != null && now - last < config.debounce.inMilliseconds) return;
    _lastRecordedAt[id] = now;

    final int today = _dayKey(now);
    final _Entry? existing = _entries[id];
    if (existing == null) {
      final _Entry fresh = _Entry(count: 1, lastVisitedAt: now, firstSeenAt: now);
      fresh.dailyBuckets[today] = 1;
      _entries[id] = fresh;
    } else {
      existing.count += 1;
      existing.lastVisitedAt = now;
      existing.dailyBuckets[today] = (existing.dailyBuckets[today] ?? 0) + 1;
    }
    _dirty = true;
    unawaited(_schedulePersist());
  }

  /// §1.5 개정 (2026-08-20) — records a genuine "실사용" (outcome), NOT a
  /// visit. Deliberately independent of [recordVisit] and [_score]/[tiersFor]
  /// — this must never influence tiering/reordering (부품 C), it is purely
  /// the "did this leave a real change" signal for the dev panel / LaunchPad
  /// export (블루프린트 §1.5). Call sites should still call [recordVisit]
  /// separately if the same interaction should ALSO count toward navigation
  /// scoring (most outcome actions do — e.g. flipping a settings switch is
  /// both "visited this control" and "made a real change").
  void recordOutcome(String id) {
    _kindById[id] = UsageKind.outcome;
    final int now = _nowMs();
    final _Entry? existing = _entries[id];
    if (existing == null) {
      _entries[id] = _Entry(count: 0, lastVisitedAt: now, firstSeenAt: now, outcomeCount: 1);
    } else {
      existing.outcomeCount += 1;
    }
    _dirty = true;
    unawaited(_schedulePersist());
  }

  Future<void>? _pendingPersist;
  Future<void> _schedulePersist() {
    // Coalesce bursts of recordVisit calls into one write; no periodic
    // timer involved — this future resolves once and is not re-armed until
    // the next dirty state, satisfying the "no polling" constraint.
    _pendingPersist ??= Future<void>.delayed(const Duration(milliseconds: 500), () async {
      _pendingPersist = null;
      if (!_dirty) return;
      _dirty = false;
      await _persist();
    });
    return _pendingPersist!;
  }

  /// Drops dailyBuckets entries older than [AdaptiveScopeConfig.dailyBucketRetentionDays]
  /// — trend classification only ever needs the last (trendShortWindowDays +
  /// trendPriorWindowDays) days, so this keeps the persisted blob bounded
  /// regardless of how long an id has existed.
  void _pruneOldBuckets(int now) {
    final int cutoff = _dayKey(now) - config.dailyBucketRetentionDays;
    for (final _Entry e in _entries.values) {
      e.dailyBuckets.removeWhere((int day, int _) => day < cutoff);
    }
  }

  Future<void> _persist() async {
    _pruneOldBuckets(_nowMs());
    final Map<String, Object?> blob = <String, Object?>{
      'version': 2,
      'halfLifeDays': config.halfLifeDays,
      'entries': _entries.map((String id, _Entry e) => MapEntry<String, Object?>(id, e.toJson())),
    };
    await store.set(_key, jsonEncode(blob));
  }

  /// Pure function over current in-memory state + now. [liveIds] is the
  /// full set of ids the caller is currently rendering this pass (so a
  /// removed feature naturally stops being tiered without extra cleanup
  /// code, and a brand-new id gets cold-start treatment automatically).
  ///
  /// 부품 C (블루프린트 §1) — **call this ONCE per app/screen entry and
  /// cache the result for that session**, not on every rebuild/visit. The
  /// blueprint is explicit that re-tiering while the user is actively
  /// looking at (and about to tap) a control is "the single worst UX
  /// mistake" this feature can make — items must never visibly move under
  /// the user's cursor. `recordVisit` above intentionally does not trigger
  /// a re-tier; a fresh [tiersFor] call only happens on the next natural
  /// entry point (app restart, or a scope's owning screen being remounted).
  TierResult tiersFor(List<String> liveIds) {
    if (liveIds.isEmpty) return TierResult.empty;
    final int now = _nowMs();

    for (final String id in liveIds) {
      ensureRegistered(id);
    }

    final Map<String, double> scoreById = <String, double>{};
    for (final String id in liveIds) {
      scoreById[id] = _score(_entries[id]!, now);
    }

    // Pinned: single highest scorer in the whole scope, only past the bar.
    String? pinnedId;
    double bestScore = -1;
    for (final String id in liveIds) {
      final _Entry e = _entries[id]!;
      final double score = scoreById[id]!;
      if (score >= config.pinnedMinScore &&
          e.count >= config.pinnedMinVisits &&
          score > bestScore) {
        bestScore = score;
        pinnedId = id;
      }
    }

    // Collapse eligibility, respecting cold-start grace + neverCollapseIds
    // + the "never collapse more than half, and never below a minimum
    // sample size" guards against a near-empty or all-fresh container.
    final Set<String> collapseCandidates = <String>{};
    if (liveIds.length >= config.minSampleSizeForCollapse) {
      for (final String id in liveIds) {
        if (id == pinnedId) continue;
        if (config.neverCollapseIds.contains(id)) continue;
        final _Entry e = _entries[id]!;
        final double score = scoreById[id]!;
        final double ageDays = (now - e.firstSeenAt) / 86400000.0;
        final bool pastGrace = e.count >= config.graceMinExposure && ageDays >= config.graceDays;
        if (pastGrace && score <= config.collapsedMaxScore && e.count >= config.collapsedMinVisits) {
          collapseCandidates.add(id);
        }
      }
    }
    final int maxCollapsed = (liveIds.length * config.maxCollapsedFraction).ceil();
    List<String> collapsedOrdered = collapseCandidates.toList()
      ..sort((String a, String b) => scoreById[a]!.compareTo(scoreById[b]!));
    if (collapsedOrdered.length > maxCollapsed) {
      collapsedOrdered = collapsedOrdered.sublist(0, maxCollapsed);
    }
    final Set<String> collapsedIds = collapsedOrdered.toSet();

    // Normal: everything not collapsed, sorted desc by score, ties by
    // declared order. The pinned id (if any) stays in this list too, at
    // max emphasis — pinning is an ADDITIONAL surfaced shortcut, not a
    // removal from its normal container (avoids the pinned tab/section
    // disappearing from its regular list, which would be a confusing and
    // needlessly fragile navigation change).
    final List<String> normalIds = liveIds.where((String id) => !collapsedIds.contains(id)).toList();
    final Map<String, int> declOrder = <String, int>{
      for (int i = 0; i < liveIds.length; i++) liveIds[i]: i,
    };
    normalIds.sort((String a, String b) {
      final int cmp = scoreById[b]!.compareTo(scoreById[a]!);
      if (cmp != 0) return cmp;
      return declOrder[a]!.compareTo(declOrder[b]!);
    });

    final Map<String, int> stepById = <String, int>{};
    for (final String id in normalIds) {
      final double score = scoreById[id]!;
      int step = 0;
      if (score >= config.emphasisT3) {
        step = 3;
      } else if (score >= config.emphasisT2) {
        step = 2;
      } else if (score >= config.emphasisT1) {
        step = 1;
      }
      stepById[id] = step;
    }

    return TierResult(
      pinnedId: pinnedId,
      emphasisStepById: stepById,
      collapsedIds: collapsedIds,
      normalOrderedIds: normalIds,
    );
  }

  /// Sum of [entry]'s dailyBuckets for the half-open day range
  /// `[today - endDaysAgo, today - startDaysAgo)` (startDaysAgo < endDaysAgo).
  int _windowCount(_Entry entry, int now, int startDaysAgo, int endDaysAgo) {
    final int today = _dayKey(now);
    int sum = 0;
    for (int daysAgo = startDaysAgo; daysAgo < endDaysAgo; daysAgo++) {
      sum += entry.dailyBuckets[today - daysAgo] ?? 0;
    }
    return sum;
  }

  /// 부품 B 개정 (2026-08-18b) — RISING/DECLINING/STEADY/DORMANT/DEAD 분류.
  /// 재편(부품 C)과 무관한 순수 정보용 계산이라 [tiersFor]의 "진입 시 1회"
  /// 제약을 받지 않는다 — 호출할 때마다 그 순간 기준으로 다시 계산해도 안전.
  UsageTrend trendFor(String id, {int? now}) {
    final int nowMs = now ?? _nowMs();
    final _Entry? entry = _entries[id];
    if (entry == null) return UsageTrend.dormant;

    final double score = _score(entry, nowMs);
    final double ageDays = (nowMs - entry.firstSeenAt) / 86400000.0;
    final bool pastGrace = ageDays >= config.graceDays;
    final bool nearZeroScore = score <= config.collapsedMaxScore;

    if (nearZeroScore) {
      return pastGrace ? UsageTrend.dead : UsageTrend.dormant;
    }

    final int recentCount = _windowCount(entry, nowMs, 0, config.trendShortWindowDays);
    final int priorCount = _windowCount(
      entry,
      nowMs,
      config.trendShortWindowDays,
      config.trendShortWindowDays + config.trendPriorWindowDays,
    );

    if (recentCount >= config.trendMinSignal && recentCount >= priorCount * config.trendRiseRatio) {
      return UsageTrend.rising;
    }
    if (priorCount > 0 && recentCount <= priorCount * config.trendFallRatio) {
      return UsageTrend.declining;
    }
    return UsageTrend.steady;
  }

  /// 블루프린트 §2 — data for the developer usage panel. This is the
  /// actual point of the whole feature per the user's original request
  /// ("개발자 입장으로 강조해야할 기능이 뭔지를 가시적으로 볼수 있길 원해"):
  /// reordering/collapsing the end-user UI is a side effect, this is the
  /// primary deliverable.
  DevPanelStats devPanelStats(List<String> liveIds) {
    final int now = _nowMs();
    final List<DevPanelRow> rows = <DevPanelRow>[];
    for (final String id in liveIds) {
      final _Entry? entry = _entries[id];
      final int count = entry?.count ?? 0;
      final double score = entry == null ? 0.0 : _score(entry, now);
      final double ageDays = entry == null ? 0.0 : (now - entry.firstSeenAt) / 86400000.0;
      final bool pastGrace = ageDays >= config.graceDays;
      rows.add(DevPanelRow(
        id: id,
        count: count,
        outcomeCount: entry?.outcomeCount ?? 0,
        kind: kindOf(id),
        lastVisitedAt: entry?.lastVisitedAt,
        score: score,
        // 죽은 기능: 유예기간이 지났는데 한 번도 안 쓰인 것 — 삭제 후보.
        isDead: pastGrace && count == 0,
        // 식은 기능: 과거엔 썼지만(count>0) 최근엔 점수가 임계 이하로 식은 것
        // — 재노출/개선 후보 (죽은 기능과 달리 "써본 적은 있다"가 핵심 차이).
        isCooling: pastGrace && count > 0 && score <= config.collapsedMaxScore,
        trend: trendFor(id, now: now),
      ));
    }
    rows.sort((DevPanelRow a, DevPanelRow b) => b.score.compareTo(a.score));
    return DevPanelStats(rows: rows);
  }

  /// 블루프린트 §2 항목 5 — 통계 초기화(UI를 크게 바꾼 뒤 이전 통계가 판단을
  /// 오염시킬 때). 다음 [tiersFor] 호출부터 콜드스타트로 다시 시작한다.
  void resetStats() {
    _entries.clear();
    _dirty = true;
    unawaited(_schedulePersist());
  }
}

class DevPanelRow {
  const DevPanelRow({
    required this.id,
    required this.count,
    required this.outcomeCount,
    required this.kind,
    required this.lastVisitedAt,
    required this.score,
    required this.isDead,
    required this.isCooling,
    required this.trend,
  });

  final String id;
  final int count;

  /// §1.5 개정 (2026-08-20) — "진짜 사용" 횟수, [count](탐색/방문)와 별도.
  final int outcomeCount;

  /// §1.5 개정 — 이 id의 [UsageKind] 분류(tab/section/action/outcome).
  final UsageKind kind;
  final int? lastVisitedAt;
  final double score;
  final bool isDead;
  final bool isCooling;

  /// 부품 B 개정 (2026-08-18b) — RISING/DECLINING/STEADY/DORMANT/DEAD. isDead/
  /// isCooling과 겹치는 정보지만(둘 다 유지), trend는 "지금 오르는 중인지"까지
  /// 구분해 보여주는 게 목적이라 별도로 남겨둔다.
  final UsageTrend trend;
}

class DevPanelStats {
  const DevPanelStats({required this.rows});
  final List<DevPanelRow> rows;

  List<DevPanelRow> get deadRows => rows.where((DevPanelRow r) => r.isDead).toList();
  List<DevPanelRow> get coolingRows => rows.where((DevPanelRow r) => r.isCooling).toList();
  List<DevPanelRow> get risingRows => rows.where((DevPanelRow r) => r.trend == UsageTrend.rising).toList();

  /// §1.5 개정 (2026-08-20) — 탐색(navigation) 클릭 합계와 실사용(outcome)
  /// 합계를 절대 합산하지 않고 별도로 보여준다("클릭은 50번인데 실제 outcome은
  /// 2번"처럼 차이가 드러나야 이 지표의 존재 이유가 산다 — 블루프린트 §1.5).
  int get navigationTotal => rows.fold(0, (int a, DevPanelRow r) => a + r.count);
  int get outcomeTotal => rows.fold(0, (int a, DevPanelRow r) => a + r.outcomeCount);
}
