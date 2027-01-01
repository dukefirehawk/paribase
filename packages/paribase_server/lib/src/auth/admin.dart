part of 'handler.dart';

/// The largest custom claims of a user, as JSON, as Firebase's limit.
const _maxClaimsLength = 1000;

/// The fields of `accounts:update` that only admin requests can have.
const _adminFields = {
  'disableUser',
  'customAttributes',
  'validSince',
  'emailVerified',
};

/// The admin endpoints of `docs/auth-spec.md`, 5.12: requests with an admin
/// key, which name users by `localId`.
extension _Admin on AuthApi {
  /// Whether [req] has an admin key. Throws a `401` for an `Authorization`
  /// header that is not one.
  bool _isAdmin(RequestContext req) {
    var header = req.headers?.value('authorization');
    if (header == null) return false;
    if (header.toLowerCase().startsWith('bearer ')) {
      var key = header.substring(7).trim();
      if (config.adminKeys.any((admin) => constantTimeEquals(admin, key))) {
        return true;
      }
    }
    throw AuthException.invalidCredentials;
  }

  Future<AuthUser> _adminUser(Object? localId) async {
    if (localId is! String || localId.isEmpty) {
      throw const AuthException('MISSING_LOCAL_ID');
    }
    return await _store.user(localId) ?? (throw AuthException.userNotFound);
  }

  /// `accounts:signUp` of an admin: creates a user of the fields given,
  /// whatever sign-in methods are enabled, without signing it in.
  Future<Map<String, Object?>> _adminCreate(Map<String, Object?> body) async {
    var uid = body['localId'];
    if (uid != null &&
        (uid is! String ||
            uid.isEmpty ||
            uid.length > 128 ||
            uid.contains('/'))) {
      throw const AuthException('INVALID_LOCAL_ID');
    }
    var email = body['email'] == null ? null : _email(body['email']);
    var password = body['password'];
    if (password != null) _checkPassword(password);
    var hash = password == null
        ? null
        : await hashPassword(
            password as String,
            security: config.passwordSecurity,
          );
    var now = _now();
    AuthUser? user;
    for (var attempt = 0; user == null && attempt < 3; attempt++) {
      user = await _store.createUser(
        AuthUser(
          uid: uid as String? ?? newUid(),
          email: email,
          passwordHash: hash,
          displayName: AuthApi._optionalString(body, 'displayName'),
          photoUrl: AuthApi._optionalString(body, 'photoUrl'),
          emailVerified: body['emailVerified'] == true,
          disabled: body['disabled'] == true,
          provider: email != null ? 'password' : 'anonymous',
          validSince: epochSeconds(now),
          createdAt: now.millisecondsSinceEpoch,
          passwordUpdatedAt: hash == null ? null : now.millisecondsSinceEpoch,
        ),
      );
      if (user == null && uid != null) {
        throw const AuthException('DUPLICATE_LOCAL_ID');
      }
    }
    if (user == null) throw AuthException.internalError;
    return {
      'kind': 'identitytoolkit#SignupNewUserResponse',
      'localId': user.uid,
      'email': ?user.email,
      'displayName': ?user.displayName,
    };
  }

  /// `accounts:lookup` of an admin: the users of `localId` and `email`, lists
  /// of up to 100 each. Users that do not exist are left out.
  Future<Map<String, Object?>> _adminLookup(Map<String, Object?> body) async {
    List<String> list(String name) {
      var value = body[name];
      if (value == null) return const [];
      var values = value is List ? value : [value];
      if (values.length > 100 || values.any((v) => v is! String)) {
        throw AuthException('INVALID_${name.toUpperCase()}');
      }
      return values.cast<String>();
    }

    var users = <String, AuthUser>{};
    for (var uid in list('localId')) {
      var user = await _store.user(uid);
      if (user != null) users[user.uid] = user;
    }
    for (var email in list('email')) {
      var normalized = normalizeEmail(email);
      var user = normalized == null
          ? null
          : await _store.userByEmail(normalized);
      if (user != null) users[user.uid] = user;
    }
    return {
      'kind': 'identitytoolkit#GetAccountInfoResponse',
      if (users.isNotEmpty)
        'users': [for (var user in users.values) user.toLookupJson()],
    };
  }

  /// `accounts:batchGet`: the users in the order of their uids, a page of
  /// `maxResults` (default and most 1000) at a time.
  Future<Map<String, Object?>> _batchGet(Map<String, Object?> body) async {
    var max = body['maxResults'];
    var limit = max == null ? 1000 : int.tryParse('$max');
    if (limit == null || limit < 1 || limit > 1000) {
      throw const AuthException('INVALID_MAX_RESULTS');
    }
    var after = body['nextPageToken'] as String?;
    if (after != null && after.isEmpty) after = null;
    var users = await _store.listUsers(after: after, limit: limit);
    return {
      'kind': 'identitytoolkit#DownloadAccountResponse',
      'users': [for (var user in users) user.toLookupJson()],
      if (users.length == limit) 'nextPageToken': users.last.uid,
    };
  }

  /// The custom claims of a `customAttributes`, a JSON string of an object.
  Map<String, Object?> _customClaims(Object? value) {
    if (value is! String) throw const AuthException('INVALID_CLAIMS');
    if (value.length > _maxClaimsLength) {
      throw const AuthException('CLAIMS_TOO_LARGE');
    }
    Object? claims;
    try {
      claims = jsonDecode(value);
    } on FormatException {
      throw const AuthException('INVALID_CLAIMS');
    }
    if (claims is! Map<String, Object?>) {
      throw const AuthException('INVALID_CLAIMS');
    }
    for (var name in claims.keys) {
      if (reservedClaims.contains(name)) {
        throw AuthException('FORBIDDEN_CLAIM : $name');
      }
    }
    return claims;
  }

  /// `sendOobCode` of an admin with `returnOobLink: true`: the link of a new
  /// code, returned rather than sent, as the Admin SDKs'
  /// `generatePasswordResetLink` and others make. Users are named by
  /// `email`.
  Future<Map<String, Object?>> _adminOobLink(Map<String, Object?> body) async {
    var type = body['requestType'];
    var continueUrl = _continueUrl(body['continueUrl']);
    var email = _email(body['email']);
    var apiKey = config.apiKeys.first;
    String link;
    switch (type) {
      case 'PASSWORD_RESET':
      case 'VERIFY_EMAIL':
        var user =
            await _store.userByEmail(email) ??
            (throw const AuthException('EMAIL_NOT_FOUND'));
        link = await _issueCode(
          type as String,
          uid: user.uid,
          revocations: user.revocations,
          email: email,
          sendTo: email,
          apiKey: apiKey,
          continueUrl: continueUrl,
          send: false,
        );
      case 'VERIFY_AND_CHANGE_EMAIL':
        var user =
            await _store.userByEmail(email) ??
            (throw const AuthException('EMAIL_NOT_FOUND'));
        var newEmail = _email(body['newEmail']);
        var owner = await _store.userByEmail(newEmail);
        if (owner != null && owner.uid != user.uid) {
          throw AuthException.emailExists;
        }
        link = await _issueCode(
          type as String,
          uid: user.uid,
          revocations: user.revocations,
          email: email,
          newEmail: newEmail,
          sendTo: newEmail,
          apiKey: apiKey,
          continueUrl: continueUrl,
          send: false,
        );
      case 'EMAIL_SIGNIN':
        if (continueUrl == null) {
          throw const AuthException('MISSING_CONTINUE_URI');
        }
        link = await _issueCode(
          type as String,
          email: email,
          sendTo: email,
          apiKey: apiKey,
          continueUrl: continueUrl,
          send: false,
        );
      default:
        throw const AuthException('INVALID_REQ_TYPE');
    }
    return {
      'kind': 'identitytoolkit#GetOobConfirmationCodeResponse',
      'email': email,
      'oobLink': link,
    };
  }
}
