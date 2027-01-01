import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart' show HttpRequestContext;
import 'package:http_parser/http_parser.dart';
import 'package:logging/logging.dart';

import 'config.dart';
import 'email.dart';
import 'errors.dart';
import 'passwords.dart';
import 'providers.dart';
import 'random.dart';
import 'store.dart';
import 'tokens.dart';
import 'users.dart';

part 'actions.dart';
part 'admin.dart';
part 'idp.dart';

const _identityToolkit = '/identitytoolkit.googleapis.com/v1/';
const _secureToken = '/securetoken.googleapis.com/v1/token';
const _jwks = '/.well-known/jwks.json';
const _action = '/auth/action';

const _maxBodyBytes = 64 * 1024;

/// Serves the Firebase Auth–compatible API of `docs/auth-spec.md`: the
/// Identity Toolkit and Secure Token endpoints, and the JSON Web Key Set of
/// the keys that sign ID tokens.
class AuthApi {
  final AuthConfig config;

  /// The users, or `null` if the server is not connected to the database,
  /// when every request is a `503`.
  final AuthStore? store;

  /// Renders the templates of `views/` (the emails and the action page), as
  /// `app.viewGenerator`. Without it, plain pages are rendered.
  final ViewGenerator? render;

  final IdTokens idTokens;
  final CustomTokens customTokens;
  final Logger _logger;
  final DateTime Function() _now;

  /// The hash sign-in checks passwords against when an email has no account.
  late final Future<String> _dummyHash = dummyPasswordHash(
    security: config.passwordSecurity,
  );

  AuthApi(
    this.config,
    this.store, {
    this.render,
    Logger? logger,
    DateTime Function()? now,
  }) : idTokens = IdTokens.of(config),
       customTokens = CustomTokens(config.customTokenKeys),
       _logger = logger ?? Logger('paribase.auth'),
       _now = now ?? DateTime.now;

  /// A request handler, for `app.fallback`. Requests to other paths are left
  /// to the next handlers.
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    var path = req.uri?.path ?? '';
    var isToolkit = path.startsWith(_identityToolkit);
    if (!isToolkit &&
        path != _secureToken &&
        path != _jwks &&
        path != _action) {
      return true;
    }

    try {
      if (path == _action) {
        if (req.method != 'GET' && req.method != 'POST') {
          throw AuthException.notFound;
        }
        if (config.requireHttps && !_isHttps(req)) {
          throw AuthException.httpsRequired;
        }
        await _actionPage(req, res);
        return false;
      }
      if (path == _jwks) {
        if (req.method != 'GET') throw AuthException.notFound;
        res.headers
          ..['access-control-allow-origin'] = '*'
          ..['cache-control'] = 'public, max-age=3600';
        await _send(res, 200, idTokens.jwks);
        return false;
      }

      var preflight = _cors(req, res);
      if (preflight) {
        res.statusCode = 204;
        await res.close();
        return false;
      }
      var method = isToolkit ? path.substring(_identityToolkit.length) : '';
      // Admin requests can list users with a GET, as Firebase's.
      var isGet = req.method == 'GET' && method.endsWith('accounts:batchGet');
      if (req.method != 'POST' && !isGet) throw AuthException.notFound;
      if (config.requireHttps && !_isHttps(req)) {
        throw AuthException.httpsRequired;
      }
      var admin = _isAdmin(req);
      var key =
          req.uri?.queryParameters['key'] ??
          req.headers?.value('x-goog-api-key');
      // Admin requests need no API key: their admin key is enough.
      if (!admin && (key == null || !config.apiKeys.contains(key))) {
        throw AuthException.invalidApiKey;
      }
      if (store == null) throw AuthException.unavailable;

      Map<String, Object?> response;
      if (isToolkit) {
        // Firebase's admin paths name the project: projects/<id>/accounts:…
        if (method.startsWith('projects/')) {
          var parts = method.split('/');
          if (parts.length != 3 || parts[1] != config.projectId) {
            throw AuthException.notFound;
          }
          if (!admin) throw AuthException.insufficientPermission;
          method = parts[2];
        }
        response = await _toolkit(
          req,
          method,
          isGet
              ? Map<String, Object?>.of(req.uri?.queryParameters ?? const {})
              : await _jsonBody(req),
          key ?? config.apiKeys.first,
          admin: admin,
        );
      } else {
        response = await _token(await _tokenBody(req));
      }
      await _send(res, 200, response);
    } on AuthException catch (e) {
      await _send(res, e.statusCode, e.toJson());
    } catch (e, st) {
      // Bodies hold passwords and tokens: they are not logged.
      _logger.severe('Auth request failed: ${req.method} $path', e, st);
      await _send(res, 500, AuthException.internalError.toJson());
    }
    return false;
  }

  AuthStore get _store => store!;

  Future<Map<String, Object?>> _toolkit(
    RequestContext req,
    String method,
    Map<String, Object?> body,
    String apiKey, {
    bool admin = false,
  }) async {
    if (admin) {
      switch (method) {
        case 'accounts:signUp':
          return _adminCreate(body);
        case 'accounts:lookup' when body['idToken'] == null:
          return _adminLookup(body);
        case 'accounts:update' when body['localId'] != null:
          return _update(body, admin: true);
        case 'accounts:delete' when body['localId'] != null:
          return _delete(body, admin: true);
        case 'accounts:batchGet':
          return _batchGet(body);
        case 'accounts:sendOobCode' when body['returnOobLink'] == true:
          return _adminOobLink(body);
      }
    } else if (method == 'accounts:batchGet') {
      throw AuthException.insufficientPermission;
    }
    switch (method) {
      case 'accounts:sendOobCode':
        return _sendOobCode(req, body, apiKey);
      case 'accounts:resetPassword':
        return _resetPassword(body);
      case 'accounts:signInWithEmailLink':
        return _signInWithEmailLink(req, body);
      case 'accounts:signUp':
        return _signUp(req, body);
      case 'accounts:signInWithPassword':
        return _signInWithPassword(req, body);
      case 'accounts:signInWithCustomToken':
        return _signInWithCustomToken(req, body);
      case 'accounts:lookup':
        return _lookup(body);
      case 'accounts:update':
        return _update(body);
      case 'accounts:delete':
        return _delete(body);
      case 'accounts:signInWithIdp':
        return _signInWithIdp(req, body);
      case 'accounts:createAuthUri' when body['providerId'] != null:
        return _startRedirect(req, body);
      case 'accounts:createAuthUri':
        return {
          'kind': 'identitytoolkit#CreateAuthUriResponse',
          'registered': false,
          'signinMethods': <String>[],
          'sessionId': randomToken(16),
        };
      default:
        throw AuthException.notFound;
    }
  }

  // ---------------------------------------------------------------- Sign-up

  Future<Map<String, Object?>> _signUp(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    // With an ID token, SDKs link an email and password to its user.
    if (body['idToken'] != null) return _link(body);
    var email = body['email'], password = body['password'];
    var displayName = _optionalString(body, 'displayName');
    var anonymous = email == null && password == null;
    if (!config.enabledSignInMethods.contains(
      anonymous ? 'anonymous' : 'password',
    )) {
      throw AuthException.operationNotAllowed;
    }
    await _limit(
      'signup:ip:${_ip(req)}',
      config.rateLimits.signUpPerIpPerHour,
      const Duration(hours: 1),
    );

    var now = _now();
    String? normalized;
    String? hash;
    if (!anonymous) {
      if (email == null) throw AuthException.missingEmail;
      normalized = _email(email);
      _checkPassword(password);
      hash = await hashPassword(
        password as String,
        security: config.passwordSecurity,
      );
    }

    AuthUser? user;
    // A uid already taken, which is very unlikely, is drawn again.
    for (var attempt = 0; user == null && attempt < 3; attempt++) {
      user = await _store.createUser(
        AuthUser(
          uid: newUid(),
          email: normalized,
          passwordHash: hash,
          displayName: displayName,
          provider: anonymous ? 'anonymous' : 'password',
          validSince: epochSeconds(now),
          createdAt: now.millisecondsSinceEpoch,
          lastLoginAt: now.millisecondsSinceEpoch,
          passwordUpdatedAt: anonymous ? null : now.millisecondsSinceEpoch,
        ),
      );
    }
    if (user == null) throw AuthException.internalError;

    return {
      'kind': 'identitytoolkit#SignupNewUserResponse',
      'localId': user.uid,
      'email': ?user.email,
      'displayName': ?user.displayName,
      if (body['returnSecureToken'] == true)
        ...await _tokens(
          user,
          authTime: epochSeconds(now),
          signInProvider: user.provider,
        ),
    };
  }

  /// Links an email and password to the user of `idToken`, as SDKs link an
  /// anonymous user: `accounts:signUp` with an `idToken`.
  Future<Map<String, Object?>> _link(Map<String, Object?> body) async {
    if (!config.enabledSignInMethods.contains('password')) {
      throw AuthException.operationNotAllowed;
    }
    var (user, _) = await _userOf(body);
    if (user.passwordHash != null) {
      throw const AuthException('PROVIDER_ALREADY_LINKED');
    }
    var email = body['email'], password = body['password'];
    if (email == null) throw AuthException.missingEmail;
    var normalized = _email(email);
    _checkPassword(password);
    var hash = await hashPassword(
      password as String,
      security: config.passwordSecurity,
    );

    var now = _now();
    var changesEmail = normalized != user.email;
    if (changesEmail) await _store.reserveEmail(normalized, user.uid);
    AuthUser linked;
    try {
      linked = await _store.updateUser(
        user.uid,
        (u) => u.copyWith(
          email: normalized,
          emailVerified: changesEmail ? false : u.emailVerified,
          passwordHash: hash,
          passwordUpdatedAt: now.millisecondsSinceEpoch,
          provider: 'password',
        ),
        revocations: user.revocations,
      );
    } catch (_) {
      if (changesEmail) await _store.unreserveEmail(normalized, user.uid);
      rethrow;
    }
    if (changesEmail && user.email != null) {
      await _store.releaseEmail(user.email!, user.uid);
    }

    return {
      'kind': 'identitytoolkit#SignupNewUserResponse',
      'localId': linked.uid,
      'email': linked.email,
      'displayName': ?linked.displayName,
      if (body['returnSecureToken'] == true)
        ...await _tokens(
          linked,
          authTime: epochSeconds(now),
          signInProvider: 'password',
        ),
    };
  }

  // ---------------------------------------------------------------- Sign-in

  Future<Map<String, Object?>> _signInWithPassword(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    if (!config.enabledSignInMethods.contains('password')) {
      throw AuthException.operationNotAllowed;
    }
    await _signInLimit(req);
    var email = body['email'], password = body['password'];
    if (email == null) throw AuthException.missingEmail;
    if (password is! String || password.isEmpty) {
      throw AuthException.missingPassword;
    }
    var normalized = _email(email);

    var failures = 'failed:email:$normalized';
    var limit = config.rateLimits.failedSignInsPerEmailPerHour;
    if (await _store.count(failures, const Duration(hours: 1)) >= limit) {
      throw AuthException.tooManyAttempts;
    }

    var user = await _store.userByEmail(normalized);
    var hash = user?.passwordHash;
    // Without an account, a password is checked all the same, so that the
    // time taken does not tell whether the email has one.
    var valid = await verifyPassword(hash ?? await _dummyHash, password);
    if (user == null || hash == null || !valid) {
      await _store.hit(failures, const Duration(hours: 1));
      throw AuthException.invalidLoginCredentials;
    }
    if (user.disabled) throw AuthException.userDisabled;

    var now = _now();
    var rehash = needsRehash(hash, security: config.passwordSecurity)
        ? await hashPassword(password, security: config.passwordSecurity)
        : null;
    user = await _store.updateUser(
      user.uid,
      (u) => u.copyWith(
        lastLoginAt: now.millisecondsSinceEpoch,
        passwordHash: u.passwordHash == hash && rehash != null
            ? rehash
            : u.passwordHash,
      ),
      revocations: user.revocations,
      revoked: AuthException.invalidLoginCredentials,
    );

    return {
      'kind': 'identitytoolkit#VerifyPasswordResponse',
      'localId': user.uid,
      'email': user.email,
      'displayName': user.displayName ?? '',
      'registered': true,
      if (body['returnSecureToken'] == true)
        ...await _tokens(
          user,
          authTime: epochSeconds(now),
          signInProvider: 'password',
        ),
    };
  }

  Future<Map<String, Object?>> _signInWithCustomToken(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    if (!config.enabledSignInMethods.contains('custom_token')) {
      throw AuthException.operationNotAllowed;
    }
    await _signInLimit(req);
    var token = body['token'];
    if (token is! String) throw AuthException.invalidCustomToken;
    var custom = customTokens.verify(token, now: _now());

    var now = _now();
    var isNewUser = false;
    var user = await _store.user(custom.uid);
    if (user == null) {
      user = await _store.createUser(
        AuthUser(
          uid: custom.uid,
          provider: 'custom',
          validSince: epochSeconds(now),
          createdAt: now.millisecondsSinceEpoch,
        ),
      );
      isNewUser = user != null;
      // Made by another sign-in at the same time.
      user ??= await _store.user(custom.uid);
      if (user == null) throw AuthException.internalError;
    }
    if (user.disabled) throw AuthException.userDisabled;
    user = await _store.updateUser(
      user.uid,
      (u) => u.copyWith(lastLoginAt: now.millisecondsSinceEpoch),
    );

    return {
      'kind': 'identitytoolkit#VerifyCustomTokenResponse',
      'isNewUser': isNewUser,
      if (body['returnSecureToken'] == true)
        ...await _tokens(
          user,
          authTime: epochSeconds(now),
          signInProvider: 'custom',
          sessionClaims: custom.claims,
        ),
    };
  }

  // --------------------------------------------------------------- Accounts

  Future<Map<String, Object?>> _lookup(Map<String, Object?> body) async {
    var (user, _) = await _userOf(body);
    return {
      'kind': 'identitytoolkit#GetAccountInfoResponse',
      'users': [user.toLookupJson()],
    };
  }

  /// `accounts:update` of the user of `idToken`, or, for an [admin], of
  /// `localId`, with the fields only admins can change too.
  Future<Map<String, Object?>> _update(
    Map<String, Object?> body, {
    bool admin = false,
  }) async {
    if (body['idToken'] == null && body['oobCode'] != null) {
      return _applyActionCode(body);
    }
    if (!admin && _adminFields.any(body.containsKey)) {
      throw AuthException.insufficientPermission;
    }
    AuthUser user;
    Map<String, Object?>? claims;
    if (admin) {
      user = await _adminUser(body['localId']);
    } else {
      (user, claims) = await _userOf(body);
    }

    var email = body['email'], password = body['password'];
    if (!admin &&
        (email != null || password != null) &&
        !config.enabledSignInMethods.contains('password')) {
      throw AuthException.operationNotAllowed;
    }
    var disable = body['disableUser'];
    if (disable != null && disable is! bool) {
      throw const AuthException('INVALID_DISABLE_USER');
    }
    var emailVerified = body['emailVerified'];
    if (emailVerified != null && emailVerified is! bool) {
      throw const AuthException('INVALID_EMAIL_VERIFIED');
    }
    var customClaims = body.containsKey('customAttributes')
        ? _customClaims(body['customAttributes'])
        : null;
    int? validSince;
    if (body['validSince'] != null) {
      validSince = int.tryParse('${body['validSince']}');
      if (validSince == null) throw const AuthException('INVALID_VALID_SINCE');
    }
    var newEmail = email == null ? null : _email(email);
    if (password != null) _checkPassword(password);
    var hash = password == null
        ? null
        : await hashPassword(
            password as String,
            security: config.passwordSecurity,
          );
    var displayName = _optionalString(body, 'displayName');
    var photoUrl = _optionalString(body, 'photoUrl');
    var deleted = {
      for (var attribute in body['deleteAttribute'] as List? ?? const [])
        '$attribute',
    };
    // Unlinks providers: identity providers, or `password`.
    var unlinked = {
      for (var provider in body['deleteProvider'] as List? ?? const [])
        '$provider',
    };

    var changesEmail = newEmail != null && newEmail != user.email;
    var now = _now();
    // Disabling a user stops its tokens at once, not when they expire.
    var revokesAll = changesEmail || hash != null || disable == true;
    var revokes = revokesAll || validSince != null;
    // An admin can revoke the tokens issued before a time in the past. A time
    // of a few seconds ago is that of the request.
    if (validSince != null && validSince >= epochSeconds(now) - 5) {
      revokesAll = true;
    }
    validSince ??= revokes ? epochSeconds(now) : null;
    if (changesEmail) await _store.reserveEmail(newEmail, user.uid);
    AuthUser updated;
    try {
      updated = await _store.updateUser(user.uid, (u) {
        var next = u.copyWith(
          email: changesEmail ? newEmail : u.email,
          emailVerified:
              emailVerified as bool? ??
              (changesEmail ? false : u.emailVerified),
          disabled: disable as bool?,
          customClaims: customClaims,
          passwordHash: hash ?? u.passwordHash,
          passwordUpdatedAt: hash != null ? now.millisecondsSinceEpoch : null,
          displayName: deleted.contains('DISPLAY_NAME')
              ? null
              : displayName ?? u.displayName,
          photoUrl: deleted.contains('PHOTO_URL')
              ? null
              : photoUrl ?? u.photoUrl,
          validSince: validSince,
          revokesAll: revokesAll,
          identities: unlinked.isEmpty
              ? null
              : [
                  for (var identity in u.identities)
                    if (!unlinked.contains(identity.providerId)) identity,
                ],
        );
        if (unlinked.contains('password')) {
          next = next.copyWith(passwordHash: null);
        }
        if (unlinked.isNotEmpty) {
          // What the user signs in with now: a password (or an email link),
          // another provider, or nothing but this session.
          next = next.copyWith(
            provider: next.passwordHash != null
                ? 'password'
                : next.identities.isNotEmpty
                ? next.identities.first.providerId
                : next.email != null
                ? 'password'
                : 'anonymous',
          );
        }
        // An anonymous account given an email and a password is linked.
        if (next.email != null && next.passwordHash != null) {
          next = next.copyWith(provider: 'password');
        }
        return next;
      }, revocations: admin ? null : user.revocations);
    } catch (_) {
      if (changesEmail) await _store.unreserveEmail(newEmail, user.uid);
      rethrow;
    }
    if (changesEmail && user.email != null) {
      await _store.releaseEmail(user.email!, user.uid);
    }
    if (revokes) {
      await _store.deleteRefreshTokens(
        user.uid,
        createdBefore: revokesAll ? null : validSince,
      );
    }
    for (var identity in user.identities) {
      if (unlinked.contains(identity.providerId)) {
        await _store.releaseIdentity(
          identity.providerId,
          identity.rawId,
          user.uid,
        );
      }
    }

    var signInProvider =
        ((claims?['firebase'] as Map?)?['sign_in_provider'] as String?) ??
        updated.provider;
    var lookup = updated.toLookupJson();
    return {
      'kind': 'identitytoolkit#SetAccountInfoResponse',
      'localId': updated.uid,
      'email': ?updated.email,
      'displayName': ?updated.displayName,
      'photoUrl': ?updated.photoUrl,
      'emailVerified': updated.emailVerified,
      'providerUserInfo': lookup['providerUserInfo'],
      if (admin) ...{
        'disabled': updated.disabled,
        'customAttributes': ?lookup['customAttributes'],
      },
      // An admin's update signs no one in.
      if (claims != null && body['returnSecureToken'] == true)
        ...await _tokens(
          updated,
          authTime: revokes ? epochSeconds(now) : claims['auth_time'] as int,
          signInProvider: hash != null ? 'password' : signInProvider,
        ),
    };
  }

  Future<Map<String, Object?>> _delete(
    Map<String, Object?> body, {
    bool admin = false,
  }) async {
    var user = admin
        ? await _adminUser(body['localId'])
        : (await _userOf(body)).$1;
    await _store.deleteUser(user);
    return {'kind': 'identitytoolkit#DeleteAccountResponse'};
  }

  // ----------------------------------------------------------------- Tokens

  Future<Map<String, Object?>> _token(Map<String, String> body) async {
    var grantType = body['grant_type'];
    if (grantType != 'refresh_token') throw AuthException.invalidGrantType;
    var token = body['refresh_token'];
    if (token == null || token.isEmpty) {
      throw AuthException.missingRefreshToken;
    }
    var stored =
        await _store.refreshToken(hashToken(token)) ??
        (throw AuthException.invalidRefreshToken);
    var user =
        await _store.user(stored.uid) ?? (throw AuthException.userNotFound);
    if (user.disabled) throw AuthException.userDisabled;
    if (stored.createdAt < user.validSince) throw AuthException.tokenExpired;

    var now = _now();
    user = await _store.updateUser(
      user.uid,
      (u) => u.copyWith(lastRefreshAt: now.millisecondsSinceEpoch),
      revocations: stored.revocations,
      revoked: AuthException.tokenExpired,
    );
    var idToken = _idToken(
      user,
      authTime: stored.authTime,
      signInProvider: stored.signInProvider,
      sessionClaims: stored.claims,
    );
    return {
      'access_token': idToken,
      'expires_in': '${config.idTokenLifetime.inSeconds}',
      'token_type': 'Bearer',
      'refresh_token': token,
      'id_token': idToken,
      'user_id': user.uid,
      'project_id': config.projectId,
    };
  }

  /// New ID and refresh tokens of [user], as sign-in responses have them.
  Future<Map<String, Object?>> _tokens(
    AuthUser user, {
    required int authTime,
    required String signInProvider,
    Map<String, Object?> sessionClaims = const {},
  }) async {
    var refresh = newRefreshToken();
    await _store.saveRefreshToken(
      refresh.hash,
      StoredRefreshToken(
        uid: user.uid,
        createdAt: epochSeconds(_now()),
        authTime: authTime,
        signInProvider: signInProvider,
        claims: sessionClaims,
        revocations: user.revocations,
      ),
    );
    return {
      'idToken': _idToken(
        user,
        authTime: authTime,
        signInProvider: signInProvider,
        sessionClaims: sessionClaims,
      ),
      'refreshToken': refresh.token,
      'expiresIn': '${config.idTokenLifetime.inSeconds}',
      'localId': user.uid,
    };
  }

  String _idToken(
    AuthUser user, {
    required int authTime,
    required String signInProvider,
    Map<String, Object?> sessionClaims = const {},
  }) => idTokens.sign(
    uid: user.uid,
    authTime: authTime,
    signInProvider: signInProvider,
    userClaims: {...user.tokenClaims, ...sessionClaims},
    identities: user.tokenIdentities,
    revocations: user.revocations,
    now: _now(),
  );

  /// The user of the request's `idToken`, and the token's claims.
  Future<(AuthUser, Map<String, Object?>)> _userOf(
    Map<String, Object?> body,
  ) async {
    var token = body['idToken'];
    if (token is! String || token.isEmpty) throw AuthException.missingIdToken;
    var claims = idTokens.verify(token, now: _now());
    var user =
        await _store.user(claims['sub'] as String) ??
        (throw AuthException.userNotFound);
    if ((claims['iat'] as int) < user.validSince ||
        revocationsOf(claims) < user.revocations) {
      throw AuthException.invalidIdToken;
    }
    if (user.disabled) throw AuthException.userDisabled;
    return (user, claims);
  }

  // ----------------------------------------------------------------- Checks

  String _email(Object? email) {
    if (email is! String) throw AuthException.invalidEmail;
    return normalizeEmail(email) ?? (throw AuthException.invalidEmail);
  }

  void _checkPassword(Object? password) {
    if (password is! String || password.isEmpty) {
      throw AuthException.missingPassword;
    }
    var min = config.passwordMinLength;
    if (password.length < min) {
      throw AuthException.weakPassword(
        'Password should be at least $min characters',
      );
    }
    if (utf8.encode(password).length > 4096) {
      throw AuthException.weakPassword('Password should be at most 4096 bytes');
    }
  }

  static String? _optionalString(Map<String, Object?> body, String name) {
    var value = body[name];
    if (value == null) return null;
    if (value is! String) {
      throw AuthException('INVALID_$name'.toUpperCase());
    }
    return value;
  }

  Future<void> _signInLimit(RequestContext req) => _limit(
    'signin:ip:${_ip(req)}',
    config.rateLimits.signInPerIpPerMinute,
    const Duration(minutes: 1),
  );

  Future<void> _limit(String key, int limit, Duration window) async {
    if (await _store.hit(key, window) > limit) {
      throw AuthException.tooManyAttempts;
    }
  }

  String _ip(RequestContext req) {
    if (config.rateLimits.trustForwardedFor) {
      // The header can come more than once: together, they are one list.
      var ips = [
        for (var header in req.headers?['x-forwarded-for'] ?? const <String>[])
          for (var ip in header.split(','))
            if (ip.trim().isNotEmpty) ip.trim(),
      ];
      if (ips.isNotEmpty) {
        return ips[max(0, ips.length - config.rateLimits.trustedProxies)];
      }
    }
    return req.ip;
  }

  /// Whether the request came over HTTPS, as the `X-Forwarded-Proto` of a
  /// proxy in front of the server tells, which `dart:io` reads.
  static bool _isHttps(RequestContext req) =>
      req is HttpRequestContext &&
      req.rawRequest?.requestedUri.scheme == 'https';

  /// Answers CORS for the origins of `auth.allowed_origins`, and returns
  /// whether the request is a preflight, which is answered then.
  bool _cors(RequestContext req, ResponseContext res) {
    var origin = req.headers?.value('origin');
    var allowed = origin != null && config.allowedOrigins.contains(origin);
    if (allowed) {
      res.headers
        ..['access-control-allow-origin'] = origin
        ..['vary'] = 'Origin';
    }
    if (req.method != 'OPTIONS') return false;
    if (allowed) {
      res.headers
        ..['access-control-allow-methods'] = 'POST, OPTIONS'
        ..['access-control-max-age'] = '3600';
      var requested = req.headers?.value('access-control-request-headers');
      if (requested != null) {
        res.headers['access-control-allow-headers'] = requested;
      }
    }
    return true;
  }

  // ---------------------------------------------------------------- Bodies

  Future<String> _bodyText(RequestContext req) async {
    var bytes = <int>[];
    await for (var chunk in req.body ?? const Stream<List<int>>.empty()) {
      bytes.addAll(chunk);
      if (bytes.length > _maxBodyBytes) {
        throw const AuthException(
          'Request payload too large.',
          statusCode: 413,
        );
      }
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw AuthException.invalidJson;
    }
  }

  Future<Map<String, Object?>> _jsonBody(RequestContext req) async {
    var text = await _bodyText(req);
    if (text.trim().isEmpty) return {};
    try {
      var body = jsonDecode(text);
      if (body is Map<String, Object?>) return body;
    } on FormatException {
      // Answered below.
    }
    throw AuthException.invalidJson;
  }

  /// The body of the Secure Token endpoint: form-encoded, as SDKs send it,
  /// or JSON.
  Future<Map<String, String>> _tokenBody(RequestContext req) async {
    var text = await _bodyText(req);
    if (text.trimLeft().startsWith('{')) {
      try {
        var body = jsonDecode(text);
        if (body is Map) {
          return {
            for (var MapEntry(:key, :value) in body.entries) '$key': '$value',
          };
        }
      } on FormatException {
        // Answered below.
      }
      throw AuthException.invalidJson;
    }
    try {
      return Uri.splitQueryString(text);
    } on ArgumentError {
      throw AuthException.invalidJson;
    }
  }

  static Future<void> _send(
    ResponseContext res,
    int statusCode,
    Map<String, Object?> body,
  ) async {
    if (!res.isOpen) return;
    res.statusCode = statusCode;
    res.contentType = MediaType('application', 'json', {'charset': 'utf-8'});
    res.write(jsonEncode(body));
    await res.close();
  }
}
