import 'dart:convert';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:senangin_server/src/auth/auth.dart';
import 'package:senangin_server/src/auth/passwords.dart';
import 'package:test/test.dart';

Matcher throwsAuth(String message) =>
    throwsA(isA<AuthException>().having((e) => e.message, 'message', message));

void main() {
  var key = OpenIdSigningKey.generate(keyId: 'k1');
  var other = OpenIdSigningKey.generate(keyId: 'k2');
  var now = DateTime.utc(2026, 11, 29, 12);
  var tokens = IdTokens(
    keys: [key],
    issuer: 'https://auth.example.com',
    projectId: 'demo',
  );

  group('IdTokens', () {
    test('signs tokens that it verifies', () {
      var token = tokens.sign(
        uid: 'alice',
        authTime: 100,
        signInProvider: 'password',
        userClaims: {'email': 'a@example.com', 'role': 'editor'},
        identities: {
          'email': ['a@example.com'],
        },
        now: now,
      );
      expect(
        jsonDecode(
          utf8.decode(
            base64Url.decode(base64Url.normalize(token.split('.')[0])),
          ),
        ),
        {'alg': 'RS256', 'kid': 'k1', 'typ': 'JWT'},
      );
      var claims = tokens.verify(token, now: now);
      expect(claims, {
        'email': 'a@example.com',
        'role': 'editor',
        'iss': 'https://auth.example.com',
        'aud': 'demo',
        'auth_time': 100,
        'user_id': 'alice',
        'sub': 'alice',
        'iat': epochSeconds(now),
        'exp': epochSeconds(now) + 3600,
        'firebase': {
          'identities': {
            'email': ['a@example.com'],
          },
          'sign_in_provider': 'password',
        },
      });
    });

    test('rejects tokens that are not its own', () {
      String sign(IdTokens issuer) => issuer.sign(
        uid: 'alice',
        authTime: 1,
        signInProvider: 'password',
        now: now,
      );
      expect(
        () => tokens.verify(
          sign(
            IdTokens(keys: [other], issuer: tokens.issuer, projectId: 'demo'),
          ),
          now: now,
        ),
        throwsAuth('INVALID_ID_TOKEN'),
      );
      expect(
        () => tokens.verify(
          sign(
            IdTokens(keys: [key], issuer: 'https://evil', projectId: 'demo'),
          ),
          now: now,
        ),
        throwsAuth('INVALID_ID_TOKEN'),
      );
      expect(
        () => tokens.verify(
          sign(IdTokens(keys: [key], issuer: tokens.issuer, projectId: 'x')),
          now: now,
        ),
        throwsAuth('INVALID_ID_TOKEN'),
      );
      var token = sign(tokens);
      var parts = token.split('.');
      var forged = base64Url
          .encode(
            utf8.encode(jsonEncode({'sub': 'mallory', 'iss': tokens.issuer})),
          )
          .replaceAll('=', '');
      expect(
        () => tokens.verify('${parts[0]}.$forged.${parts[2]}', now: now),
        throwsAuth('INVALID_ID_TOKEN'),
      );
      expect(
        () => tokens.verify('nonsense', now: now),
        throwsAuth('INVALID_ID_TOKEN'),
      );
    });

    test('rejects expired tokens', () {
      var token = tokens.sign(
        uid: 'alice',
        authTime: 1,
        signInProvider: 'password',
        now: now,
      );
      expect(
        () => tokens.verify(token, now: now.add(const Duration(hours: 1))),
        throwsAuth('TOKEN_EXPIRED'),
      );
    });

    test('verifies with every key, and publishes their public parts', () {
      var rotated = IdTokens(
        keys: [other, key],
        issuer: tokens.issuer,
        projectId: 'demo',
      );
      var old = tokens.sign(
        uid: 'alice',
        authTime: 1,
        signInProvider: 'password',
        now: now,
      );
      expect(rotated.verify(old, now: now)['sub'], 'alice');
      var keys = rotated.jwks['keys'] as List;
      expect(keys.map((k) => (k as Map)['kid']), ['k2', 'k1']);
      expect(keys.every((k) => !(k as Map).containsKey('d')), isTrue);
    });
  });

  group('CustomTokens', () {
    var secret = utf8.encode('s' * 32);
    var custom = CustomTokens({'backend': CustomTokenKey.hs256(secret)});

    test('verifies tokens of its keys', () {
      var token = signCustomToken(
        iss: 'backend',
        secret: secret,
        uid: 'alice',
        claims: {'role': 'editor'},
        now: now,
      );
      var verified = custom.verify(token, now: now);
      expect(verified.uid, 'alice');
      expect(verified.claims, {'role': 'editor'});
    });

    test('rejects other tokens', () {
      expect(
        () => custom.verify(
          signCustomToken(iss: 'other', secret: secret, uid: 'a', now: now),
          now: now,
        ),
        throwsAuth('CREDENTIAL_MISMATCH'),
      );
      expect(
        () => custom.verify(
          signCustomToken(
            iss: 'backend',
            secret: utf8.encode('x' * 32),
            uid: 'a',
            now: now,
          ),
          now: now,
        ),
        throwsAuth('INVALID_CUSTOM_TOKEN'),
      );
      expect(
        () => custom.verify(
          signCustomToken(iss: 'backend', secret: secret, uid: 'a', now: now),
          now: now.add(const Duration(minutes: 10)),
        ),
        throwsAuth('INVALID_CUSTOM_TOKEN'),
      );
      expect(
        () => custom.verify(
          signCustomToken(
            iss: 'backend',
            secret: secret,
            uid: 'a',
            lifetime: const Duration(hours: 2),
            now: now,
          ),
          now: now,
        ),
        throwsAuth('INVALID_CUSTOM_TOKEN'),
      );
      expect(
        () => custom.verify(
          signCustomToken(
            iss: 'backend',
            secret: secret,
            uid: 'a',
            claims: {'sub': 'mallory'},
            now: now,
          ),
          now: now,
        ),
        throwsAuth('INVALID_CUSTOM_TOKEN'),
      );
    });
  });

  group('passwords', () {
    const fast = Argon2Security('test', m: 64, t: 1, p: 1);

    test('are hashed with Argon2id, and verified', () async {
      var hash = await hashPassword('correct horse', security: fast);
      expect(hash, startsWith(r'$argon2id$v=19$m=64,t=1,p=1$'));
      expect(await verifyPassword(hash, 'correct horse'), isTrue);
      expect(await verifyPassword(hash, 'wrong horse'), isFalse);
      expect(await verifyPassword('not a hash', 'x'), isFalse);
      expect(
        await hashPassword('correct horse', security: fast),
        isNot(hash),
        reason: 'salted',
      );
    });

    test('hashed with weaker parameters are hashed again', () async {
      var hash = await hashPassword('x', security: fast);
      expect(needsRehash(hash, security: fast), isFalse);
      expect(needsRehash(hash), isTrue);
    });
  });

  test('normalizeEmail', () {
    expect(normalizeEmail(' Alice@Example.COM '), 'alice@example.com');
    expect(normalizeEmail('nope'), isNull);
    expect(normalizeEmail('a b@example.com'), isNull);
  });

  test('errors have Google\'s format', () {
    expect(AuthException.emailExists.toJson(), {
      'error': {
        'code': 400,
        'message': 'EMAIL_EXISTS',
        'errors': [
          {'message': 'EMAIL_EXISTS', 'domain': 'global', 'reason': 'invalid'},
        ],
      },
    });
    expect(
      (AuthException.invalidApiKey.toJson()['error'] as Map)['status'],
      'INVALID_ARGUMENT',
    );
  });
}
