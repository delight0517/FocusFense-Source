import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'module_update_guard.dart';

class AgentControlCommandException implements Exception {
  const AgentControlCommandException(this.code, this.message);
  final String code;
  final String message;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': false,
    'error': code,
    'message': message,
  };
}

/// Authenticated, loopback-only control surface for local CLI agents.
/// The bearer token is stored under the current user's LocalAppData directory.
class AgentControlApiServer {
  AgentControlApiServer._();
  static final AgentControlApiServer instance = AgentControlApiServer._();

  static const int port = 8791;
  HttpServer? _server;
  String? _token;
  Map<String, Object?> Function()? _readState;
  Future<Map<String, Object?>> Function(String, Map<String, Object?>)?
  _runCommand;

  Future<void> start({
    required Map<String, Object?> Function() readState,
    required Future<Map<String, Object?>> Function(
      String action,
      Map<String, Object?> arguments,
    )
    runCommand,
  }) async {
    if (_server != null) return;
    final String? localAppData = Platform.environment['LOCALAPPDATA'];
    if (!Platform.isWindows || localAppData == null || localAppData.isEmpty) {
      return;
    }
    final Directory directory = Directory('$localAppData/VintagePomodoro');
    await directory.create(recursive: true);
    final File tokenFile = File('${directory.path}/agent-control.token');
    String token;
    if (await tokenFile.exists()) {
      token = (await tokenFile.readAsString()).trim();
    } else {
      final Random random = Random.secure();
      token = List<int>.generate(
        32,
        (_) => random.nextInt(256),
      ).map((int byte) => byte.toRadixString(16).padLeft(2, '0')).join();
      await tokenFile.writeAsString(token, flush: true);
    }
    if (token.length < 64) {
      throw StateError('Agent control token file is invalid');
    }
    _token = token;
    _readState = readState;
    _runCommand = runCommand;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _server!.listen(
      _handle,
      onError: (Object error) {
        stderr.writeln('agent_control_api: $error');
      },
    );
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _token = null;
    _readState = null;
    _runCommand = null;
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      request.response.headers.contentType = ContentType.json;
      if (request.connectionInfo?.remoteAddress.address != '127.0.0.1') {
        _send(request, 403, <String, Object?>{
          'ok': false,
          'error': 'loopback_only',
        });
        return;
      }
      final String expected = 'Bearer ${_token ?? ''}';
      if (request.headers.value(HttpHeaders.authorizationHeader) != expected) {
        _send(request, 401, <String, Object?>{
          'ok': false,
          'error': 'unauthorized',
        });
        return;
      }
      if (request.method == 'GET' && request.uri.path == '/v1/state') {
        _send(request, 200, <String, Object?>{
          'ok': true,
          'state': _readState?.call() ?? <String, Object?>{},
        });
        return;
      }
      if (request.method == 'POST' && request.uri.path == '/v1/command') {
        final Object? decoded = jsonDecode(
          await utf8.decoder.bind(request).join(),
        );
        if (decoded is! Map) {
          _send(request, 400, <String, Object?>{
            'ok': false,
            'error': 'json_object_required',
          });
          return;
        }
        final String action = '${decoded['action'] ?? ''}';
        final Object? rawArguments = decoded['arguments'];
        if (rawArguments != null && rawArguments is! Map) {
          _send(request, 400, <String, Object?>{
            'ok': false,
            'error': 'arguments_must_be_object',
          });
          return;
        }
        final Map<String, Object?> arguments = rawArguments == null
            ? <String, Object?>{}
            : Map<String, Object?>.from(rawArguments as Map);
        // The update command must not acquire its own blocker. The updater
        // checks every other active lease before it requests process exit.
        final Map<String, Object?> result =
            action == 'update.apply' || action == 'force-quit'
            ? await _runCommand!(action, arguments)
            : await ModuleUpdateGuard.instance.runGuarded(
                'agent-control-command',
                () => _runCommand!(action, arguments),
              );
        _send(request, 200, <String, Object?>{'ok': true, ...result});
        return;
      }
      _send(request, 404, <String, Object?>{'ok': false, 'error': 'not_found'});
    } on AgentControlCommandException catch (error) {
      _send(request, 409, error.toJson());
    } on FormatException {
      _send(request, 400, <String, Object?>{
        'ok': false,
        'error': 'invalid_json',
      });
    } catch (error) {
      _send(request, 500, <String, Object?>{'ok': false, 'error': '$error'});
    }
  }

  void _send(HttpRequest request, int status, Map<String, Object?> payload) {
    request.response.statusCode = status;
    request.response.write(jsonEncode(payload));
    request.response.close();
  }
}
