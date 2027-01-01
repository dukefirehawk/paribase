import 'dart:convert';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:crypto/crypto.dart';
import 'package:jose_plus/jose.dart';

import 'config.dart';
import 'errors.dart';
import 'random.dart';

/// The `aud` of custom tokens, as Firebase's.
const customTokenAudience =
    'https://identitytoolkit.googleapis.com/google.identity.identitytoolkit.v1.IdentityToolkit';

/// Claims that custom claims cannot have, as they are the ID token's own.
const reservedClaims = {
  'acr', 'amr', 'at_hash', 'aud', 'auth_time', 'azp', 'cnf', 'c_hash', //
  'exp', 'firebase', 'iat', 'iss', 'jti', 'nbf', 'nonce', 'sub', //
  'user_id', 'email', 'email_verified', 'name', 'picture', 'phone_number',
};

/// Seconds since the epoch.
int epochSeconds([DateTime? time]) =>
    (time ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;

/// The user's `revocations` when the ID token of [claims] was issued.
int revocationsOf(Map<String, Object?> claims) =>
    ((claims['firebase'] as Map?)?['revocations'] as num?)?.toInt() ?? 0;

/// Signs and verifies ID tokens (see `docs/auth-spec.md`, 3.1).
class IdTokens {
  final List<OpenIdSigningKey> keys;
  final String issuer;
  final String projectId;
  final Duration lifetime;

  late final Map<String, JsonWebKey> _publicKeys = {
    for (var key in keys) key.keyId: JsonWebKey.fromJson(key.publicJwk)!,
  };

  IdTokens({
    required this.keys,
    required this.issuer,
    required this.projectId,
    this.lifetime = const Duration(hours: 1),
  });

  factory IdTokens.of(AuthConfig config) => IdTokens(
    keys: config.signingKeys,
    issuer: config.issuer,
    projectId: config.projectId,
    lifetime: config.idTokenLifetime,
  );

  /// The JSON Web Key Set of the keys, of their public parts.
  Map<String, Object?> get jwks => {
    'keys': [for (var key in keys) key.publicJwk],
  };

  /// A new ID token of the user [uid], who signed in at [authTime] (seconds
  /// since the epoch), with the claims of [userClaims] (email, name, custom
  /// claims…) and [signInProvider].
  String sign({
    required String uid,
    required int authTime,
    required String signInProvider,
    Map<String, Object?> userClaims = const {},
    Map<String, Object?> identities = const {},
    int revocations = 0,
    DateTime? now,
  }) {
    var iat = epochSeconds(now);
    return keys.first.signJwt({
      ...userClaims,
      'iss': issuer,
      'aud': projectId,
      'auth_time': authTime,
      'user_id': uid,
      'sub': uid,
      'iat': iat,
      'exp': iat + lifetime.inSeconds,
      'firebase': {
        'identities': identities,
        'sign_in_provider': signInProvider,
        if (revocations > 0) 'revocations': revocations,
      },
    });
  }

  /// The claims of [token], an ID token of these keys, or throws
  /// [AuthException.invalidIdToken], or [AuthException.tokenExpired] for one
  /// that has expired. It does not check whether the
  /// user's tokens were revoked.
  Map<String, Object?> verify(String token, {DateTime? now}) {
    var jwt = Jwt.parse(token) ?? (throw AuthException.invalidIdToken);
    if (jwt.header['alg'] != 'RS256') throw AuthException.invalidIdToken;
    var key = _publicKeys[jwt.header['kid']];
    if (key == null || !jwt.verifyWith(key, 'RS256')) {
      throw AuthException.invalidIdToken;
    }
    var claims = jwt.claims;
    if (claims['iss'] != issuer ||
        claims['aud'] != projectId ||
        claims['sub'] is! String ||
        (claims['sub'] as String).isEmpty ||
        claims['iat'] is! int ||
        claims['exp'] is! int) {
      throw AuthException.invalidIdToken;
    }
    if (claims['exp'] as int <= epochSeconds(now)) {
      throw AuthException.tokenExpired;
    }
    return claims;
  }
}

/// A refresh token, and the hash it is stored by.
({String token, String hash}) newRefreshToken() {
  var token = randomToken();
  return (token: token, hash: hashToken(token));
}

/// The SHA-256 of [token], in hex, which tokens and codes are stored by, so
/// that a copy of the database does not hold usable tokens.
String hashToken(String token) => sha256.convert(utf8.encode(token)).toString();

/// A verified custom token: the user it signs in, and its claims.
typedef CustomToken = ({String uid, Map<String, Object?> claims});

/// Verifies custom tokens, of the keys of `auth.custom_token_keys` (see
/// `docs/auth-spec.md`, 3.4).
class CustomTokens {
  final Map<String, CustomTokenKey> keys;

  CustomTokens(this.keys);

  CustomToken verify(String token, {DateTime? now}) {
    var jwt = Jwt.parse(token) ?? (throw AuthException.invalidCustomToken);
    var claims = jwt.claims;
    var key = keys[claims['iss']];
    if (key == null) throw AuthException.credentialMismatch;

    var algorithm = jwt.header['alg'];
    var verified = switch ((algorithm, key)) {
      ('HS256', CustomTokenKey(hs256Secret: var secret?)) => jwt.verifyHmac(
        secret,
      ),
      ('RS256', CustomTokenKey(rs256PublicJwk: var jwk?)) => jwt.verifyWith(
        JsonWebKey.fromJson(jwk)!,
        'RS256',
      ),
      _ => false,
    };
    if (!verified) throw AuthException.invalidCustomToken;

    var iat = claims['iat'], exp = claims['exp'], uid = claims['uid'];
    if (claims['aud'] != customTokenAudience ||
        iat is! int ||
        exp is! int ||
        exp - iat > 3600 ||
        exp <= epochSeconds(now) ||
        iat > epochSeconds(now) + 300 ||
        uid is! String ||
        uid.isEmpty ||
        uid.length > 128) {
      throw AuthException.invalidCustomToken;
    }
    var custom = claims['claims'];
    if (custom != null && custom is! Map) {
      throw AuthException.invalidCustomToken;
    }
    var customClaims = Map<String, Object?>.from(custom as Map? ?? const {});
    if (customClaims.keys.any(reservedClaims.contains)) {
      throw AuthException.invalidCustomToken;
    }
    return (uid: uid, claims: customClaims);
  }
}

/// Signs custom tokens with an HS256 [secret], as an app's backend does, for
/// `bin/token.dart` and tests.
String signCustomToken({
  required String iss,
  required List<int> secret,
  required String uid,
  Map<String, Object?> claims = const {},
  Duration lifetime = const Duration(minutes: 5),
  DateTime? now,
}) {
  var iat = epochSeconds(now);
  var header = _base64Url(
    utf8.encode(jsonEncode({'alg': 'HS256', 'typ': 'JWT'})),
  );
  var payload = _base64Url(
    utf8.encode(
      jsonEncode({
        'iss': iss,
        'sub': iss,
        'aud': customTokenAudience,
        'uid': uid,
        if (claims.isNotEmpty) 'claims': claims,
        'iat': iat,
        'exp': iat + lifetime.inSeconds,
      }),
    ),
  );
  var input = '$header.$payload';
  var signature = Hmac(sha256, secret).convert(ascii.encode(input)).bytes;
  return '$input.${_base64Url(signature)}';
}

String _base64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

List<int> _decodeBase64Url(String text) =>
    base64Url.decode(base64Url.normalize(text));

/// A compact JWS, parsed but not verified: [verifyWith] or [verifyHmac]
/// verifies it.
class Jwt {
  final Map<String, Object?> header;
  final Map<String, Object?> claims;
  final String signingInput;
  final List<int> signature;

  Jwt(this.header, this.claims, this.signingInput, this.signature);

  static Jwt? parse(String token) {
    var parts = token.split('.');
    if (parts.length != 3) return null;
    try {
      var header = jsonDecode(utf8.decode(_decodeBase64Url(parts[0])));
      var claims = jsonDecode(utf8.decode(_decodeBase64Url(parts[1])));
      if (header is! Map<String, Object?> || claims is! Map<String, Object?>) {
        return null;
      }
      return Jwt(
        header,
        claims,
        '${parts[0]}.${parts[1]}',
        _decodeBase64Url(parts[2]),
      );
    } on FormatException {
      return null;
    }
  }

  bool verifyWith(JsonWebKey key, String algorithm) {
    try {
      return key.verify(
        ascii.encode(signingInput),
        signature,
        algorithm: algorithm,
      );
    } catch (_) {
      return false;
    }
  }

  bool verifyHmac(List<int> secret) {
    var expected = Hmac(
      sha256,
      secret,
    ).convert(ascii.encode(signingInput)).bytes;
    if (expected.length != signature.length) return false;
    var diff = 0;
    for (var i = 0; i < expected.length; i++) {
      diff |= expected[i] ^ signature[i];
    }
    return diff == 0;
  }
}
