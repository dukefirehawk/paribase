import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:jose_plus/jose.dart';

import 'errors.dart';
import 'tokens.dart';

/// `INVALID_IDP_RESPONSE`, as Firebase answers a provider's response that
/// cannot be used, with what is wrong.
AuthException invalidIdpResponse(String detail) =>
    AuthException('INVALID_IDP_RESPONSE : $detail');

/// A user, as a provider tells of it.
class ProviderProfile {
  final String providerId;

  /// The provider's id of the user: `sub`, or GitHub's numeric id.
  final String rawId;
  final String? email;
  final bool emailVerified;
  final String? displayName;
  final String? firstName;
  final String? lastName;
  final String? photoUrl;

  /// What the provider returned, as `rawUserInfo` returns it.
  final Map<String, Object?> raw;

  /// The provider's tokens, for `returnIdpCredential`.
  final String? idToken;
  final String? accessToken;

  const ProviderProfile({
    required this.providerId,
    required this.rawId,
    this.email,
    this.emailVerified = false,
    this.displayName,
    this.firstName,
    this.lastName,
    this.photoUrl,
    this.raw = const {},
    this.idToken,
    this.accessToken,
  });
}

/// What a redirect sign-in keeps between `createAuthUri` and
/// `signInWithIdp`: its state, OpenID nonce and PKCE verifier.
class AuthorizationRequest {
  final String state;
  final String nonce;
  final String codeVerifier;
  final String redirectUri;

  const AuthorizationRequest({
    required this.state,
    required this.nonce,
    required this.codeVerifier,
    required this.redirectUri,
  });

  /// The PKCE challenge of [codeVerifier] (S256).
  String get codeChallenge => base64Url
      .encode(sha256.convert(ascii.encode(codeVerifier)).bytes)
      .replaceAll('=', '');
}

/// A provider users sign in with (see `docs/auth-spec.md`, 5.13).
abstract class IdentityProvider {
  /// `google.com`, `github.com` or `oidc.<name>`.
  String get id;

  /// The profile of a credential the client has, of the `postBody` of
  /// `signInWithIdp`: `id_token`, `access_token` and `nonce`.
  Future<ProviderProfile> verifyCredential(Map<String, String> credential);

  /// The provider's page a redirect sign-in starts at.
  Future<Uri> authorizationUrl(
    AuthorizationRequest request, {
    List<String> scopes = const [],
  });

  /// The profile of the user a redirect sign-in returned [code] of.
  Future<ProviderProfile> exchangeCode(
    String code,
    AuthorizationRequest request,
  );
}

/// The settings of a provider in `auth.providers`.
class ProviderSettings {
  final String clientId;

  /// The client ids whose ID tokens are accepted: [clientId], and those of
  /// the apps of other platforms (`client_ids`).
  final Set<String> clientIds;
  final String? clientSecret;
  final List<String> scopes;

  const ProviderSettings({
    required this.clientId,
    required this.clientIds,
    this.clientSecret,
    this.scopes = const [],
  });
}

/// The providers of `auth.providers`, by id.
Map<String, IdentityProvider> providersOf(
  Map? config, {
  Map<String, String>? environment,
  http.Client? client,
}) {
  environment ??= Platform.environment;
  client ??= http.Client();
  var providers = <String, IdentityProvider>{};
  for (var MapEntry(:key, :value) in (config ?? const {}).entries) {
    var id = '$key';
    var settings = value as Map;
    var clientId = settings['client_id'];
    if (clientId is! String || clientId.isEmpty) {
      throw ArgumentError('auth.providers.$id.client_id is required.');
    }
    var variable =
        'PARIBASE_AUTH_${id.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '_')}'
        '_CLIENT_SECRET';
    var parsed = ProviderSettings(
      clientId: clientId,
      clientIds: {
        clientId,
        for (var other in settings['client_ids'] as List? ?? const []) '$other',
      },
      clientSecret:
          environment[variable] ?? settings['client_secret'] as String?,
      scopes: [
        for (var scope in settings['scopes'] as List? ?? const []) '$scope',
      ],
    );
    if (id == 'google.com') {
      providers[id] = OidcProvider(
        id,
        issuer: settings['issuer'] as String? ?? 'https://accounts.google.com',
        settings: parsed,
        client: client,
        // Google's ID tokens have either issuer.
        otherIssuers: const {'accounts.google.com'},
      );
    } else if (id == 'github.com') {
      providers[id] = GitHubProvider(
        settings: parsed,
        client: client,
        webUrl: settings['web_url'] as String? ?? 'https://github.com',
        apiUrl: settings['api_url'] as String? ?? 'https://api.github.com',
      );
    } else if (id.startsWith('oidc.') && id.length > 5) {
      var issuer = settings['issuer'];
      if (issuer is! String) {
        throw ArgumentError('auth.providers.$id.issuer is required.');
      }
      providers[id] = OidcProvider(
        id,
        issuer: issuer,
        settings: parsed,
        client: client,
      );
    } else {
      throw ArgumentError(
        'auth.providers.$id is not supported: use google.com, github.com or '
        'oidc.<name>.',
      );
    }
  }
  return providers;
}

const _timeout = Duration(seconds: 15);

Future<Map<String, Object?>> _getJson(
  http.Client client,
  Uri url, {
  Map<String, String> headers = const {},
}) async {
  http.Response response;
  try {
    response = await client
        .get(url, headers: {'accept': 'application/json', ...headers})
        .timeout(_timeout);
  } catch (e) {
    throw invalidIdpResponse('the provider could not be reached');
  }
  return _json(response, url);
}

Map<String, Object?> _json(http.Response response, Uri url) {
  if (response.statusCode != 200) {
    throw invalidIdpResponse('${url.host} answered ${response.statusCode}');
  }
  try {
    var body = jsonDecode(response.body);
    if (body is Map<String, Object?>) return body;
  } on FormatException {
    // Answered below.
  }
  throw invalidIdpResponse('${url.host} did not answer JSON');
}

/// An OpenID Connect provider: Google, or any of `oidc.<name>`. Its endpoints
/// and keys are of its discovery document.
class OidcProvider implements IdentityProvider {
  @override
  final String id;
  final String issuer;
  final Set<String> otherIssuers;
  final ProviderSettings settings;
  final http.Client client;

  /// How long the discovery document and keys are kept before they are read
  /// again.
  final Duration cacheLifetime;

  Map<String, Object?>? _discovery;
  Map<String, JsonWebKey> _keys = const {};
  DateTime? _fetchedAt;
  DateTime? _keysFetchedAt;
  DateTime? _keysFailedAt;
  Future<void>? _fetchingKeys;

  /// How long keys are still used after [cacheLifetime] while the provider
  /// cannot be reached, so that its outages do not stop sign-ins.
  final Duration staleLifetime;

  OidcProvider(
    this.id, {
    required this.issuer,
    required this.settings,
    required this.client,
    this.otherIssuers = const {},
    this.cacheLifetime = const Duration(hours: 1),
    this.staleLifetime = const Duration(hours: 6),
  });

  Future<Map<String, Object?>> _document() async {
    var fetched = _fetchedAt;
    if (_discovery == null ||
        fetched == null ||
        DateTime.now().difference(fetched) > cacheLifetime) {
      var base = issuer.endsWith('/') ? issuer : '$issuer/';
      _discovery = await _getJson(
        client,
        Uri.parse('$base.well-known/openid-configuration'),
      );
      _fetchedAt = DateTime.now();
    }
    return _discovery!;
  }

  Uri _endpoint(Map<String, Object?> document, String name) {
    var value = document[name];
    if (value is! String) {
      throw invalidIdpResponse('the provider has no $name');
    }
    return Uri.parse(value);
  }

  /// The key of [kid]. The keys are read again from the provider after
  /// [cacheLifetime], so that one it withdrew is no longer accepted, and once
  /// a minute at most when [kid] is unknown, as when it rotated them. When
  /// they cannot be read, a known key is used for [staleLifetime] more, and
  /// they are tried again after a minute.
  Future<JsonWebKey?> _key(String? kid) async {
    var key = _keys[kid];
    var fetched = _keysFetchedAt;
    if (fetched != null) {
      var age = DateTime.now().difference(fetched);
      if (key != null && age < cacheLifetime) return key;
      if (key == null && age < const Duration(minutes: 1)) return null;
    }
    var usable =
        key != null &&
        fetched != null &&
        DateTime.now().difference(fetched) < cacheLifetime + staleLifetime;
    var failed = _keysFailedAt;
    if (usable &&
        failed != null &&
        DateTime.now().difference(failed) < const Duration(minutes: 1)) {
      return key;
    }
    try {
      // Sign-ins at the same time wait for the same answer.
      await (_fetchingKeys ??= _fetchKeys().whenComplete(
        () => _fetchingKeys = null,
      ));
    } on AuthException {
      _keysFailedAt = DateTime.now();
      if (usable) return key;
      rethrow;
    }
    return _keys[kid];
  }

  /// The key of [json], or `null` if it is of a kind that is not supported,
  /// such as `OKP`, which must not stop the others from being read.
  static JsonWebKey? _parse(Map json) {
    try {
      return JsonWebKey.fromJson(Map<String, dynamic>.from(json));
    } catch (_) {
      return null;
    }
  }

  Future<void> _fetchKeys() async {
    var set = await _getJson(client, _endpoint(await _document(), 'jwks_uri'));
    var listed = set['keys'];
    _keys = {
      for (var json in listed is List ? listed : const [])
        if (json is Map && json['use'] != 'enc')
          '${json['kid']}': ?_parse(json),
    };
    _keysFetchedAt = DateTime.now();
    _keysFailedAt = null;
  }

  /// The profile of an ID token of this provider, of one of the client ids,
  /// and of [nonce] if it is given.
  Future<ProviderProfile> verifyIdToken(
    String token, {
    String? nonce,
    String? accessToken,
  }) async {
    var jwt =
        Jwt.parse(token) ?? (throw invalidIdpResponse('invalid ID token'));
    var algorithm = jwt.header['alg'];
    if (algorithm != 'RS256' && algorithm != 'ES256') {
      throw invalidIdpResponse('unsupported algorithm $algorithm');
    }
    var key = await _key(jwt.header['kid'] as String?);
    if (key == null || !jwt.verifyWith(key, algorithm as String)) {
      throw invalidIdpResponse('invalid signature');
    }
    var claims = jwt.claims;
    var iss = claims['iss'];
    if (iss != issuer && !otherIssuers.contains(iss)) {
      throw invalidIdpResponse('ID token of another issuer');
    }
    var aud = claims['aud'];
    var audiences = aud is List ? aud.cast<String>() : [aud];
    if (!audiences.any(settings.clientIds.contains)) {
      throw invalidIdpResponse('ID token of another client');
    }
    var now = epochSeconds();
    var exp = claims['exp'];
    if (exp is! num || exp <= now - 60) {
      throw invalidIdpResponse('expired ID token');
    }
    var iat = claims['iat'];
    if (iat is num && iat > now + 300) {
      throw invalidIdpResponse('ID token issued in the future');
    }
    if (nonce != null && claims['nonce'] != nonce) {
      throw const AuthException('MISSING_OR_INVALID_NONCE');
    }
    var sub = claims['sub'];
    if (sub is! String || sub.isEmpty) {
      throw invalidIdpResponse('ID token without sub');
    }
    var verified = claims['email_verified'];
    return ProviderProfile(
      providerId: id,
      rawId: sub,
      email: claims['email'] as String?,
      emailVerified: verified == true || verified == 'true',
      displayName: claims['name'] as String?,
      firstName: claims['given_name'] as String?,
      lastName: claims['family_name'] as String?,
      photoUrl: claims['picture'] as String?,
      raw: claims,
      idToken: token,
      accessToken: accessToken,
    );
  }

  @override
  Future<ProviderProfile> verifyCredential(
    Map<String, String> credential,
  ) async {
    var idToken = credential['id_token'];
    if (idToken == null) {
      throw invalidIdpResponse('$id needs an id_token');
    }
    return verifyIdToken(
      idToken,
      nonce: credential['nonce'],
      accessToken: credential['access_token'],
    );
  }

  @override
  Future<Uri> authorizationUrl(
    AuthorizationRequest request, {
    List<String> scopes = const [],
  }) async {
    var endpoint = _endpoint(await _document(), 'authorization_endpoint');
    return endpoint.replace(
      queryParameters: {
        ...endpoint.queryParameters,
        'client_id': settings.clientId,
        'redirect_uri': request.redirectUri,
        'response_type': 'code',
        'scope': {
          'openid',
          'email',
          'profile',
          ...settings.scopes,
          ...scopes,
        }.join(' '),
        'state': request.state,
        'nonce': request.nonce,
        'code_challenge': request.codeChallenge,
        'code_challenge_method': 'S256',
      },
    );
  }

  @override
  Future<ProviderProfile> exchangeCode(
    String code,
    AuthorizationRequest request,
  ) async {
    var endpoint = _endpoint(await _document(), 'token_endpoint');
    var tokens = await _exchange(client, endpoint, settings, code, request);
    var idToken = tokens['id_token'];
    if (idToken is! String) {
      throw invalidIdpResponse('the provider returned no ID token');
    }
    return verifyIdToken(
      idToken,
      nonce: request.nonce,
      accessToken: tokens['access_token'] as String?,
    );
  }
}

/// Exchanges an authorization code at [endpoint], with the client's secret
/// and the PKCE verifier.
Future<Map<String, Object?>> _exchange(
  http.Client client,
  Uri endpoint,
  ProviderSettings settings,
  String code,
  AuthorizationRequest request,
) async {
  http.Response response;
  try {
    response = await client
        .post(
          endpoint,
          headers: {'accept': 'application/json'},
          body: {
            'grant_type': 'authorization_code',
            'code': code,
            'redirect_uri': request.redirectUri,
            'client_id': settings.clientId,
            'client_secret': ?settings.clientSecret,
            'code_verifier': request.codeVerifier,
          },
        )
        .timeout(_timeout);
  } catch (_) {
    throw invalidIdpResponse('the provider could not be reached');
  }
  var body = _json(response, endpoint);
  if (body['error'] != null) {
    throw invalidIdpResponse('${body['error']}');
  }
  return body;
}

/// GitHub, an OAuth 2.0 provider without OpenID Connect: its users are read
/// from its API, with an access token. `web_url` and `api_url` name a GitHub
/// Enterprise server.
class GitHubProvider implements IdentityProvider {
  @override
  String get id => 'github.com';
  final ProviderSettings settings;
  final http.Client client;
  final String webUrl;
  final String apiUrl;

  GitHubProvider({
    required this.settings,
    required this.client,
    this.webUrl = 'https://github.com',
    this.apiUrl = 'https://api.github.com',
  });

  @override
  Future<ProviderProfile> verifyCredential(
    Map<String, String> credential,
  ) async {
    var accessToken = credential['access_token'];
    if (accessToken == null) {
      throw invalidIdpResponse('github.com needs an access_token');
    }
    await _checkApp(accessToken);
    return profileOf(accessToken);
  }

  /// Checks that [accessToken] was issued to this app. Otherwise, another app
  /// its user signed in to could sign in here as them. GitHub tells only the
  /// app itself, by its client secret.
  Future<void> _checkApp(String accessToken) async {
    var secret = settings.clientSecret;
    if (secret == null || secret.isEmpty) {
      throw invalidIdpResponse(
        'github.com needs its client_secret to check an access_token',
      );
    }
    var app = Uri.encodeComponent(settings.clientId);
    http.Response response;
    try {
      response = await client
          .post(
            Uri.parse('$apiUrl/applications/$app/token'),
            headers: {
              'authorization':
                  'Basic '
                  '${base64.encode(utf8.encode('${settings.clientId}:$secret'))}',
              'accept': 'application/vnd.github+json',
              'content-type': 'application/json',
            },
            body: jsonEncode({'access_token': accessToken}),
          )
          .timeout(_timeout);
    } catch (_) {
      throw invalidIdpResponse('the provider could not be reached');
    }
    // 404 is a token that is not valid, or not of this app.
    if (response.statusCode == 404 || response.statusCode == 422) {
      throw invalidIdpResponse('access token of another client, or invalid');
    }
    _json(response, Uri.parse(apiUrl));
  }

  /// The user of [accessToken], and its primary verified email, read from
  /// the API.
  Future<ProviderProfile> profileOf(String accessToken) async {
    var headers = {
      'authorization': 'Bearer $accessToken',
      'accept': 'application/vnd.github+json',
    };
    var user = await _getJson(
      client,
      Uri.parse('$apiUrl/user'),
      headers: headers,
    );
    var id = user['id'];
    if (id is! int) throw invalidIdpResponse('GitHub returned no user id');

    // The primary email, if it is verified: the public one may be neither.
    String? email;
    try {
      var response = await client
          .get(Uri.parse('$apiUrl/user/emails'), headers: headers)
          .timeout(_timeout);
      if (response.statusCode == 200) {
        for (var entry in jsonDecode(response.body) as List) {
          entry as Map;
          if (entry['primary'] == true && entry['verified'] == true) {
            email = entry['email'] as String?;
          }
        }
      }
    } catch (_) {
      // Without the user:email scope, there is no verified email.
    }

    var name = user['name'] as String?;
    return ProviderProfile(
      providerId: this.id,
      rawId: '$id',
      email: email,
      emailVerified: email != null,
      displayName: name ?? user['login'] as String?,
      photoUrl: user['avatar_url'] as String?,
      raw: user,
      accessToken: accessToken,
    );
  }

  @override
  Future<Uri> authorizationUrl(
    AuthorizationRequest request, {
    List<String> scopes = const [],
  }) async => Uri.parse('$webUrl/login/oauth/authorize').replace(
    queryParameters: {
      'client_id': settings.clientId,
      'redirect_uri': request.redirectUri,
      'scope': {
        'read:user',
        'user:email',
        ...settings.scopes,
        ...scopes,
      }.join(' '),
      'state': request.state,
      'code_challenge': request.codeChallenge,
      'code_challenge_method': 'S256',
    },
  );

  @override
  Future<ProviderProfile> exchangeCode(
    String code,
    AuthorizationRequest request,
  ) async {
    var tokens = await _exchange(
      client,
      Uri.parse('$webUrl/login/oauth/access_token'),
      settings,
      code,
      request,
    );
    var accessToken = tokens['access_token'];
    if (accessToken is! String) {
      throw invalidIdpResponse('GitHub returned no access token');
    }
    return profileOf(accessToken);
  }
}
