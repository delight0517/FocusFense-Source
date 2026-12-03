import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'app_logger.dart';
import 'database_service.dart';

/// Keeps a bounded, local-only record of schedule changes and their outcomes.
/// Payloads are limited to schedule data; credentials and unrelated settings
/// must never be passed to this service.
class ScheduleAuditService {
  ScheduleAuditService._();
  static final ScheduleAuditService instance = ScheduleAuditService._();

  static const int retentionDays = 15;

  Database get _db => DatabaseService.instance.db;

  Future<void> record({
    required String action,
    required String source,
    required Object? before,
    required Object? requested,
    required String outcome,
    String? detail,
  }) async {
    try {
      final DateTime now = DateTime.now();
      await _db.insert('schedule_audit', <String, Object?>{
        'occurred_at': now.toIso8601String(),
        'action': action,
        'source': source,
        'before_json': _encode(before),
        'requested_json': _encode(requested),
        'outcome': outcome,
        'detail': detail,
      });
      await prune(now: now);
    } catch (error, stack) {
      AppLogger.instance.error(
        'schedule_audit: could not persist event',
        error: error,
        stack: stack,
      );
    }
  }

  Future<void> prune({DateTime? now}) async {
    final DateTime cutoff = (now ?? DateTime.now()).subtract(
      const Duration(days: retentionDays),
    );
    await _db.delete(
      'schedule_audit',
      where: 'occurred_at < ?',
      whereArgs: <Object?>[cutoff.toIso8601String()],
    );
  }

  String? _encode(Object? value) {
    if (value == null) return null;
    try {
      return jsonEncode(value);
    } catch (_) {
      return jsonEncode(value.toString());
    }
  }
}
