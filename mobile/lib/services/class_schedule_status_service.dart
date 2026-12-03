import 'dart:async';
import 'dart:convert';
import 'dart:io';

class ClassScheduleInterval {
  const ClassScheduleInterval({
    required this.startAtMs,
    required this.endAtMs,
  });

  final int startAtMs;
  final int endAtMs;

  DateTime get start => DateTime.fromMillisecondsSinceEpoch(startAtMs);
  DateTime get end => DateTime.fromMillisecondsSinceEpoch(endAtMs);

  Map<String, Object> toJson() => <String, Object>{
    'startAtMs': startAtMs,
    'endAtMs': endAtMs,
  };
}

class ClassScheduleSnapshot {
  const ClassScheduleSnapshot({
    required this.enabled,
    required this.minutesBefore,
    required this.updatedAt,
    required this.activeNow,
    required this.intervals,
  });

  final bool enabled;
  final int minutesBefore;
  final DateTime? updatedAt;
  final bool activeNow;
  final List<ClassScheduleInterval> intervals;

  factory ClassScheduleSnapshot.fromJson(Map<String, Object?> root) {
    final Object? raw = root['classLockPreparation'];
    if (raw is! Map) {
      throw const FormatException('수업 일정 응답에 시간표가 없습니다.');
    }
    final Map<Object?, Object?> preparation = raw;
    final Object? rawIntervals = preparation['classes'];
    if (rawIntervals is! List || rawIntervals.length > 1000) {
      throw const FormatException('수업 일정 형식이 올바르지 않습니다.');
    }

    final List<ClassScheduleInterval> intervals = <ClassScheduleInterval>[];
    for (final Object? entry in rawIntervals) {
      if (entry is! Map ||
          entry['startAtMs'] is! int ||
          entry['endAtMs'] is! int) {
        throw const FormatException('시간표에 잘못된 시간 구간이 있습니다.');
      }
      final int start = entry['startAtMs'] as int;
      final int end = entry['endAtMs'] as int;
      if (end <= start) {
        throw const FormatException('종료 시각은 시작 시각보다 늦어야 합니다.');
      }
      intervals.add(ClassScheduleInterval(startAtMs: start, endAtMs: end));
    }
    intervals.sort(
      (ClassScheduleInterval a, ClassScheduleInterval b) =>
          a.startAtMs.compareTo(b.startAtMs),
    );

    final Object? updated = preparation['scheduleUpdatedAt'];
    final Object? minutes = preparation['minutesBefore'];
    return ClassScheduleSnapshot(
      enabled: preparation['enabled'] != false,
      minutesBefore: minutes is int ? minutes.clamp(0, 180).toInt() : 0,
      updatedAt: updated is int && updated > 0
          ? DateTime.fromMillisecondsSinceEpoch(updated)
          : null,
      activeNow: root['suspendedNow'] == true,
      intervals: List<ClassScheduleInterval>.unmodifiable(intervals),
    );
  }
}

/// Reads and edits the timetable exposed by the already-running Pomodoro app.
/// It never starts that app; the loopback API remains the single schedule source.
class ClassScheduleStatusService {
  ClassScheduleStatusService._();

  static final ClassScheduleStatusService instance =
      ClassScheduleStatusService._();

  static final Uri _endpoint =
      Uri.parse('http://127.0.0.1:8790/class-schedule');
  static const Duration _timeout = Duration(seconds: 3);

  Future<ClassScheduleSnapshot> read() async {
    final Map<String, Object?> response = await _request('GET');
    return ClassScheduleSnapshot.fromJson(response);
  }

  Future<ClassScheduleSnapshot> replaceIntervals(
    List<ClassScheduleInterval> intervals,
  ) async {
    if (intervals.length > 1000) {
      throw const FormatException('수업 일정은 1,000개까지 저장할 수 있습니다.');
    }
    for (final ClassScheduleInterval interval in intervals) {
      if (interval.endAtMs <= interval.startAtMs) {
        throw const FormatException('종료 시각은 시작 시각보다 늦어야 합니다.');
      }
    }
    final Map<String, Object?> response = await _request(
      'POST',
      body: <String, Object>{
        'classes': intervals
            .map((ClassScheduleInterval interval) => interval.toJson())
            .toList(growable: false),
      },
    );
    if (response['ok'] != true) {
      throw const HttpException('수업 일정 저장이 확인되지 않았습니다.');
    }
    return read();
  }

  Future<Map<String, Object?>> _request(
    String method, {
    Map<String, Object>? body,
  }) async {
    final HttpClient client = HttpClient()..connectionTimeout = _timeout;
    try {
      final HttpClientRequest request = method == 'GET'
          ? await client.getUrl(_endpoint).timeout(_timeout)
          : await client.postUrl(_endpoint).timeout(_timeout);
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final HttpClientResponse response = await request.close().timeout(_timeout);
      final String text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          '수업 일정 서버가 ' + response.statusCode.toString() + ' 응답을 보냈습니다.',
          uri: _endpoint,
        );
      }
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) {
        throw const FormatException('수업 일정 응답을 읽을 수 없습니다.');
      }
      return Map<String, Object?>.from(decoded);
    } finally {
      client.close(force: true);
    }
  }
}
