import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_account_router_client.dart';
import 'ai_router_schedule_interpreter.dart';
import 'chatgpt_sign_in_service.dart';
import 'ff_agent_context_reader.dart';

/// AI integration for FocusFence schedule interpretation and AI Account Router.
///
/// Prefers the local AI Account Router (bundled or installed in
/// `%LOCALAPPDATA%\Programs\AIAccountRouter`), and falls back to official
/// OpenAI OAuth or a user-supplied OpenAI API key.
final class ChatGptPlanService {
  ChatGptPlanService._();
  static final ChatGptPlanService instance = ChatGptPlanService._();

  final AiAccountRouterClient _router = AiAccountRouterClient(
    preferences: _ScheduleRouterPreferences(),
    readServiceLocator: _readRouterLocator,
    startRouter: startLocalRouter,
    timeout: const Duration(seconds: 60),
  );

  /// Resolves the installed or bundled AI Account Router directory, if present.
  static Future<String?> findInstalledRouterRoot() async {
    if (!Platform.isWindows) return null;
    final String exeDir = File(Platform.resolvedExecutable).parent.path;
    final String? local = Platform.environment['LOCALAPPDATA'];
    final List<String> candidates = <String>[
      '$exeDir\\AIAccountRouter',
      if (local != null && local.isNotEmpty) '$local\\Programs\\AIAccountRouter',
    ];
    for (final String dir in candidates) {
      if (await File('$dir\\bin\\server.js').exists()) {
        return dir;
      }
    }
    return null;
  }

  /// Starts the local AI Account Router service cleanly using its private node runtime.
  static Future<void> startLocalRouter() async {
    if (!Platform.isWindows) return;
    final String? workDir = await findInstalledRouterRoot();
    if (workDir == null) return;
    final String serverJs = '$workDir\\bin\\server.js';
    final String privateNode = '$workDir\\runtime\\node.exe';
    final String executable = await File(privateNode).exists()
        ? privateNode
        : 'node';
    await Process.start(
      executable,
      <String>[serverJs],
      workingDirectory: workDir,
      mode: ProcessStartMode.detached,
      runInShell: false,
    );
    await Future<void>.delayed(const Duration(milliseconds: 1200));
  }

  static Future<Map<String, Object?>?> _readRouterLocator() async {
    final String? local = Platform.environment['LOCALAPPDATA'];
    if (local == null || local.isEmpty) return null;
    final File file = File('$local/AIAccountRouter/service.json');
    if (!await file.exists() || await file.length() > 65536) return null;
    final dynamic value = jsonDecode(await file.readAsString());
    return value is Map ? Map<String, Object?>.from(value) : null;
  }

  static const String _apiKeyStorageKey = 'focus_fense_openai_api_key_v1';
  static const String _legacyOAuthStorageKey =
      'focus_fense_chatgpt_plan_profile_v1';
  static const String _baseUrl = 'https://api.openai.com/v1';
  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  AiRouterConnection get currentRouterConnection => _router.connection;
  Uri? get currentRouterEndpoint => _router.endpoint;

  static String _requestFailure(int statusCode, String body) {
    String? code;
    String? type;
    String? message;
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map) {
        final Object? error = decoded['error'];
        if (error is Map) {
          code = error['code']?.toString();
          type = error['type']?.toString();
          message = error['message']?.toString();
        }
      }
    } catch (_) {
      // Use the status-based message below for non-JSON gateway responses.
    }

    final String cleanedDetail = (message ?? '')
        .trim()
        .replaceAll(
          RegExp(r'Bearer\s+\S+', caseSensitive: false),
          'Bearer [숨김]',
        )
        .replaceAll(
          RegExp(r'sk-[a-z0-9_-]{8,}', caseSensitive: false),
          '[키 숨김]',
        )
        .replaceAll(RegExp(r'\s+'), ' ');
    final String? detail = cleanedDetail.isEmpty
        ? null
        : cleanedDetail.length > 280
        ? '${cleanedDetail.substring(0, 280)}…'
        : cleanedDetail;
    final String? reason = (code ?? '').trim().isNotEmpty
        ? code!.trim()
        : (type ?? '').trim().isNotEmpty
        ? type!.trim()
        : null;
    if (statusCode == 429) {
      if (reason != null) {
        return 'OpenAI 사용 한도 응답 (429, $reason)${detail == null ? '' : ': $detail'}';
      }
      return 'OpenAI 요청 한도에 도달했습니다 (429).';
    }
    if (statusCode == 401 || statusCode == 403) {
      return 'OpenAI 인증 또는 권한 응답 ($statusCode)${reason == null ? '' : ' · $reason'}${detail == null ? '' : ': $detail'}';
    }
    if (detail != null || reason != null) {
      final String label = reason == null ? '' : ' · $reason';
      final String text = detail ?? '요청을 처리하지 못했습니다.';
      return 'OpenAI 요청 오류 ($statusCode$label): $text';
    }
    return 'OpenAI 요청 실패 ($statusCode).';
  }

  Future<bool> get hasConnection async {
    final AiRouterConnection connection = await _router.connect();
    if (connection == AiRouterConnection.connected) return true;
    return await ChatGptSignInService.instance.isConnected || await hasApiKey;
  }

  Future<AiRouterConnection> connectRouter() =>
      _router.connect(userInitiated: true);
  Future<void> disconnectRouter() => _router.disconnect();

  Future<bool> get hasApiKey async {
    final String? key = await _secure.read(key: _apiKeyStorageKey);
    return key != null && key.trim().isNotEmpty;
  }

  Future<void> setApiKey(String value) async {
    final String key = value.trim();
    if (key.isEmpty) throw ArgumentError('OpenAI API 키를 입력해주세요.');
    final http.Response response = await http.get(
      Uri.parse('$_baseUrl/models'),
      headers: <String, String>{'Authorization': 'Bearer $key'},
    );
    if (response.statusCode != 200) {
      throw StateError(
        response.statusCode == 401
            ? 'API 키가 유효하지 않습니다. 키를 확인해주세요.'
            : 'OpenAI API 키 확인 실패 (${response.statusCode}).',
      );
    }
    await _secure.write(key: _apiKeyStorageKey, value: key);
  }

  Future<void> signOut() async {
    await _secure.delete(key: _apiKeyStorageKey);
    await _secure.delete(key: _legacyOAuthStorageKey);
  }

  Future<MiniOnlyChatAgentResult> runScheduleAgent({
    required String message,
    required String recentConversation,
    required String currentSchedule,
    void Function(String stepSentence)? onProgress,
    FfAgentContextReader? contextReader,
  }) async {
    final AiRouterScheduleInterpreter agent = AiRouterScheduleInterpreter(
      _router,
      contextReader: contextReader,
    );
    AiRouterConnection connection = await _router.connect();
    if (connection != AiRouterConnection.connected) {
      connection = await _router.connect(userInitiated: true);
    }
    if (connection == AiRouterConnection.connected) {
      return agent.runAgent(
        message: message,
        recentConversation: recentConversation,
        currentSchedule: currentSchedule,
        onProgress: onProgress,
      );
    }
    if (connection == AiRouterConnection.disconnected) {
      throw StateError('AIRouter 연결이 해제되어 있습니다. 다시 연결해주세요.');
    }
    final String? planToken = await ChatGptSignInService.instance.accessToken();
    final String? apiKey =
        planToken ?? await _secure.read(key: _apiKeyStorageKey);
    if (apiKey == null || apiKey.trim().isEmpty) {
      throw StateError('AI Account Router 또는 ChatGPT / API 키를 연결해 주세요.');
    }
    return agent.runAgent(
      message: message,
      recentConversation: recentConversation,
      currentSchedule: currentSchedule,
      onProgress: onProgress,
      sendOverride: (List<Map<String, String>> messages) =>
          _sendOpenAiResponses(apiKey: apiKey, planToken: planToken, messages: messages),
    );
  }

  Future<String> normalizeScheduleRequest({
    required String message,
    required String recentConversation,
    required String currentSchedule,
  }) async {
    final MiniOnlyChatAgentResult res = await runScheduleAgent(
      message: message,
      recentConversation: recentConversation,
      currentSchedule: currentSchedule,
    );
    if (res.commandText != null && res.commandText!.isNotEmpty) {
      return '[REPLY:ko] ${res.replyText}\n[COMMAND] ${res.commandText}';
    }
    return '[REPLY:ko] ${res.replyText}';
  }

  Future<String> _sendOpenAiResponses({
    required String apiKey,
    required String? planToken,
    required List<Map<String, String>> messages,
  }) async {
    final http.Response catalog = await http.get(
      Uri.parse('$_baseUrl/models'),
      headers: <String, String>{'Authorization': 'Bearer $apiKey'},
    );
    if (catalog.statusCode != 200) {
      throw StateError(_requestFailure(catalog.statusCode, catalog.body));
    }
    final dynamic catalogJson = jsonDecode(catalog.body);
    final List<dynamic> data = catalogJson is Map
        ? (catalogJson['models'] ?? catalogJson['data']) as List<dynamic>? ??
              const <dynamic>[]
        : const <dynamic>[];
    final Set<String> available = data
        .whereType<Map>()
        .where((item) => planToken == null || item['visibility'] == 'list')
        .map((item) => item['slug'] ?? item['id'])
        .whereType<String>()
        .toSet();
    final String? model =
        <String>[
          'gpt-6-luna',
          'gpt-6.1-sol',
          'gpt-4.1-mini',
          'gpt-4o-mini',
          ...available,
        ].cast<String?>().firstWhere(
          (String? candidate) => available.contains(candidate),
          orElse: () => null,
        );
    if (model == null) {
      throw StateError('사용 가능한 스케줄 해석 모델을 찾지 못했습니다.');
    }

    final String instructions = messages
        .where((Map<String, String> m) => m['role'] == 'system')
        .map((Map<String, String> m) => m['content'] ?? '')
        .join('\n\n');
    final List<Map<String, String>> turns = messages
        .where((Map<String, String> m) => m['role'] != 'system')
        .toList();

    final http.Request request = http.Request(
      'POST',
      Uri.parse('$_baseUrl/responses'),
    );
    request.headers.addAll(<String, String>{
      'Authorization': 'Bearer $apiKey',
      'Content-Type': 'application/json',
    });
    request.body = jsonEncode(<String, Object>{
      'model': model,
      'store': false,
      'stream': true,
      if (instructions.isNotEmpty) 'instructions': instructions,
      'input': turns
          .map(
            (Map<String, String> m) =>
                '[${m['role'] == 'assistant' ? 'Assistant' : 'User'}]\n${m['content'] ?? ''}',
          )
          .join('\n\n'),
    });
    final client = http.Client();
    final buffer = StringBuffer();
    bool completed = false;
    try {
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw StateError(
          _requestFailure(
            response.statusCode,
            await response.stream.bytesToString(),
          ),
        );
      }
      await for (final line
          in response.stream
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 90))) {
        if (!line.startsWith('data:')) continue;
        final value = line.substring(5).trim();
        if (value == '[DONE]') continue;
        final event = jsonDecode(value) as Map;
        if (event['type'] == 'response.output_text.delta') {
          buffer.write(event['delta'] ?? '');
        }
        if (event['type'] == 'response.completed') completed = true;
        if (<String>[
          'response.failed',
          'response.incomplete',
          'error',
        ].contains(event['type'])) {
          throw StateError('AI 응답이 완료되지 않았습니다. 연결 또는 사용 한도를 확인해주세요.');
        }
      }
      if (!completed) throw StateError('AI 응답 연결이 중단되었습니다. 다시 시도해주세요.');
    } finally {
      client.close();
    }
    return buffer.toString().trim();
  }
}

/// Only non-secret consumer connection state; provider accounts remain Router's.
final class _ScheduleRouterPreferences implements AiRouterPreferences {
  static const _key = 'ff_schedule_airouter_connection_v1';

  @override
  Future<Map<String, Object?>> read() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return {};
    final value = jsonDecode(raw);
    if (value is! Map) {
      throw const FormatException('Invalid AIRouter preferences');
    }
    return Map<String, Object?>.from(value);
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_key, jsonEncode(value))) {
      throw StateError('AIRouter 연결 상태를 저장하지 못했습니다.');
    }
  }
}
