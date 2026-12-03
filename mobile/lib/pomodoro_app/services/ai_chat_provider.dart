import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/duration_override_rule.dart';
import 'module_update_guard.dart';

/// Stable boundary consumed by the chat UI. Tests and future local/cloud
/// adapters can be substituted without coupling persistence to transport.
abstract interface class AiChatAdapter {
  List<String> get models;
  bool get available;
  Future<List<String>> refresh();
  Future<String> send({
    required String model,
    required List<Map<String, String>> messages,
  });
  Future<Map<String, Object?>> draftWeeklySchedule({
    required String model,
    required String requestText,
  });
  Future<Map<String, Object?>> draftScheduleEdit({
    required String model,
    required String requestText,
    required List<DurationOverrideRule> currentRules,
  });
}

/// The app currently ships one usable assistant adapter: a local Ollama
/// server. It never reports a cloud provider as connected by inference.
class AiChatProvider implements AiChatAdapter {
  AiChatProvider._();
  static final AiChatProvider instance = AiChatProvider._();

  static final Uri _baseUri = Uri.parse('http://127.0.0.1:11434');
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    ..idleTimeout = const Duration(seconds: 15);

  List<String> _models = const <String>[];
  String? _lastError;
  DateTime? _checkedAt;
  @override
  List<String> get models => List<String>.unmodifiable(_models);
  @override
  bool get available => _models.isNotEmpty;
  String? get lastError => _lastError;
  DateTime? get checkedAt => _checkedAt;

  @override
  Future<List<String>> refresh() async {
    return ModuleUpdateGuard.instance.runGuarded<List<String>>(
      'ai-provider-discovery',
      () async {
        try {
          final HttpClientRequest request = await _client
              .getUrl(_baseUri.resolve('/api/tags'))
              .timeout(const Duration(seconds: 4));
          request.headers.set(HttpHeaders.acceptHeader, 'application/json');
          final HttpClientResponse response = await request.close().timeout(
            const Duration(seconds: 5),
          );
          final String body = await utf8.decoder
              .bind(response)
              .join()
              .timeout(const Duration(seconds: 5));
          if (response.statusCode != HttpStatus.ok) {
            throw HttpException('Ollama returned HTTP ${response.statusCode}');
          }
          final Object? decoded = jsonDecode(body);
          if (decoded is! Map || decoded['models'] is! List) {
            throw const FormatException(
              'Ollama model list has an invalid shape',
            );
          }
          _models = (decoded['models'] as List)
              .whereType<Map>()
              .map((Map item) => '${item['name'] ?? ''}'.trim())
              .where((String name) => name.isNotEmpty)
              .toList(growable: false);
          _lastError = null;
        } catch (error) {
          _models = const <String>[];
          _lastError = error is SocketException || error is TimeoutException
              ? 'Local Ollama is unavailable.'
              : 'Could not read local Ollama models.';
        }
        _checkedAt = DateTime.now();
        return models;
      },
    );
  }

  @override
  Future<String> send({
    required String model,
    required List<Map<String, String>> messages,
  }) {
    if (!available || !_models.contains(model)) {
      throw StateError('The selected local model is not currently available.');
    }
    return ModuleUpdateGuard.instance.runGuarded<
      String
    >('ai-provider-request', () async {
      final HttpClientRequest request = await _client
          .postUrl(_baseUri.resolve('/api/chat'))
          .timeout(const Duration(seconds: 5));
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'model': model,
            'stream': false,
            'messages': <Map<String, String>>[
              <String, String>{
                'role': 'system',
                'content':
                    'You are the local Vintage Pomodoro assistant. Help the user plan focus and break routines. Never claim that a schedule has been saved or started. The user must approve any timer or schedule change in the app.',
              },
              ...messages.takeLast(24),
            ],
            'options': <String, Object>{'temperature': 0.3},
          }),
        ),
      );
      final HttpClientResponse response = await request.close().timeout(
        const Duration(minutes: 3),
      );
      final String body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Local Ollama request failed (HTTP ${response.statusCode}).',
        );
      }
      final Object? decoded = jsonDecode(body);
      final Object? message = decoded is Map ? decoded['message'] : null;
      final String content = message is Map
          ? '${message['content'] ?? ''}'.trim()
          : '';
      if (content.isEmpty) {
        throw const FormatException('The local model returned an empty reply.');
      }
      return content;
    });
  }

  @override
  Future<Map<String, Object?>> draftWeeklySchedule({
    required String model,
    required String requestText,
  }) async {
    if (!available || !_models.contains(model)) {
      throw StateError('The selected local model is not currently available.');
    }
    return ModuleUpdateGuard.instance.runGuarded<
      Map<String, Object?>
    >('ai-schedule-draft', () async {
      final HttpClientRequest request = await _client
          .postUrl(_baseUri.resolve('/api/chat'))
          .timeout(const Duration(seconds: 5));
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'model': model,
            'stream': false,
            'format': 'json',
            'messages': <Map<String, String>>[
              <String, String>{
                'role': 'system',
                'content':
                    'Convert the request to a weekly Pomodoro schedule draft. Return only JSON with keys name (string), days (array of integers where Monday=0 and Sunday=6), startTime and endTime (24-hour HH:mm local time), focusMin (integer), breakMin (integer), autoStart (boolean). Do not invent omitted weekdays or time boundaries; if essential details are missing, return {"needsClarification":"..."}. Do not save or start anything.',
              },
              <String, String>{'role': 'user', 'content': requestText},
            ],
            'options': <String, Object>{'temperature': 0.1},
          }),
        ),
      );
      final HttpClientResponse response = await request.close().timeout(
        const Duration(minutes: 3),
      );
      final String body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Local Ollama request failed (HTTP ${response.statusCode}).',
        );
      }
      final Object? decoded = jsonDecode(body);
      final Object? message = decoded is Map ? decoded['message'] : null;
      final String content = message is Map
          ? '${message['content'] ?? ''}'
          : '';
      final Object? draft = jsonDecode(content);
      if (draft is! Map) {
        throw const FormatException('Schedule draft was not JSON.');
      }
      return draft.map((Object? key, Object? value) => MapEntry('$key', value));
    });
  }

  @override
  Future<Map<String, Object?>> draftScheduleEdit({
    required String model,
    required String requestText,
    required List<DurationOverrideRule> currentRules,
  }) async {
    if (!available || !_models.contains(model)) {
      throw StateError(
        'The selected local AI model is not currently available.',
      );
    }
    return ModuleUpdateGuard.instance.runGuarded<
      Map<String, Object?>
    >('ai-schedule-edit-draft', () async {
      final List<Map<String, Object?>> context = currentRules
          .map(
            (DurationOverrideRule rule) => <String, Object?>{
              'id': rule.id,
              'day': rule.day,
              'startTime': _formatMinute(rule.startMinute),
              'endTime': _formatMinute(rule.endMinute),
              'focusMin': rule.focusMin,
              'breakMin': rule.breakMin,
              'autoStart': rule.autoStart,
            },
          )
          .toList(growable: false);
      final HttpClientRequest request = await _client
          .postUrl(_baseUri.resolve('/api/chat'))
          .timeout(const Duration(seconds: 5));
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'model': model,
            'stream': false,
            'format': 'json',
            'messages': <Map<String, String>>[
              <String, String>{
                'role': 'system',
                'content':
                    'Prepare an edit draft for existing weekly Pomodoro rules. Current rules are supplied as JSON; day is Monday=0 through Sunday=6, null means every day. Return only JSON: {"updates":[{"id":"existing id","startTime":"HH:mm","endTime":"HH:mm","focusMin":integer,"breakMin":integer,"autoStart":boolean}],"needsClarification":"optional string"}. Include only rules the user explicitly wants changed, but include all resulting fields for each changed rule. Never invent IDs, days, or changes. If multiple rules could match the request and the intended rule/day is unclear, return an empty updates array and needsClarification. End of day may be 24:00. Do not save anything.',
              },
              <String, String>{
                'role': 'user',
                'content': jsonEncode(<String, Object?>{
                  'request': requestText,
                  'currentRules': context,
                }),
              },
            ],
            'options': <String, Object>{'temperature': 0.1},
          }),
        ),
      );
      final HttpClientResponse response = await request.close().timeout(
        const Duration(minutes: 3),
      );
      final String body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Local Ollama request failed (HTTP ${response.statusCode}).',
        );
      }
      final Object? decoded = jsonDecode(body);
      final Object? message = decoded is Map ? decoded['message'] : null;
      final String content = message is Map
          ? '${message['content'] ?? ''}'
          : '';
      final Object? draft = jsonDecode(content);
      if (draft is! Map) {
        throw const FormatException('Schedule edit draft was not JSON.');
      }
      return draft.map((Object? key, Object? value) => MapEntry('$key', value));
    });
  }

  String _formatMinute(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
}

extension _TakeLast<T> on List<T> {
  List<T> takeLast(int count) =>
      length <= count ? this : sublist(length - count);
}
