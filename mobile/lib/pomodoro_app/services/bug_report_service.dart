import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'app_logger.dart';

const Uuid _uuid = Uuid();

/// "치명적 버그만 3주에 한 번씩 자동으로 클로드로 돌려서 고치도록" (2026-07-29 user
/// request): distinguishes an actual crash/uncaught exception (critical —
/// something a scheduled autofix routine should look at) from a routine
/// `AppLogger.warn`/handled-and-recovered issue (not critical — this app
/// already logs hundreds of those per day for normal operational visibility,
/// see app_logger.dart's retention policy; promoting all of them to "needs a
/// Claude session" would make the autofix routine noisy and expensive).
enum BugSeverity { critical, minor }

class BugReport {
  BugReport({
    required this.id,
    required this.severity,
    required this.message,
    required this.stack,
    required this.firstSeen,
    required this.lastSeen,
    this.occurrences = 1,
    this.resolved = false,
    this.resolvedAt,
  });

  final String id;
  final BugSeverity severity;
  final String message;
  final String stack;
  final DateTime firstSeen;
  DateTime lastSeen;
  int occurrences;
  bool resolved;
  DateTime? resolvedAt;

  /// First line of [message], used as the dedup fingerprint — the same
  /// underlying bug crashing 500 times a day should stay ONE row with a
  /// growing `occurrences` count, not 500 rows.
  String get fingerprint => message.split('\n').first.trim();

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'severity': severity.name,
        'message': message,
        'stack': stack,
        'firstSeen': firstSeen.toIso8601String(),
        'lastSeen': lastSeen.toIso8601String(),
        'occurrences': occurrences,
        'resolved': resolved,
        'resolvedAt': resolvedAt?.toIso8601String(),
      };

  static BugReport? fromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    try {
      return BugReport(
        id: json['id'] as String,
        severity: BugSeverity.values.firstWhere(
          (BugSeverity s) => s.name == json['severity'],
          orElse: () => BugSeverity.minor,
        ),
        message: json['message'] as String? ?? '',
        stack: json['stack'] as String? ?? '',
        firstSeen: DateTime.parse(json['firstSeen'] as String),
        lastSeen: DateTime.parse(json['lastSeen'] as String),
        occurrences: (json['occurrences'] as num?)?.toInt() ?? 1,
        resolved: json['resolved'] as bool? ?? false,
        resolvedAt: json['resolvedAt'] == null ? null : DateTime.parse(json['resolvedAt'] as String),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Persists crash/error reports to `bug_reports.json` next to this app's
/// other data (same `getApplicationSupportDirectory()` folder as the DB and
/// logs — see [AppLogger] — so the existing `scripts/diagnose_*.ps1` folder
/// auto-detection pattern finds it too). A scheduled routine
/// (`scripts/scan_critical_bugs.ps1`) reads this file to decide whether an
/// autofix Claude session is worth running — see that script's doc for the
/// full loop.
class BugReportService {
  BugReportService._();
  static final BugReportService instance = BugReportService._();

  static const int _kMaxEntries = 200;

  File? _file;

  Future<File> _ensureFile() async {
    final File? existing = _file;
    if (existing != null) return existing;
    final Directory base = await getApplicationSupportDirectory();
    final File f = File(p.join(base.path, 'bug_reports.json'));
    if (!await f.exists()) {
      await f.writeAsString('[]');
    }
    _file = f;
    return f;
  }

  Future<List<BugReport>> _readAll() async {
    final File f = await _ensureFile();
    try {
      final Object? decoded = jsonDecode(await f.readAsString());
      if (decoded is! List) return <BugReport>[];
      return decoded.map(BugReport.fromJson).whereType<BugReport>().toList();
    } catch (_) {
      return <BugReport>[];
    }
  }

  Future<void> _writeAll(List<BugReport> reports) async {
    final File f = await _ensureFile();
    // Cap total size so a long-running install never grows this file
    // unbounded — oldest RESOLVED entries drop first, unresolved ones are
    // kept regardless of the cap (never silently lose a bug that still
    // needs fixing).
    List<BugReport> capped = reports;
    if (capped.length > _kMaxEntries) {
      final List<BugReport> unresolved = capped.where((BugReport r) => !r.resolved).toList();
      final List<BugReport> resolved = capped.where((BugReport r) => r.resolved).toList()
        ..sort((BugReport a, BugReport b) => b.lastSeen.compareTo(a.lastSeen));
      final int keepResolved = (_kMaxEntries - unresolved.length).clamp(0, resolved.length);
      capped = <BugReport>[...unresolved, ...resolved.take(keepResolved)];
    }
    await f.writeAsString(jsonEncode(capped.map((BugReport r) => r.toJson()).toList()));
  }

  Future<void> record({
    required BugSeverity severity,
    required String message,
    required String stack,
  }) async {
    try {
      final List<BugReport> reports = await _readAll();
      final String fingerprint = message.split('\n').first.trim();
      final int idx = reports.indexWhere(
        (BugReport r) => !r.resolved && r.fingerprint == fingerprint && r.severity == severity,
      );
      final DateTime now = DateTime.now();
      if (idx >= 0) {
        reports[idx].lastSeen = now;
        reports[idx].occurrences += 1;
      } else {
        reports.add(BugReport(
          id: _uuid.v4(),
          severity: severity,
          message: message,
          stack: stack,
          firstSeen: now,
          lastSeen: now,
        ));
      }
      await _writeAll(reports);
    } catch (e) {
      // Recording a bug must never itself throw — that would compound
      // whatever already went wrong.
      AppLogger.instance.warn('bug_report: failed to record: $e');
    }
  }

  /// Uncaught exceptions from [runZonedGuarded]'s error callback — always
  /// critical (the app didn't handle it, by definition a crash-class event).
  Future<void> recordUncaught(Object error, StackTrace stack) => record(
        severity: BugSeverity.critical,
        message: error.toString(),
        stack: stack.toString(),
      );

  /// Flutter framework errors (widget build/layout/paint exceptions) via
  /// [FlutterError.onError] — also always critical for the same reason.
  Future<void> recordFlutterError(FlutterErrorDetails details) => record(
        severity: BugSeverity.critical,
        message: details.exceptionAsString(),
        stack: details.stack?.toString() ?? '',
      );

  /// For call sites that catch-and-recover but still want this tracked as
  /// non-urgent — e.g. a sync push failing once (already just logged as a
  /// warning elsewhere) isn't worth an autofix session by itself.
  Future<void> recordMinor(String message, {StackTrace? stack}) => record(
        severity: BugSeverity.minor,
        message: message,
        stack: stack?.toString() ?? '',
      );

  Future<List<BugReport>> unresolvedCritical() async {
    final List<BugReport> reports = await _readAll();
    return reports.where((BugReport r) => r.severity == BugSeverity.critical && !r.resolved).toList();
  }

  Future<void> markResolved(String id) async {
    final List<BugReport> reports = await _readAll();
    final int idx = reports.indexWhere((BugReport r) => r.id == id);
    if (idx < 0) return;
    reports[idx].resolved = true;
    reports[idx].resolvedAt = DateTime.now();
    await _writeAll(reports);
  }
}
