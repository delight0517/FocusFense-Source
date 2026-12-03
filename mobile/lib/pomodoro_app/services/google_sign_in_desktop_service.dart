import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_logger.dart';

/// "Sign in with Google" for a Windows desktop app — brainwire's own
/// server (`GET /api/auth/google-client-id?platform=desktop`,
/// `POST /api/auth/google`) already implements the account side (Mac/iOS
/// already have their own native Google Sign-In; this gives Windows the
/// same "log into the SAME blue-cloud account with Google" capability, per
/// user request 2026-09-07).
///
/// There is no official Flutter `google_sign_in` support for Windows, so
/// this implements the standard OAuth 2.0 flow Google itself documents for
/// installed apps (RFC 8252 / "OAuth 2.0 for Native Apps"): open the
/// system browser to Google's consent screen, receive the authorization
/// code on a short-lived localhost loopback HTTP server, then exchange it
/// (with PKCE) for tokens at Google's token endpoint. The resulting
/// `id_token` is what brainwire's `/api/auth/google` verifies.
///
/// Needs a Google Cloud Console **Desktop app** type OAuth client
/// (different from the Web client `cloud.html`'s GIS button uses — a Web
/// client can't do a loopback redirect or hand out a secret meant to ship
/// in an app binary). brainwire serves that client_id/secret dynamically
/// (see the endpoint above) so nothing Google-specific is hardcoded here;
/// if the server reports `configured: false` (Desktop client not
/// registered in Google Cloud Console yet — a human-only step, see that
/// project's TODO), [signIn] throws [GoogleSignInNotConfiguredException]
/// with the same message so the UI can show it as-is.
class GoogleSignInDesktopService {
  GoogleSignInDesktopService._();
  static final GoogleSignInDesktopService instance = GoogleSignInDesktopService._();

  static const String _kAuthEndpoint = 'https://accounts.google.com/o/oauth2/v2/auth';
  static const String _kTokenEndpoint = 'https://oauth2.googleapis.com/token';
  static const String _kBrainwireBaseUrl = 'https://brainwire-f2gf.onrender.com';
  static const List<String> _kScopes = <String>['openid', 'email', 'profile'];

  bool _authenticating = false;
  bool get isAuthenticating => _authenticating;

  /// Runs the full flow and returns the Google `id_token` on success — the
  /// caller (CloudAccountService) POSTs this straight to brainwire's
  /// `/api/auth/google`, exactly like the existing password login already
  /// hands off the resulting JWT.
  Future<String> signIn() async {
    _authenticating = true;
    try {
      final Map<String, Object?> clientInfo = await _fetchDesktopClientInfo();
      final bool configured = clientInfo['configured'] == true;
      final String? clientId = clientInfo['clientId'] as String?;
      final String? clientSecret = clientInfo['clientSecret'] as String?;
      if (!configured || clientId == null || clientId.isEmpty) {
        throw const GoogleSignInNotConfiguredException(
          '구글 로그인이 아직 서버에 설정되지 않았어요 (Google Cloud Console에서 '
          'Desktop app 클라이언트 발급 + Render 환경변수 등록이 먼저 필요함).',
        );
      }

      final _PkcePair pkce = _generatePkcePair();
      final String state = _randomUrlSafe(24);

      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final int port = server.port;
      final String redirectUri = 'http://127.0.0.1:$port';

      try {
      final Uri authUri = Uri.parse(_kAuthEndpoint).replace(queryParameters: <String, String>{
        'client_id': clientId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': _kScopes.join(' '),
        'code_challenge': pkce.challenge,
        'code_challenge_method': 'S256',
        'state': state,
        // Always show the account chooser — this device's default Google
        // session may not be the blue-cloud account the user wants.
        'prompt': 'select_account',
      });

      final bool launched = await launchUrl(authUri, mode: LaunchMode.externalApplication);
      if (!launched) {
        throw StateError('시스템 브라우저를 열 수 없음');
      }
      AppLogger.instance.info('google_signin: opened consent screen, waiting on loopback :$port');

      final String code = await _awaitAuthorizationCode(server, expectedState: state)
          .timeout(const Duration(minutes: 5), onTimeout: () {
        throw TimeoutException('구글 로그인 대기 시간 초과 (5분) — 브라우저에서 로그인을 완료하지 않았어요.');
      });

      final String idToken = await _exchangeCodeForIdToken(
        code: code,
        clientId: clientId,
        clientSecret: clientSecret,
        redirectUri: redirectUri,
        codeVerifier: pkce.verifier,
      );
      AppLogger.instance.info('google_signin: obtained id_token, handing off to brainwire');
      return idToken;
    } finally {
      unawaited(server.close(force: true));
    }
  } finally {
    _authenticating = false;
  }
}

  Future<Map<String, Object?>> _fetchDesktopClientInfo() async {
    final HttpClient client = HttpClient();
    try {
      final Uri uri = Uri.parse('$_kBrainwireBaseUrl/api/auth/google-client-id?platform=desktop');
      final HttpClientRequest req = await client.getUrl(uri).timeout(const Duration(seconds: 35));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 35));
      final String raw = await res.transform(utf8.decoder).join();
      final Object? decoded = raw.isEmpty ? null : jsonDecode(raw);
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } finally {
      client.close(force: true);
    }
  }

  /// Serves a single request on the loopback server: Google redirects the
  /// system browser here with `?code=...&state=...` (or `?error=...` if the
  /// user cancelled). Responds with a plain human-readable page so the
  /// browser tab doesn't look broken, then closes.
  Future<String> _awaitAuthorizationCode(HttpServer server, {required String expectedState}) async {
    await for (final HttpRequest request in server) {
      final Uri uri = request.uri;
      final String? error = uri.queryParameters['error'];
      final String? code = uri.queryParameters['code'];
      final String? returnedState = uri.queryParameters['state'];

      request.response.headers.contentType = ContentType.html;
      if (error != null) {
        request.response.write(_resultPage('로그인이 취소됐어요.', ok: false));
        await request.response.close();
        throw StateError('사용자가 구글 로그인을 취소함: $error');
      }
      if (code == null || returnedState != expectedState) {
        request.response.write(_resultPage('잘못된 응답이에요 — 창을 닫고 다시 시도해주세요.', ok: false));
        await request.response.close();
        continue; // keep waiting — could be a stray request (favicon.ico etc.)
      }
      request.response.write(_resultPage('로그인 완료! 이 창은 닫아도 됩니다.', ok: true));
      await request.response.close();
      return code;
    }
    throw StateError('루프백 서버가 예기치 않게 종료됨');
  }

  String _resultPage(String message, {required bool ok}) => '''
<!doctype html><html><head><meta charset="utf-8"><title>Vintage Pomodoro</title></head>
<body style="font-family:sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;background:${ok ? '#f3f1ea' : '#f8ecec'}">
<p style="font-size:18px;color:#333">$message</p>
</body></html>''';

  Future<String> _exchangeCodeForIdToken({
    required String code,
    required String clientId,
    required String? clientSecret,
    required String redirectUri,
    required String codeVerifier,
  }) async {
    final HttpClient client = HttpClient();
    try {
      final HttpClientRequest req = await client
          .postUrl(Uri.parse(_kTokenEndpoint))
          .timeout(const Duration(seconds: 35));
      req.headers.contentType = ContentType('application', 'x-www-form-urlencoded');
      final Map<String, String> form = <String, String>{
        'code': code,
        'client_id': clientId,
        if (clientSecret != null && clientSecret.isNotEmpty) 'client_secret': clientSecret,
        'redirect_uri': redirectUri,
        'grant_type': 'authorization_code',
        'code_verifier': codeVerifier,
      };
      req.write(form.entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&'));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 35));
      final String raw = await res.transform(utf8.decoder).join();
      final Object? decoded = raw.isEmpty ? null : jsonDecode(raw);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        String message = 'HTTP ${res.statusCode}';
        if (decoded is Map && decoded['error_description'] is String) {
          message = decoded['error_description'] as String;
        } else if (decoded is Map && decoded['error'] is String) {
          message = decoded['error'] as String;
        }
        throw StateError('구글 토큰 교환 실패: $message');
      }
      final String? idToken = decoded is Map ? decoded['id_token'] as String? : null;
      if (idToken == null || idToken.isEmpty) {
        throw StateError('구글 토큰 응답에 id_token이 없음 (scope에 openid가 빠졌을 가능성)');
      }
      return idToken;
    } finally {
      client.close(force: true);
    }
  }

  _PkcePair _generatePkcePair() {
    final String verifier = _randomUrlSafe(64);
    final String challenge = base64Url.encode(sha256.convert(utf8.encode(verifier)).bytes).replaceAll('=', '');
    return _PkcePair(verifier: verifier, challenge: challenge);
  }

  String _randomUrlSafe(int length) {
    final Random random = Random.secure();
    final List<int> bytes = List<int>.generate(length, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '').substring(0, length);
  }
}

class _PkcePair {
  const _PkcePair({required this.verifier, required this.challenge});
  final String verifier;
  final String challenge;
}

class GoogleSignInNotConfiguredException implements Exception {
  const GoogleSignInNotConfiguredException(this.message);
  final String message;
  @override
  String toString() => message;
}
