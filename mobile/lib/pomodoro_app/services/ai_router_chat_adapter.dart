import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/duration_override_rule.dart';
import 'module_update_guard.dart';
import 'ai_router_chat_client.dart';
import 'ai_router_grant_store.dart';
import 'ai_chat_provider.dart';

class RouterAiChatAdapter implements AiChatAdapter {
  final AiRouterChatClient? _client;
  
  bool _isClosed = false;
  int _epoch = 0;
  List<Map<String, dynamic>> _availableAccounts = [];
  Map<String, String> _activeModels = {};
  String? _lastError;

  RouterAiChatAdapter({required AiRouterChatClient client}) : _client = client;

  RouterAiChatAdapter.unavailable() 
      : _client = null,
        _lastError = 'AI Router를 실행한 뒤 계정을 연결해 주세요.';

  static Future<RouterAiChatAdapter> fromLocalService({String? localAppData}) async {
    final path = localAppData ?? Platform.environment['LOCALAPPDATA'];
    if (path == null) return RouterAiChatAdapter.unavailable();

    try {
      final serviceFile = File('$path/AIAccountRouter/service.json');
      if (!await serviceFile.exists()) return RouterAiChatAdapter.unavailable();

      final json = jsonDecode(await serviceFile.readAsString());
      if (json['schemaVersion'] != 1 || json['apiVersion'] != 1 || json['service'] != 'ai-account-router') {
        return RouterAiChatAdapter.unavailable();
      }

      final uri = Uri.parse(json['endpoint']);
      final store = AiRouterGrantStore(
        directory: Directory('$path/VintagePomodoro/router-grants-v1'),
        endpoint: uri,
      );

      final client = AiRouterChatClient(
        endpoint: uri,
        readGrant: store.read,
        writeGrant: store.write,
      );

      return RouterAiChatAdapter(client: client);
    } catch (_) {
      return RouterAiChatAdapter.unavailable();
    }
  }

  @override
  List<String> get models => List.unmodifiable(_activeModels.values);

  @override
  bool get available => _client != null && !_isClosed && _activeModels.isNotEmpty;

  Uri? get endpoint => _client?.endpoint;

  List<Map<String, dynamic>> get accounts => List.unmodifiable(
        _availableAccounts.map((acc) => Map<String, dynamic>.unmodifiable(acc)),
      );

  String? get lastError => _lastError;

  String modelLabel(String model) {
    final entry = _activeModels.entries.firstWhere(
      (e) => e.value == model,
      orElse: () => MapEntry('', model),
    );
    final id = entry.key.replaceFirst('router:', '');
    final acc = _availableAccounts.firstWhere((a) => a['id'] == id, orElse: () => {});
    return acc['name'] ?? acc['provider'] ?? id;
  }

  @override
  Future<List<String>> refresh() async {
    if (_isClosed || _client == null) return [];
    
    final currentEpoch = ++_epoch;
    try {
      final accounts = await _client.getAvailableAccounts();
      if (_isClosed || currentEpoch != _epoch) return [];

      final Map<String, String> nextModels = {};
      
      for (final acc in accounts) {
        final id = acc['id'] as String;
        if (!RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(id)) continue;
        
        try {
          final grant = await _client.readGrant(id);
          if (grant != null && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(grant)) {
            nextModels['router:$id'] = 'router:$id';
          }
        } catch (_) {
          continue;
        }
      }
      
      if (_isClosed || currentEpoch != _epoch) return [];

      _availableAccounts = accounts;
      _activeModels = nextModels;
      _lastError = null;
      return models;
    } catch (e) {
      if (!_isClosed && currentEpoch == _epoch) {
        _lastError = "Refresh failed";
        _activeModels = {};
        _availableAccounts = [];
      }
      return [];
    }
  }

  @override
  Future<String> send({required String model, required List<Map<String, String>> messages}) async {
    if (_isClosed || _client == null || !_activeModels.containsValue(model)) throw Exception("Unavailable");

    final context = messages.length > 24 ? messages.sublist(messages.length - 24) : messages;

    return await ModuleUpdateGuard.instance.runGuarded('ai-router-request', () async {
      final accountId = model.replaceFirst('router:', '');
      final response = await _client.complete(accountId, context);
      return response['text'] as String;
    });
  }

  @override
  Future<Map<String, Object?>> draftWeeklySchedule({required String model, required String requestText}) async {
    const prompt = "Generate a weekly schedule in JSON format: {name, days: [Mon=0..Sun=6], startTime: HH:mm, endTime: HH:mm, focusMin: int, breakMin: int, autoStart: bool, needsClarification?: string}. Do not guess dates or times. If ambiguous, set needsClarification.";
    return _callDraft(model, requestText, prompt);
  }

  @override
  Future<Map<String, Object?>> draftScheduleEdit({required String model, required String requestText, required List<DurationOverrideRule> currentRules}) async {
    final rulesJson = currentRules.map((r) => {
      'id': r.id,
      'day': r.day,
      'startTime': '${(r.startMinute ~/ 60).toString().padLeft(2, '0')}:${(r.startMinute % 60).toString().padLeft(2, '0')}',
      'endTime': r.endMinute == 1440 ? '24:00' : '${(r.endMinute ~/ 60).toString().padLeft(2, '0')}:${(r.endMinute % 60).toString().padLeft(2, '0')}',
      'focusMin': r.focusMin,
      'breakMin': r.breakMin,
      'autoStart': r.autoStart,
    }).toList();
    
    final prompt = "Generate schedule updates in JSON: {updates: [{id, startTime, endTime, focusMin, breakMin, autoStart}], needsClarification?}. Use existing IDs only. Format times as HH:mm (1440 is 24:00). Current: ${jsonEncode(rulesJson)}";
    return _callDraft(model, requestText, prompt);
  }

  Future<Map<String, Object?>> _callDraft(String model, String request, String systemPrompt) async {
    if (_isClosed || _client == null) throw Exception("Unavailable");
    
    final response = await send(model: model, messages: [
      {'role': 'system', 'content': systemPrompt},
      {'role': 'user', 'content': request}
    ]);

    try {
      final trimmed = response.trim();
      final jsonStr = (trimmed.startsWith('```json') && trimmed.endsWith('```')) 
          ? trimmed.substring(7, trimmed.length - 3).trim() 
          : trimmed;
          
      return jsonDecode(jsonStr) as Map<String, Object?>;
    } catch (_) {
      throw Exception("Invalid JSON format");
    }
  }

  Future<Map<String, dynamic>> beginConnect(String id) async {
    if (_isClosed || _client == null || !_availableAccounts.any((a) => a['id'] == id)) throw Exception("Invalid account");
    return await _client.beginPair(id);
  }

  Future<bool> finishConnect(String id, String pairingId, String secret) async {
    if (_isClosed || _client == null || !_availableAccounts.any((a) => a['id'] == id)) return false;
    final success = await _client.finishPair(id, pairingId, secret);
    return _isClosed ? false : success;
  }

  Future<String?> connectAccountById(String id) async {
    if (_isClosed || _client == null) return null;
    await refresh();
    if (!_availableAccounts.any((a) => a['id'] == id)) return null;
    final pairing = await beginConnect(id);
    final pairingId = pairing['pairingId'];
    final pairingSecret = pairing['pairingSecret'];
    if (pairingId is! String || pairingSecret is! String) return null;
    final ok = await finishConnect(id, pairingId, pairingSecret);
    if (!ok) return null;
    await refresh();
    final modelKey = 'router:$id';
    return _activeModels.containsValue(modelKey) ? modelKey : null;
  }

  Future<Map<String, dynamic>> startChatGptOAuth({String accountName = ''}) async {
    final Uri base = endpoint ?? Uri.parse('http://127.0.0.1:18880');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.postUrl(
        base.resolve('/api/v1/providers/oauth/codex/start'),
      );
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(<String, Object?>{'accountName': accountName}));
      final HttpClientResponse resp = await req.close().timeout(const Duration(seconds: 10));
      final String body = await utf8.decoder.bind(resp).join();
      final Object? decoded = jsonDecode(body);
      if (resp.statusCode >= 400 || decoded is! Map) {
        throw Exception(decoded is Map ? (decoded['error'] ?? 'OAuth start failed') : 'HTTP ${resp.statusCode}');
      }
      return decoded.cast<String, dynamic>();
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> getChatGptOAuthStatus() async {
    final Uri base = endpoint ?? Uri.parse('http://127.0.0.1:18880');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.getUrl(
        base.resolve('/api/v1/providers/oauth/codex/status'),
      );
      final HttpClientResponse resp = await req.close().timeout(const Duration(seconds: 8));
      final String body = await utf8.decoder.bind(resp).join();
      final Object? decoded = jsonDecode(body);
      if (decoded is! Map) return <String, dynamic>{};
      final Object? status = decoded['status'];
      return status is Map ? status.cast<String, dynamic>() : decoded.cast<String, dynamic>();
    } finally {
      client.close(force: true);
    }
  }

  void close() {
    _isClosed = true;
    _epoch++;
    _activeModels = {};
    _availableAccounts = [];
    _client?.close();
  }
}
