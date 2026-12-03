import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class AiRouterException implements Exception {
  final String code;
  final int status;
  AiRouterException(this.code, this.status);
  @override
  String toString() => 'AiRouterException(code: $code, status: $status)';
}

class AiRouterChatClient {
  final Uri endpoint;
  final Future<String?> Function(String) readGrant;
  final Future<void> Function(String, String) writeGrant;
  final Duration timeout;
  final Set<HttpClient> _clients = {};
  bool _closed = false;

  AiRouterChatClient({
    required this.endpoint,
    required this.readGrant,
    required this.writeGrant,
    this.timeout = const Duration(minutes: 3),
  }) {
    if (endpoint.scheme != 'http' ||
        endpoint.host != '127.0.0.1' ||
        !endpoint.hasPort ||
        endpoint.port < 1 ||
        endpoint.port > 65535 ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.path.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        timeout <= Duration.zero) {
      throw AiRouterException('invalid_endpoint', 0);
    }
  }

  Future<List<Map<String, dynamic>>> getAvailableAccounts() async {
    if (_closed) throw AiRouterException('client_closed', 0);
    final response = await _send('GET', '/api/v1/providers/status');
    final data = _parseJson(response, 200);
    final accounts = data['accounts'] as List?;
    if (accounts == null) throw AiRouterException('invalid_response', 200);

    final list = accounts.whereType<Map<String, dynamic>>().where((a) {
      final provider = a['provider'] as String?;
      final enabled = a['enabled'];
      final availability = a['availability'] as String?;
      return provider != 'only-chat' && enabled != false && availability == 'ready';
    }).toList();

    list.sort((a, b) => (a['rank'] as int? ?? 0).compareTo(b['rank'] as int? ?? 0));
    return list;
  }

  Future<Map<String, dynamic>> beginPair(String accountId) async {
    if (_closed) throw AiRouterException('client_closed', 0);
    _validateAccountId(accountId);
    final response = await _send('POST', '/api/v1/apps/pair', body: {
      'appId': 'vintage-pomodoro',
      'appName': 'Vintage Pomodoro',
      'accountId': accountId,
      'capabilities': ['chat.complete']
    });
    final data = _parseJson(response, 200);
    final pId = data['pairingId'] as String?;
    final pSec = data['pairingSecret'] as String?;
    final state = data['state'] as String?;
    if (pId == null || !RegExp(r'^[0-9a-f-]{36}$').hasMatch(pId) ||
        pSec == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(pSec) ||
        (state != 'pending' && state != 'approved')) {
      throw AiRouterException('invalid_response', 200);
    }
    return data;
  }

  Future<bool> finishPair(String accountId, String pairingId, String pairingSecret) async {
    if (_closed) throw AiRouterException('client_closed', 0);
    _validateAccountId(accountId);
    final response = await _send('POST', '/api/v1/apps/pair/status', body: {
      'pairingId': pairingId,
      'pairingSecret': pairingSecret
    });
    final data = _parseJson(response, 200);
    final state = data['state'] as String?;
    if (state == 'pending') return false;
    if (state == 'approved') {
      if (_closed) throw AiRouterException('client_closed', 0);
      final token = data['token'] as String?;
      if (data['appId'] == 'vintage-pomodoro' &&
          data['accountId'] == accountId &&
          token != null && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
        await writeGrant(accountId, token);
        return true;
      }
      throw AiRouterException('invalid_response', 200);
    }
    throw AiRouterException('invalid_response', 200);
  }

  Future<Map<String, dynamic>> complete(String accountId, List<Map<String, String>> messages) async {
    if (_closed) throw AiRouterException('client_closed', 0);
    _validateAccountId(accountId);
    final token = await readGrant(accountId);
    if (_closed) throw AiRouterException('client_closed', 0);
    if (token == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) throw AiRouterException('invalid_grant', 0);
    
    for (final m in messages) {
      if (!['user', 'assistant', 'system'].contains(m['role']) || m['content'] == null) {
        throw AiRouterException('invalid_request', 0);
      }
    }

    final response = await _send('POST', '/api/v1/apps/complete', token: token, body: {
      'appId': 'vintage-pomodoro',
      'accountId': accountId,
      'request': {'messages': messages}
    });
    final data = _parseJson(response, 200);
    final text = data['text'] as String?;
    if (data['accountId'] != accountId || text == null || text.trim().isEmpty) {
      throw AiRouterException('invalid_response', 200);
    }
    return data;
  }

  Future<String> _send(String method, String path, {String? token, Map<String, dynamic>? body}) async {
    if (_closed) throw AiRouterException('client_closed', 0);

    final client = HttpClient();
    _clients.add(client);
    final stopwatch = Stopwatch()..start();

    Duration remaining() => timeout - stopwatch.elapsed;

    try {
      if (remaining() <= Duration.zero) throw TimeoutException('timeout');

      final req = await client.openUrl(method, endpoint.resolve(path))
          .timeout(remaining());
      
      req.followRedirects = false;
      if (token != null) req.headers.add(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }

      if (_closed) throw AiRouterException('client_closed', 0);

      final res = await req.close().timeout(remaining());
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw AiRouterException('http_error', res.statusCode);
      }

      Future<String> readBody() async {
        int bytes = 0;
        final buffer = BytesBuilder();
        try {
          await for (final chunk in res) {
            bytes += chunk.length;
            if (bytes > 1048576) {
              req.abort();
              throw AiRouterException('payload_too_large', res.statusCode);
            }
            buffer.add(chunk);
          }
          return utf8.decode(buffer.takeBytes());
        } on FormatException {
          throw AiRouterException('invalid_response', res.statusCode);
        }
      }

      return await readBody().timeout(remaining(), onTimeout: () {
        req.abort();
        client.close(force: true);
        throw TimeoutException('timeout');
      });
    } on TimeoutException {
      throw AiRouterException('timeout', 0);
    } on AiRouterException {
      rethrow;
    } catch (_) {
      throw AiRouterException('network_error', 0);
    } finally {
      client.close(force: true);
      _clients.remove(client);
    }
  }

  Map<String, dynamic> _parseJson(String source, int status) {
    try {
      final decoded = jsonDecode(source);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    throw AiRouterException('invalid_response', status);
  }

  void _validateAccountId(String id) {
    if (!RegExp(r'^[A-Za-z0-9._:-]{1,128}$').hasMatch(id)) throw AiRouterException('invalid_account_id', 0);
  }

  void close() {
    _closed = true;
    for (final client in _clients) client.close(force: true);
    _clients.clear();
  }
}
