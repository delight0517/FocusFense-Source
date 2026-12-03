import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Consumer-local, non-secret state. Implement with FF's existing preferences.
abstract interface class AiRouterPreferences {
  Future<Map<String, Object?>> read();
  Future<void> write(Map<String, Object?> value);
}

final class AiRouterFailure implements Exception {
  const AiRouterFailure(this.code, [this.httpStatus]);
  final String code;
  final int? httpStatus;
  @override
  String toString() =>
      'AiRouterFailure($code${httpStatus == null ? '' : ', $httpStatus'})';
}

enum AiRouterConnection { unavailable, disconnected, connected }

final class AiRouterReply {
  const AiRouterReply({required this.text, this.model, this.routedProfile});
  final String text;
  final String? model;
  final String? routedProfile;
}

/// AIRouter v1 loopback transport; discovery is not OS process authentication.
/// No provider credentials, login, or inference are accessed during discovery.
final class AiAccountRouterClient {
  AiAccountRouterClient({
    required this.preferences,
    this.readServiceLocator,
    this.startRouter,
    Uri? defaultEndpoint,
    this.timeout = const Duration(seconds: 45),
    this.discoveryTimeout = const Duration(seconds: 2),
  }) : defaultEndpoint = defaultEndpoint ?? Uri.parse('http://127.0.0.1:18880');

  final AiRouterPreferences preferences;
  final Future<Map<String, Object?>?> Function()? readServiceLocator;

  /// Native adapter may start only the verified registered Router, never login.
  final Future<void> Function()? startRouter;
  final Uri defaultEndpoint;
  final Duration timeout;
  final Duration discoveryTimeout;
  AiRouterConnection connection = AiRouterConnection.unavailable;
  Uri? _endpoint;
  int _generation = 0;
  bool _explicitDisconnect = false;
  final Set<HttpClient> _activeClients = {};

  Uri? get endpoint => _endpoint;

  static Uri _root(Uri value) {
    if (value.scheme != 'http' ||
        value.host != '127.0.0.1' ||
        value.userInfo.isNotEmpty ||
        value.hasQuery ||
        value.hasFragment ||
        value.port < 1 ||
        value.port > 65535 ||
        !const ['', '/', '/v1', '/v1/'].contains(value.path)) {
      throw const AiRouterFailure('invalid_loopback_endpoint');
    }
    return Uri(scheme: 'http', host: '127.0.0.1', port: value.port);
  }

  Future<AiRouterConnection> connect({bool userInitiated = false}) =>
      _connect(userInitiated: userInitiated, startIfMissing: true);

  Future<AiRouterConnection> _connect({
    required bool userInitiated,
    required bool startIfMissing,
  }) async {
    final generation = ++_generation;
    final state = await preferences.read();
    if (generation != _generation) return connection;
    if (!userInitiated &&
        (_explicitDisconnect || state['disconnected'] == true)) {
      connection = AiRouterConnection.disconnected;
      return connection;
    }
    final candidates = <Uri>[];
    void add(Object? candidate) {
      if (candidate is! String) return;
      try {
        final value = _root(Uri.parse(candidate));
        if (!candidates.contains(value)) candidates.add(value);
      } on FormatException {
        // Ignore stale/invalid non-secret discovery records.
      } on AiRouterFailure {
        // A malformed record never authorizes an external network request.
      }
    }

    add(state['endpoint']);
    try {
      final locator = await readServiceLocator?.call().timeout(
        discoveryTimeout,
      );
      if (locator?['service'] == 'ai-account-router' &&
          locator?['apiVersion'] == 1) {
        add(locator?['endpoint']);
      }
    } catch (_) {
      // Missing or unreadable locator is not a reason to open a login flow.
    }
    add(defaultEndpoint.toString());
    for (final root in candidates) {
      if (generation != _generation) return connection;
      try {
        final discovery = await _json(
          root.resolve('/api/v1/discovery'),
          duration: discoveryTimeout,
        );
        if (generation != _generation) return connection;
        if (discovery['service'] != 'ai-account-router' ||
            discovery['apiVersion'] != 1 ||
            discovery['endpoint'] is! String ||
            discovery['capabilities'] is! List ||
            !(discovery['capabilities'] as List).contains('chat.completions') ||
            !(discovery['capabilities'] as List).contains('priority.routing')) {
          continue;
        }
        final advertised = Uri.parse(discovery['endpoint'] as String);
        if (_root(advertised) != root || advertised.path != '/v1') continue;
        // A future authenticated protocol must get its own supported adapter.
        final auth = discovery['auth'];
        if (auth is! Map || auth['mode'] != 'same-user-loopback') continue;
        _endpoint = advertised;
        _explicitDisconnect = false;
        await preferences.write({
          'endpoint': advertised.toString(),
          'disconnected': false,
        });
        if (generation != _generation) {
          await _persistDisconnectIfRequested();
          return connection;
        }
        connection = AiRouterConnection.connected;
        return connection;
      } on AiRouterFailure {
        // Discovery only may try another recorded local port. No chat retry.
      } on FormatException {
        // Invalid discovery cannot become a saved connection.
      }
    }
    if (generation == _generation) {
      _endpoint = null;
      connection = AiRouterConnection.unavailable;
      if (startIfMissing && startRouter != null) {
        try {
          await startRouter!().timeout(const Duration(seconds: 10));
        } catch (_) {
          return connection;
        }
        if (generation != _generation) return connection;
        return _connect(userInitiated: userInitiated, startIfMissing: false);
      }
    }
    return connection;
  }

  Future<void> disconnect() async {
    ++_generation;
    _explicitDisconnect = true;
    for (final client in _activeClients.toList()) {
      client.close(force: true);
    }
    _endpoint = null;
    connection = AiRouterConnection.disconnected;
    await _persistDisconnectIfRequested();
  }

  Future<void> _persistDisconnectIfRequested() async {
    if (_explicitDisconnect) await preferences.write({'disconnected': true});
  }

  Future<AiRouterReply> send(
    List<Map<String, String>> messages, {
    String? profileId,
  }) async {
    if (messages.isEmpty ||
        messages.length > 40 ||
        messages.any(
          (m) =>
              !const ['system', 'user', 'assistant'].contains(m['role']) ||
              m['content'] == null,
        )) {
      throw const AiRouterFailure('invalid_messages');
    }
    if (profileId != null &&
        !RegExp(r'^[a-zA-Z0-9._:-]{1,128}$').hasMatch(profileId)) {
      throw const AiRouterFailure('invalid_profile');
    }
    final payload = <String, Object>{
      'model': 'router/priority',
      'stream': false,
      'messages': messages
          .map((m) => {'role': m['role']!, 'content': m['content']!})
          .toList(),
      if (profileId != null) 'profile_id': profileId,
    };
    if (utf8.encode(jsonEncode(payload)).length > 60000) {
      throw const AiRouterFailure('conversation_too_large');
    }
    // Recheck service identity, including when a stale locator survived restart.
    if (await connect() != AiRouterConnection.connected || _endpoint == null) {
      throw AiRouterFailure(
        connection == AiRouterConnection.disconnected
            ? 'disconnected'
            : 'router_unavailable',
      );
    }
    final generation = _generation;
    final Map<String, dynamic> body;
    try {
      body = await _json(
        _endpoint!.resolve('/v1/chat/completions'),
        payload: payload,
        duration: timeout,
      );
    } on AiRouterFailure {
      if (generation != _generation) {
        throw const AiRouterFailure('connection_changed');
      }
      rethrow;
    }
    if (generation != _generation) {
      throw const AiRouterFailure('connection_changed');
    }
    final choices = body['choices'];
    final first = choices is List && choices.isNotEmpty ? choices.first : null;
    final message = first is Map ? first['message'] : null;
    final text = message is Map ? message['content'] : null;
    if (text is! String || text.trim().isEmpty) {
      throw const AiRouterFailure('invalid_chat_response');
    }
    if ((body['model'] != null && body['model'] is! String) ||
        (body['routed_profile'] != null && body['routed_profile'] is! String)) {
      throw const AiRouterFailure('invalid_chat_response');
    }
    return AiRouterReply(
      text: text,
      model: body['model'] as String?,
      routedProfile: body['routed_profile'] as String?,
    );
  }

  Future<Map<String, dynamic>> _json(
    Uri uri, {
    Map<String, Object>? payload,
    required Duration duration,
  }) async {
    final root = _root(Uri(scheme: uri.scheme, host: uri.host, port: uri.port));
    if (root.host != uri.host) {
      throw const AiRouterFailure('invalid_loopback_endpoint');
    }
    final client = HttpClient()..connectionTimeout = duration;
    _activeClients.add(client);
    try {
      return await (() async {
        final request = await client.openUrl(
          payload == null ? 'GET' : 'POST',
          uri,
        );
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        if (payload != null) {
          request.headers.contentType = ContentType.json;
          request.add(utf8.encode(jsonEncode(payload)));
        }
        final response = await request.close();
        if (response.statusCode != 200) {
          throw AiRouterFailure('router_request_failed', response.statusCode);
        }
        final bytes = <int>[];
        await for (final chunk in response) {
          if (bytes.length + chunk.length > 1024 * 1024) {
            throw const AiRouterFailure('response_too_large');
          }
          bytes.addAll(chunk);
        }
        final data = jsonDecode(utf8.decode(bytes));
        if (data is! Map<String, dynamic>) {
          throw const AiRouterFailure('invalid_router_response');
        }
        return data;
      })().timeout(duration);
    } on AiRouterFailure {
      rethrow;
    } on TimeoutException {
      throw const AiRouterFailure('timeout');
    } on FormatException {
      throw const AiRouterFailure('invalid_router_response');
    } on SocketException {
      throw const AiRouterFailure('router_unavailable');
    } on HttpException {
      throw const AiRouterFailure('router_unavailable');
    } finally {
      _activeClients.remove(client);
      client.close(force: true);
    }
  }
}
