import 'dart:convert';
import 'dart:io';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:crypto/crypto.dart';
import 'package:paribase_server/src/auth/tokens.dart';

/// An OpenID Connect provider and a GitHub, served on a local port, for the
/// tests of sign-in with identity providers.
///
/// The OpenID provider is at [issuer]: discovery, keys, and a token endpoint
/// that exchanges the codes of [authorize]. GitHub is at `/github` (its web
/// pages) and `/github/api` (its API).
class FakeProvider {
  final HttpServer _server;
  final key = OpenIdSigningKey.generate(keyId: 'provider-key');
  static const clientId = 'client-1';
  static const clientSecret = 'client-secret';

  /// The codes [authorize] issued: their claims, PKCE challenge and redirect.
  final _codes =
      <
        String,
        ({Map<String, Object?> claims, String challenge, String redirectUri})
      >{};

  /// Whether [key] is no longer published.
  var keyWithdrawn = false;

  /// More keys it publishes, before [key].
  final otherKeys = <Map<String, Object?>>[];

  /// Whether its keys cannot be read, and how often they were asked for.
  var keysFail = false;
  var keyRequests = 0;

  /// GitHub's access tokens that were issued to another app.
  final foreignTokens = <String>{};

  /// GitHub's users, by access token.
  final githubUsers = <String, Map<String, Object?>>{};
  final githubEmails = <String, List<Map<String, Object?>>>{};
  var _next = 0;

  FakeProvider._(this._server) {
    _server.listen(_handle);
  }

  static Future<FakeProvider> start() async =>
      FakeProvider._(await HttpServer.bind('127.0.0.1', 0));

  String get base => 'http://127.0.0.1:${_server.port}';
  String get issuer => '$base/oidc';

  /// The settings of `auth.providers` for these providers.
  Map<String, Object?> get providers => {
    'oidc.test': {
      'issuer': issuer,
      'client_id': clientId,
      'client_secret': clientSecret,
    },
    'github.com': {
      'client_id': clientId,
      'client_secret': clientSecret,
      'web_url': '$base/github',
      'api_url': '$base/github/api',
    },
  };

  /// An ID token of the OpenID provider, of [sub], with [claims].
  String idToken(
    String sub, {
    Map<String, Object?> claims = const {},
    String? aud,
    String? iss,
    Duration age = Duration.zero,
    OpenIdSigningKey? signer,
  }) {
    var iat = epochSeconds(DateTime.now().subtract(age));
    return (signer ?? key).signJwt({
      'iss': iss ?? issuer,
      'aud': aud ?? clientId,
      'sub': sub,
      'iat': iat,
      'exp': iat + 3600,
      ...claims,
    });
  }

  /// What the provider's page does once the user agrees: a code, for the
  /// parameters of [authUri], and the URL it sends the user back to.
  Uri authorize(
    Uri authUri, {
    Map<String, Object?> claims = const {},
    String sub = 'sub-1',
  }) {
    var parameters = authUri.queryParameters;
    var code = 'code-${_next++}';
    _codes[code] = (
      claims: {
        'sub': sub,
        if (parameters['nonce'] != null) 'nonce': parameters['nonce'],
        ...claims,
      },
      challenge: parameters['code_challenge']!,
      redirectUri: parameters['redirect_uri']!,
    );
    return Uri.parse(
      parameters['redirect_uri']!,
    ).replace(queryParameters: {'code': code, 'state': parameters['state']!});
  }

  Future<void> _handle(HttpRequest request) async {
    var path = request.uri.path;
    var response = request.response;
    Object? body;
    var status = 200;
    switch (path) {
      case '/oidc/.well-known/openid-configuration':
        body = {
          'issuer': issuer,
          'authorization_endpoint': '$base/oidc/authorize',
          'token_endpoint': '$base/oidc/token',
          'jwks_uri': '$base/oidc/jwks',
        };
      case '/oidc/jwks':
        keyRequests++;
        if (keysFail) {
          request.response.statusCode = 503;
          await request.response.close();
          return;
        }
        body = {
          'keys': [...otherKeys, if (!keyWithdrawn) key.publicJwk],
        };
      case '/oidc/token' || '/github/login/oauth/access_token':
        var form = Uri.splitQueryString(
          await utf8.decoder.bind(request).join(),
        );
        var issued = _codes.remove(form['code']);
        var verifier = form['code_verifier'] ?? '';
        var challenge = base64Url
            .encode(sha256.convert(ascii.encode(verifier)).bytes)
            .replaceAll('=', '');
        if (issued == null ||
            form['client_id'] != clientId ||
            form['client_secret'] != clientSecret ||
            form['redirect_uri'] != issued.redirectUri ||
            challenge != issued.challenge) {
          body = {'error': 'invalid_grant'};
          status = 400;
        } else if (path.startsWith('/github')) {
          var token = 'gh-token-${_next++}';
          githubUsers[token] = issued.claims;
          body = {'access_token': token, 'token_type': 'bearer'};
        } else {
          var sub = issued.claims['sub'] as String;
          body = {
            'access_token': 'access-${_next++}',
            'id_token': idToken(sub, claims: issued.claims),
            'token_type': 'Bearer',
          };
        }
      case '/github/api/applications/$clientId/token':
        var token = (jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map)['access_token'];
        var basic = base64.encode(utf8.encode('$clientId:$clientSecret'));
        if (request.method != 'POST' ||
            request.headers.value('authorization') != 'Basic $basic') {
          status = 401;
          body = {'message': 'Bad credentials'};
        } else if (!githubUsers.containsKey(token) ||
            foreignTokens.contains(token)) {
          status = 404;
          body = {'message': 'Not Found'};
        } else {
          body = {'token': token};
        }
      case '/github/api/user' || '/github/api/user/emails':
        var token = (request.headers.value('authorization') ?? '').replaceFirst(
          'Bearer ',
          '',
        );
        var user = githubUsers[token];
        if (user == null) {
          status = 401;
          body = {'message': 'Bad credentials'};
        } else if (path.endsWith('/emails')) {
          body = githubEmails[token] ?? const [];
        } else {
          body = user;
        }
      default:
        status = 404;
        body = {'error': 'not found'};
    }
    response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await response.close();
  }

  Future<void> close() => _server.close(force: true);
}
