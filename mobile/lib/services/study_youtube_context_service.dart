import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_logger.dart';
import 'local_database.dart';
import 'usage_bucket_config_service.dart';

/// Credits server-accepted YouTube playback only inside a completed
/// configured-study-app → other-app → configured-study-app session.
final class StudyYoutubeContextService {
  StudyYoutubeContextService._();
  static final StudyYoutubeContextService instance = StudyYoutubeContextService._();
  static const String usageSubject = 'study|youtube|verified_playback';
  static const int _retentionMs = 35 * 24 * 60 * 60 * 1000;
  static const int _maxWindowMs = 4 * 60 * 60 * 1000;

  bool _loaded = false;
  Future<void> _serial = Future<void>.value();
  bool? _lastWasStudyApp;
  int? _pendingWindowStartMs;
  List<List<int>> _playbackIntervals = <List<int>>[];
  List<List<int>> _studyWindows = <List<int>>[];
  final Map<String, int> _creditedSecondsByDay = <String, int>{};

  Future<void> _runSerialized(Future<void> Function() action) {
    final Future<void> next = _serial.then((_) => action());
    _serial = next.catchError((Object _) {});
    return next;
  }

  File? _ledgerFile() {
    final String base = Platform.environment['LOCALAPPDATA'] ?? '';
    if (base.isEmpty) return null;
    return File(p.join(base, 'FocusFense', 'study_youtube_context_v1.json'));
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final File? file = _ledgerFile();
      if (file == null || !await file.exists()) return;
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      _playbackIntervals = _readIntervals(decoded['playbackIntervals']);
      _studyWindows = _readIntervals(decoded['studyWindows']);
      final Object? raw = decoded['creditedSecondsByDay'];
      if (raw is Map) {
        for (final MapEntry<Object?, Object?> entry in raw.entries) {
          final int? value = int.tryParse(entry.value.toString());
          if (entry.key is String && value != null && value >= 0) {
            _creditedSecondsByDay[entry.key! as String] = value;
          }
        }
      }
    } catch (error) {
      AppLogger.instance.warn('study_youtube_context: ledger read failed: $error');
    }
  }

  List<List<int>> _readIntervals(Object? raw) {
    if (raw is! List) return <List<int>>[];
    final List<List<int>> out = <List<int>>[];
    for (final Object? item in raw) {
      if (item is List && item.length >= 2 && item[0] is num && item[1] is num) {
        final int start = (item[0] as num).toInt();
        final int end = (item[1] as num).toInt();
        if (start > 0 && end > start) out.add(<int>[start, end]);
      }
    }
    return _merge(out);
  }

  List<List<int>> _merge(List<List<int>> intervals) {
    if (intervals.isEmpty) return <List<int>>[];
    final List<List<int>> sorted = intervals
        .map((List<int> x) => <int>[x[0], x[1]]).toList()
      ..sort((List<int> a, List<int> b) => a[0].compareTo(b[0]));
    final List<List<int>> out = <List<int>>[];
    for (final List<int> x in sorted) {
      if (out.isEmpty || x[0] > out.last[1]) {
        out.add(x);
      } else if (x[1] > out.last[1]) {
        out.last[1] = x[1];
      }
    }
    return out;
  }

  Future<void> _persist() async {
    try {
      final File? file = _ledgerFile();
      if (file == null) return;
      await file.parent.create(recursive: true);
      final File temp = File('${file.path}.tmp');
      await temp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(<String, Object?>{
          'schemaVersion': 1,
          'playbackIntervals': _playbackIntervals,
          'studyWindows': _studyWindows,
          'creditedSecondsByDay': _creditedSecondsByDay,
        }),
        flush: true,
      );
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    } catch (error) {
      AppLogger.instance.warn('study_youtube_context: ledger write failed: $error');
    }
  }

  /// Membership comes only from the enabled FF study-app targets.
  Future<void> observeApp({
    required bool isStudyApp,
    required DateTime observedAt,
  }) {
    return _runSerialized(() async {
    await _ensureLoaded();
    final int at = observedAt.millisecondsSinceEpoch;
    if (_lastWasStudyApp == true && !isStudyApp) {
      _pendingWindowStartMs = at;
    } else if (_lastWasStudyApp == false &&
        isStudyApp &&
        _pendingWindowStartMs != null) {
      final int start = _pendingWindowStartMs!;
      final int end = at < start + _maxWindowMs ? at : start + _maxWindowMs;
      if (end > start) {
        _studyWindows = _merge(<List<int>>[..._studyWindows, <int>[start, end]]);
        _trimOldData(at);
        await _recalculateCredits();
      }
      _pendingWindowStartMs = null;
    }
    _lastWasStudyApp = isStudyApp;
    });
  }

  /// Discard an unfinished app-switch bracket after a sampler gap or stop.
  void resetObservation() {
    _lastWasStudyApp = null;
    _pendingWindowStartMs = null;
  }

  /// Call only after the existing 3F lease-report endpoint accepts the report.
  Future<void> acceptPlaybackIntervals(List<List<int>> intervals) {
    return _runSerialized(() async {
    await _ensureLoaded();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int oldest = now - _retentionMs;
    final List<List<int>> valid = intervals
        .where((List<int> x) =>
            x.length >= 2 && x[0] >= oldest && x[1] > x[0] &&
            x[1] <= now + const Duration(minutes: 5).inMilliseconds)
        .map((List<int> x) => <int>[x[0], x[1]])
        .toList();
    if (valid.isEmpty) return;
    _playbackIntervals = _merge(<List<int>>[..._playbackIntervals, ...valid]);
    _trimOldData(now);
    await _recalculateCredits();
    });
  }

  void _trimOldData(int now) {
    final int oldest = now - _retentionMs;
    _playbackIntervals = _playbackIntervals.where((x) => x[1] > oldest).toList();
    _studyWindows = _studyWindows.where((x) => x[1] > oldest).toList();
  }

  Future<void> _recalculateCredits() async {
    final List<List<int>> intersections = <List<int>>[];
    for (final List<int> playback in _playbackIntervals) {
      for (final List<int> study in _studyWindows) {
        final int start = playback[0] > study[0] ? playback[0] : study[0];
        final int end = playback[1] < study[1] ? playback[1] : study[1];
        if (end > start) intersections.add(<int>[start, end]);
      }
    }
    final Map<String, int> millisecondsByDay = <String, int>{};
    for (final List<int> interval in _merge(intersections)) {
      int cursor = interval[0];
      while (cursor < interval[1]) {
        final DateTime local = DateTime.fromMillisecondsSinceEpoch(cursor, isUtc: true).toLocal();
        final DateTime day = DateTime(local.year, local.month, local.day);
        final int next = DateTime(day.year, day.month, day.day + 1).millisecondsSinceEpoch;
        final int end = interval[1] < next ? interval[1] : next;
        final String key =
            '${day.year.toString().padLeft(4, '0')}-'
            '${day.month.toString().padLeft(2, '0')}-'
            '${day.day.toString().padLeft(2, '0')}';
        millisecondsByDay.update(key, (int n) => n + end - cursor,
            ifAbsent: () => end - cursor);
        cursor = end;
      }
    }

    final int periodHours = await UsageBucketConfigService.instance.getPeriodHours();
    for (final MapEntry<String, int> entry in millisecondsByDay.entries) {
      final int target = entry.value ~/ 1000;
      final int previous = _creditedSecondsByDay[entry.key] ?? 0;
      final int delta = target - previous;
      if (delta <= 0) continue;
      final List<String> parts = entry.key.split('-');
      if (parts.length != 3) continue;
      final DateTime day = DateTime(int.parse(parts[0]), int.parse(parts[1]), int.parse(parts[2]));
      await LocalDatabase.instance.addUsageSeconds(
        usageSubject, delta, DateTime(day.year, day.month, day.day, 12),
        periodHours: periodHours, background: false,
      );
      _creditedSecondsByDay[entry.key] = target;
    }
    await _persist();
  }
}
