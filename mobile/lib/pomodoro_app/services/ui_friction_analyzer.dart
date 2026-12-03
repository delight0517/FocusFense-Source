// UI Friction Detection — Phase 1 analyzer.
//
// Reads the local event log written by UiFrictionService and turns it into
// a report: which settings look "buried" (scrolled-to-a-lot right before
// being used), and for each one, whether it looks like a simple Level 1 fix
// (move it up in its current list — safe to automate) or a Level 2 case
// (the setting may belong in a different section/tab entirely — needs a
// human, per the user's explicit instruction that structural IA changes are
// too big a judgment call to automate blindly). See TODO.md's Phase 1/2/3
// plan for how this feeds into the rest of the pipeline.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ui_friction_service.dart';

/// A setting needs at least this many logged friction events before the
/// analyzer will say anything about it — one scroll-then-tap could just be
/// a distracted user, not a buried setting. Kept low (this is a brand-new
/// feature with zero history on first run) but non-trivial.
const int kMinEventsForSignal = 3;

/// Average scroll distance above which we no longer trust "just reorder it
/// higher" to fix things — that much scrolling usually means the setting
/// is not merely low in its list, it's probably filed under the wrong
/// section/tab altogether. Chosen as 2x the logging threshold itself.
const double kStructuralScrollThresholdPx = kFrictionScrollThresholdPx * 2;

enum FrictionLevel {
  /// Simple reorder within its existing list — safe to automate.
  level1Reorder,

  /// Looks structural (wrong section/tab, or a bigger IA question) —
  /// flagged for a human to review, never auto-applied.
  level2StructuralReview,
}

class BuriedSettingFinding {
  const BuriedSettingFinding({
    required this.settingId,
    required this.eventCount,
    required this.avgScrollPx,
    required this.maxScrollPx,
    required this.level,
  });

  final String settingId;
  final int eventCount;
  final double avgScrollPx;
  final double maxScrollPx;
  final FrictionLevel level;

  String get suggestion => level == FrictionLevel.level1Reorder
      ? '리스트 안에서 더 위로 옮기는 걸 검토 (단순 재배치)'
      : '섹션/탭 자체가 잘못됐을 가능성 — 사람이 직접 검토 필요 (구조적 변경)';

  Map<String, Object?> toJson() => <String, Object?>{
        'settingId': settingId,
        'eventCount': eventCount,
        'avgScrollPx': double.parse(avgScrollPx.toStringAsFixed(1)),
        'maxScrollPx': double.parse(maxScrollPx.toStringAsFixed(1)),
        'level': level == FrictionLevel.level1Reorder ? 1 : 2,
        'suggestion': suggestion,
      };
}

class UiFrictionReport {
  const UiFrictionReport({
    required this.generatedAtUtc,
    required this.totalEventsConsidered,
    required this.findings,
  });

  final String generatedAtUtc;
  final int totalEventsConsidered;
  final List<BuriedSettingFinding> findings;

  bool get isEmpty => findings.isEmpty;

  List<BuriedSettingFinding> get level1 =>
      findings.where((BuriedSettingFinding f) => f.level == FrictionLevel.level1Reorder).toList();
  List<BuriedSettingFinding> get level2 =>
      findings.where((BuriedSettingFinding f) => f.level == FrictionLevel.level2StructuralReview).toList();

  Map<String, Object?> toJson() => <String, Object?>{
        'generatedAtUtc': generatedAtUtc,
        'totalEventsConsidered': totalEventsConsidered,
        'findings': findings.map((BuriedSettingFinding f) => f.toJson()).toList(),
      };
}

class UiFrictionAnalyzer {
  UiFrictionAnalyzer._();

  static const String _kReportFileName = 'ui_friction_report.json';

  /// Reads the event log, computes the report, AND writes it to
  /// `ui_friction_report.json` next to the log (same app-support dir) —
  /// that written file is what `scripts/export_ui_friction_report.ps1`
  /// reads to decide whether there's anything worth pushing to the hub, so
  /// the git/push logic never has to duplicate this analysis in PowerShell.
  static Future<UiFrictionReport> analyzeAndPersist() async {
    final List<FrictionEvent> events = await UiFrictionService.instance.loadAll();
    final Map<String, List<FrictionEvent>> bySetting = <String, List<FrictionEvent>>{};
    for (final FrictionEvent e in events) {
      bySetting.putIfAbsent(e.settingId, () => <FrictionEvent>[]).add(e);
    }

    final List<BuriedSettingFinding> findings = <BuriedSettingFinding>[];
    bySetting.forEach((String id, List<FrictionEvent> evs) {
      if (evs.length < kMinEventsForSignal) return;
      final double avg = evs.map((FrictionEvent e) => e.scrollPixelsBefore).reduce((double a, double b) => a + b) /
          evs.length;
      final double maxPx =
          evs.map((FrictionEvent e) => e.scrollPixelsBefore).reduce((double a, double b) => a > b ? a : b);
      // Simple, explainable heuristic (deliberately not ML/statistics —
      // this needs to be auditable by a human reading this file): a
      // consistently very large scroll distance suggests "wrong place
      // entirely" (Level 2); a moderate-but-real distance suggests "just
      // needs to move up" (Level 1). See kStructuralScrollThresholdPx doc.
      final FrictionLevel level =
          avg >= kStructuralScrollThresholdPx ? FrictionLevel.level2StructuralReview : FrictionLevel.level1Reorder;
      findings.add(BuriedSettingFinding(
        settingId: id,
        eventCount: evs.length,
        avgScrollPx: avg,
        maxScrollPx: maxPx,
        level: level,
      ));
    });

    findings.sort((BuriedSettingFinding a, BuriedSettingFinding b) => b.avgScrollPx.compareTo(a.avgScrollPx));

    final UiFrictionReport report = UiFrictionReport(
      generatedAtUtc: DateTime.now().toUtc().toIso8601String(),
      totalEventsConsidered: events.length,
      findings: findings,
    );

    await _persistReport(report);
    return report;
  }

  static Future<void> _persistReport(UiFrictionReport report) async {
    try {
      final Directory base = await getApplicationSupportDirectory();
      final File f = File(p.join(base.path, _kReportFileName));
      await f.writeAsString(const JsonEncoder.withIndent('  ').convert(report.toJson()));
    } catch (_) {
      // Best-effort — the in-memory report is still returned to the caller
      // (diagnostics tab) even if the on-disk copy fails to write.
    }
  }
}
