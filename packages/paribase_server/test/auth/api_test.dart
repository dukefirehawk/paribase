import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:paribase_server/src/auth/auth.dart';
import 'package:test/test.dart';

const testDatabase = 'paribase_auth_test';
const apiKey = 'test-api-key';
final customSecret = utf8.encode('c' * 32);
final signingKey = OpenIdSigningKey.generate(keyId: 'test-key');

AuthConfig testConfig({
  Set<String> methods = const {'password', 'anonymous', 'custom_token'},
  RateLimits rateLimits = const RateLimits(
    signInPerIpPerMinute: 1000,
    signUpPerIpPerHour: 1000,
    failedSignInsPerEmailPerHour: 3,
  ),
  bool requireHttps = false,
}) => AuthConfig(
  projectId: 'demo',
  issuer: 'https://auth.example.com',
  apiKeys: {apiKey},
  allowedOrigins: {'https://app.example.com'},
  signingKeys: [signingKey],
  enabledSignInMethods: methods,
  passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
  customTokenKeys: {'backend': CustomTokenKey.hs256(customSecret)},
  rateLimits: rateLimits,
  requireHttps: requireHttps,
);

/// A client of the Auth API, of a clock that tests can move.
class Client {
  final TestClient testClient;
  final AuthApi api;

  Client(this.testClient, this.api);

  Future<http.Response> raw(
    String method,
    Object? body, {
    String? key = apiKey,
    Map<String, String> headers = const {},
  }) => testClient.post(
    Uri.parse(
      '/identitytoolkit.googleapis.com/v1/accounts:$method'
      '${key == null ? '' : '?key=$key'}',
    ),
    headers: {'content-type': 'application/json', ...headers},
    body: body is String ? body : jsonEncode(body),
  );

  /// The response of a successful call.
  Future<Map<String, Object?>> call(String method, Object? body) async {
    var response = await raw(method, body);
    expect(response, hasStatus(200), reason: response.body);
    return jsonDecode(response.body) as Map<String, Object?>;
  }

  /// The error message of a failed call.
  Future<String> error(String method, Object? body) async {
    var response = await raw(method, body);
    expect(response.statusCode, isNot(200), reason: response.body);
    return ((jsonDecode(response.body) as Map)['error'] as Map)['message']
        as String;
  }

  Future<http.Response> refresh(String refreshToken, {String? grantType}) =>
      testClient.post(
        Uri.parse('/securetoken.googleapis.com/v1/token?key=$apiKey'),
        headers: {'content-type': 'application/x-www-form-urlencoded'},
        body:
            'grant_type=${grantType ?? 'refresh_token'}'
            '&refresh_token=${Uri.encodeQueryComponent(refreshToken)}',
      );

  Map<String, Object?> claims(String idToken) =>
      api.idTokens.verify(idToken, now: clock);
}

/// The time of the API in the tests.
DateTime clock = DateTime.now();

void main() async {
  Logger.root.onRecord.listen((record) {
    if (record.level >= Level.SEVERE) {
      print('${record.message} ${record.error} ${record.stackTrace}');
    }
  });
  Connection? connection;
  var r = RethinkDb();
  try {
    connection = await r
        .connect(host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost')
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // Not reachable: the tests are skipped.
  }

  group('Auth API', () {
    late final db = connection!;
    late AuthStore store;
    late Client client;

    Future<Client> clientOf(AuthConfig config, {AuthStore? of}) async {
      var app = Angel();
      var api = AuthApi(config, of, now: () => clock);
      app.fallback(api.handleRequest);
      app.fallback((req, res) => 'next');
      return Client(await connectTo(app), api);
    }

    setUpAll(() async {
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(testDatabase)) {
        await r.dbDrop(testDatabase).run(db);
      }
      store = AuthStore(db, r, database: testDatabase);
      await store.ensureTables();
    });

    tearDownAll(() async {
      await r.dbDrop(testDatabase).run(db);
      db.close();
    });

    setUp(() async {
      clock = DateTime.now();
      for (var table in authTables) {
        await r.db(testDatabase).table('_auth_$table').delete().run(db);
      }
      client = await clientOf(testConfig(), of: store);
    });

    tearDown(() => client.testClient.close());

    Future<Map<String, Object?>> signUp(String email, [String? password]) =>
        client.call('signUp', {
          'email': email,
          'password': password ?? 'secret1',
          'returnSecureToken': true,
        });

    group('requests', () {
      test('need a valid API key', () async {
        for (var key in [null, 'wrong']) {
          var response = await client.raw('signUp', {}, key: key);
          expect(response, hasStatus(400));
          expect(jsonDecode(response.body), {
            'error': {
              'code': 400,
              'message': 'API key not valid. Please pass a valid API key.',
              'errors': [
                {
                  'message': 'API key not valid. Please pass a valid API key.',
                  'domain': 'global',
                  'reason': 'invalid',
                },
              ],
              'status': 'INVALID_ARGUMENT',
            },
          });
        }
        var response = await client.raw(
          'signUp',
          {'returnSecureToken': true},
          key: null,
          headers: {'x-goog-api-key': apiKey},
        );
        expect(response, hasStatus(200));
      });

      test('to other paths are left to the next handlers', () async {
        var response = await client.testClient.get(Uri.parse('/users.json'));
        expect(response.body, '"next"');
      });

      test('of unknown or later methods are refused', () async {
        expect(await client.raw('nothing', {}), hasStatus(404));
        expect(await client.error('sendOobCode', {}), 'OPERATION_NOT_ALLOWED');
        expect(
          await client.testClient.get(
            Uri.parse(
              '/identitytoolkit.googleapis.com/v1/accounts:lookup?key=$apiKey',
            ),
          ),
          hasStatus(404),
        );
      });

      test('with invalid JSON are a 400', () async {
        expect(
          await client.error('signUp', '{oops'),
          'Invalid JSON payload received.',
        );
      });

      test('are answered with CORS for allowed origins', () async {
        var preflight = await client.testClient.send(
          http.Request(
              'OPTIONS',
              Uri.parse('/identitytoolkit.googleapis.com/v1/accounts:signUp'),
            )
            ..headers.addAll({
              'origin': 'https://app.example.com',
              'access-control-request-headers': 'content-type,x-client-version',
            }),
        );
        expect(preflight.statusCode, 204);
        expect(
          preflight.headers['access-control-allow-origin'],
          'https://app.example.com',
        );
        expect(
          preflight.headers['access-control-allow-headers'],
          'content-type,x-client-version',
        );

        var other = await client.raw(
          'signUp',
          {'returnSecureToken': true},
          headers: {'origin': 'https://evil.example.com'},
        );
        expect(other.headers['access-control-allow-origin'], isNull);
      });

      test('need HTTPS when required', () async {
        var https = await clientOf(testConfig(requireHttps: true), of: store);
        expect(await https.raw('signUp', {}), hasStatus(403));
        await https.testClient.close();
      });

      test('without a database are a 503', () async {
        var unavailable = await clientOf(testConfig());
        expect(await unavailable.raw('signUp', {}), hasStatus(503));
        await unavailable.testClient.close();
      });

      test('publish the JSON Web Key Set', () async {
        var response = await client.testClient.get(
          Uri.parse('/.well-known/jwks.json'),
        );
        expect(response, hasStatus(200));
        var keys = (jsonDecode(response.body) as Map)['keys'] as List;
        expect(keys.single, signingKey.publicJwk);
        expect((keys.single as Map).containsKey('d'), isFalse);
      });
    });

    group('signUp', () {
      test('creates an email account, signed in', () async {
        var response = await client.call('signUp', {
          'email': ' Alice@Example.com ',
          'password': 'secret1',
          'displayName': 'Alice',
          'returnSecureToken': true,
        });
        expect(response['kind'], 'identitytoolkit#SignupNewUserResponse');
        expect(response['email'], 'alice@example.com');
        expect(response['displayName'], 'Alice');
        expect(response['expiresIn'], '3600');
        var uid = response['localId'] as String;
        expect(uid, matches(RegExp(r'^[A-Za-z0-9]{28}$')));

        var claims = client.claims(response['idToken'] as String);
        expect(claims['sub'], uid);
        expect(claims['email'], 'alice@example.com');
        expect(claims['email_verified'], false);
        expect(claims['name'], 'Alice');
        expect(claims['firebase'], {
          'identities': {
            'email': ['alice@example.com'],
          },
          'sign_in_provider': 'password',
        });
        expect(response['refreshToken'], isA<String>());
      });

      test('creates an anonymous account', () async {
        var response = await client.call('signUp', {'returnSecureToken': true});
        var claims = client.claims(response['idToken'] as String);
        expect(claims['firebase'], {
          'identities': <String, Object?>{},
          'sign_in_provider': 'anonymous',
        });
        expect(claims.containsKey('email'), isFalse);
      });

      test('refuses an email that has an account, whatever its case', () async {
        await signUp('alice@example.com');
        expect(
          await client.error('signUp', {
            'email': 'ALICE@example.com',
            'password': 'secret1',
          }),
          'EMAIL_EXISTS',
        );
      });

      test('gives an email to one of concurrent sign-ups', () async {
        var responses = await Future.wait([
          for (var i = 0; i < 10; i++)
            client.raw('signUp', {
              'email': 'race@example.com',
              'password': 'secret1',
              'returnSecureToken': true,
            }),
        ]);
        expect(responses.where((r) => r.statusCode == 200), hasLength(1));
        expect(
          responses.where((r) => r.body.contains('EMAIL_EXISTS')),
          hasLength(9),
        );
      });

      test('checks the email and password', () async {
        expect(
          await client.error('signUp', {
            'email': 'nope',
            'password': 'secret1',
          }),
          'INVALID_EMAIL',
        );
        expect(
          await client.error('signUp', {'email': 'a@example.com'}),
          'MISSING_PASSWORD',
        );
        expect(
          await client.error('signUp', {'password': 'secret1'}),
          'MISSING_EMAIL',
        );
        expect(
          await client.error('signUp', {
            'email': 'a@example.com',
            'password': '12345',
          }),
          'WEAK_PASSWORD : Password should be at least 6 characters',
        );
      });

      test('of disabled methods is not allowed', () async {
        var limited = await clientOf(
          testConfig(methods: {'password'}),
          of: store,
        );
        expect(await limited.error('signUp', {}), 'OPERATION_NOT_ALLOWED');
        await limited.testClient.close();
      });

      test('is limited by the IP that the proxies tell', () async {
        Future<int> signUp(Client client, String forwarded) async =>
            (await client.testClient.post(
              Uri.parse(
                '/identitytoolkit.googleapis.com/v1/accounts:signUp'
                '?key=$apiKey',
              ),
              headers: {'x-forwarded-for': forwarded},
              body: '{}',
            )).statusCode;

        for (var (proxies, behind) in [(1, ''), (2, ', 10.0.0.1')]) {
          await r.db(testDatabase).table('_auth_rate_limits').delete().run(db);
          var limited = await clientOf(
            testConfig(
              rateLimits: RateLimits(
                signUpPerIpPerHour: 1,
                trustForwardedFor: true,
                trustedProxies: proxies,
              ),
            ),
            of: store,
          );
          expect(await signUp(limited, '1.1.1.1$behind'), 200);
          // What the client sends itself comes first, and does not count.
          expect(await signUp(limited, '9.9.9.9, 1.1.1.1$behind'), 400);
          expect(await signUp(limited, '2.2.2.2$behind'), 200);
          await limited.testClient.close();
        }
      });

      test('is limited by IP', () async {
        var limited = await clientOf(
          testConfig(rateLimits: const RateLimits(signUpPerIpPerHour: 2)),
          of: store,
        );
        await limited.call('signUp', {});
        await limited.call('signUp', {});
        expect(
          await limited.error('signUp', {}),
          'TOO_MANY_ATTEMPTS_TRY_LATER',
        );
        await limited.testClient.close();
      });
    });

    test('signUp with an ID token links an email and password', () async {
      var anonymous = await client.call('signUp', {'returnSecureToken': true});
      var response = await client.call('signUp', {
        'idToken': anonymous['idToken'],
        'email': 'alice@example.com',
        'password': 'secret1',
        'returnSecureToken': true,
      });
      expect(response['localId'], anonymous['localId']);
      var signedIn = await client.call('signInWithPassword', {
        'email': 'alice@example.com',
        'password': 'secret1',
      });
      expect(signedIn['localId'], anonymous['localId']);
      expect(
        await client.error('signUp', {
          'idToken': response['idToken'],
          'email': 'other@example.com',
          'password': 'secret1',
        }),
        'PROVIDER_ALREADY_LINKED',
      );
    });

    group('signInWithPassword', () {
      test('signs in', () async {
        var uid = (await signUp('alice@example.com'))['localId'];
        var response = await client.call('signInWithPassword', {
          'email': 'Alice@example.com',
          'password': 'secret1',
          'returnSecureToken': true,
        });
        expect(response['kind'], 'identitytoolkit#VerifyPasswordResponse');
        expect(response['localId'], uid);
        expect(response['registered'], true);
        expect(client.claims(response['idToken'] as String)['sub'], uid);
      });

      test('does not tell which emails have accounts', () async {
        await signUp('alice@example.com');
        expect(
          await client.error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'wrong1',
          }),
          'INVALID_LOGIN_CREDENTIALS',
        );
        expect(
          await client.error('signInWithPassword', {
            'email': 'nobody@example.com',
            'password': 'secret1',
          }),
          'INVALID_LOGIN_CREDENTIALS',
        );
      });

      test('locks an email after failed sign-ins', () async {
        await signUp('alice@example.com');
        for (var i = 0; i < 3; i++) {
          await client.error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'wrong1',
          });
        }
        expect(
          await client.error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'secret1',
          }),
          'TOO_MANY_ATTEMPTS_TRY_LATER',
        );
      });

      test('refuses disabled users', () async {
        var uid = (await signUp('alice@example.com'))['localId'] as String;
        await store.updateUser(uid, (u) => u.copyWith(disabled: true));
        expect(
          await client.error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'secret1',
          }),
          'USER_DISABLED',
        );
      });
    });

    group('signInWithCustomToken', () {
      String custom(String uid, [Map<String, Object?> claims = const {}]) =>
          signCustomToken(
            iss: 'backend',
            secret: customSecret,
            uid: uid,
            claims: claims,
            now: clock,
          );

      test('signs in, creating the user once', () async {
        var response = await client.call('signInWithCustomToken', {
          'token': custom('alice', {'role': 'editor'}),
          'returnSecureToken': true,
        });
        expect(response['isNewUser'], true);
        var claims = client.claims(response['idToken'] as String);
        expect(claims['sub'], 'alice');
        expect(claims['role'], 'editor');
        expect((claims['firebase'] as Map)['sign_in_provider'], 'custom');

        response = await client.call('signInWithCustomToken', {
          'token': custom('alice'),
          'returnSecureToken': true,
        });
        expect(response['isNewUser'], false);
        expect(client.claims(response['idToken'] as String)['role'], isNull);
      });

      test('refuses invalid tokens', () async {
        expect(
          await client.error('signInWithCustomToken', {
            'token': signCustomToken(
              iss: 'backend',
              secret: utf8.encode('x' * 32),
              uid: 'alice',
              now: clock,
            ),
          }),
          'INVALID_CUSTOM_TOKEN',
        );
        expect(
          await client.error('signInWithCustomToken', {
            'token': signCustomToken(
              iss: 'unknown',
              secret: customSecret,
              uid: 'alice',
              now: clock,
            ),
          }),
          'CREDENTIAL_MISMATCH',
        );
      });
    });

    group('token refresh', () {
      test('gives a new ID token of the same sign-in', () async {
        var response = await client.call('signInWithCustomToken', {
          'token': signCustomToken(
            iss: 'backend',
            secret: customSecret,
            uid: 'alice',
            claims: {'role': 'editor'},
            now: clock,
          ),
          'returnSecureToken': true,
        });
        var first = client.claims(response['idToken'] as String);
        clock = clock.add(const Duration(minutes: 30));

        var refreshed = await client.refresh(
          response['refreshToken'] as String,
        );
        expect(refreshed, hasStatus(200));
        var body = jsonDecode(refreshed.body) as Map;
        expect(body['refresh_token'], response['refreshToken']);
        expect(body['token_type'], 'Bearer');
        expect(body['user_id'], 'alice');
        expect(body['project_id'], 'demo');
        expect(body['expires_in'], '3600');
        expect(body['access_token'], body['id_token']);
        var claims = client.claims(body['id_token'] as String);
        expect(claims['auth_time'], first['auth_time']);
        expect(claims['iat'], greaterThan(first['iat'] as int));
        expect(claims['role'], 'editor');
        expect((claims['firebase'] as Map)['sign_in_provider'], 'custom');
      });

      test('refuses invalid requests', () async {
        Future<String> error(http.Response response) async =>
            ((jsonDecode(response.body) as Map)['error'] as Map)['message']
                as String;
        expect(
          await error(await client.refresh('nonsense')),
          'INVALID_REFRESH_TOKEN',
        );
        expect(await error(await client.refresh('')), 'MISSING_REFRESH_TOKEN');
        expect(
          await error(await client.refresh('x', grantType: 'password')),
          'INVALID_GRANT_TYPE',
        );
      });
    });

    group('lookup', () {
      test('returns the user of an ID token', () async {
        var signedUp = await client.call('signUp', {
          'email': 'alice@example.com',
          'password': 'secret1',
          'displayName': 'Alice',
          'returnSecureToken': true,
        });
        var response = await client.call('lookup', {
          'idToken': signedUp['idToken'],
        });
        expect(response['kind'], 'identitytoolkit#GetAccountInfoResponse');
        var user = (response['users'] as List).single as Map;
        expect(user['localId'], signedUp['localId']);
        expect(user['email'], 'alice@example.com');
        expect(user['emailVerified'], false);
        expect(user['displayName'], 'Alice');
        expect(user['disabled'], false);
        expect(user['createdAt'], isA<String>());
        expect(user['validSince'], isA<String>());
        expect(user['providerUserInfo'], [
          {
            'providerId': 'password',
            'email': 'alice@example.com',
            'federatedId': 'alice@example.com',
            'rawId': 'alice@example.com',
            'displayName': 'Alice',
          },
        ]);
        expect(user.containsKey('passwordHash'), isFalse);
      });

      test('refuses invalid tokens', () async {
        expect(
          await client.error('lookup', {'idToken': 'x'}),
          'INVALID_ID_TOKEN',
        );
        expect(await client.error('lookup', {}), 'MISSING_ID_TOKEN');
      });
    });

    group('update', () {
      test('changes the profile', () async {
        var signedUp = await signUp('alice@example.com');
        var response = await client.call('update', {
          'idToken': signedUp['idToken'],
          'displayName': 'Alice',
          'photoUrl': 'https://example.com/a.png',
        });
        expect(response['kind'], 'identitytoolkit#SetAccountInfoResponse');
        expect(response['displayName'], 'Alice');
        response = await client.call('update', {
          'idToken': signedUp['idToken'],
          'deleteAttribute': ['PHOTO_URL'],
        });
        expect(response.containsKey('photoUrl'), isFalse);
        expect(response['displayName'], 'Alice');
      });

      test('a change of password revokes the other sessions', () async {
        var signedUp = await signUp('alice@example.com');
        clock = clock.add(const Duration(seconds: 5));
        var response = await client.call('update', {
          'idToken': signedUp['idToken'],
          'password': 'secret2',
          'returnSecureToken': true,
        });
        // The new tokens work.
        await client.call('lookup', {'idToken': response['idToken']});
        expect(
          await client.refresh(response['refreshToken'] as String),
          hasStatus(200),
        );
        // The old ones do not.
        expect(
          await client.error('lookup', {'idToken': signedUp['idToken']}),
          'INVALID_ID_TOKEN',
        );
        var old = await client.refresh(signedUp['refreshToken'] as String);
        expect(old.body, contains('INVALID_REFRESH_TOKEN'));
        // Nor the old password.
        expect(
          await client.error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'secret1',
          }),
          'INVALID_LOGIN_CREDENTIALS',
        );
        await client.call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret2',
        });
      });

      test('a change of email frees the old one', () async {
        var signedUp = await signUp('alice@example.com');
        await signUp('bob@example.com');
        expect(
          await client.error('update', {
            'idToken': signedUp['idToken'],
            'email': 'bob@example.com',
          }),
          'EMAIL_EXISTS',
        );
        var response = await client.call('update', {
          'idToken': signedUp['idToken'],
          'email': 'alicia@example.com',
          'returnSecureToken': true,
        });
        expect(response['email'], 'alicia@example.com');
        expect(response['emailVerified'], false);
        await client.call('signInWithPassword', {
          'email': 'alicia@example.com',
          'password': 'secret1',
        });
        // Another account can have the old email now.
        await signUp('alice@example.com');
      });

      test('links an anonymous account to an email and password', () async {
        var anonymous = await client.call('signUp', {
          'returnSecureToken': true,
        });
        var response = await client.call('update', {
          'idToken': anonymous['idToken'],
          'email': 'alice@example.com',
          'password': 'secret1',
          'returnSecureToken': true,
        });
        expect(response['localId'], anonymous['localId']);
        expect(
          (client.claims(response['idToken'] as String)['firebase']
              as Map)['sign_in_provider'],
          'password',
        );
        var signedIn = await client.call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret1',
        });
        expect(signedIn['localId'], anonymous['localId']);
      });
    });

    group('delete', () {
      test('deletes the user, its email and its tokens', () async {
        var signedUp = await signUp('alice@example.com');
        expect(
          (await client.call('delete', {
            'idToken': signedUp['idToken'],
          }))['kind'],
          'identitytoolkit#DeleteAccountResponse',
        );
        expect(
          await client.error('lookup', {'idToken': signedUp['idToken']}),
          'USER_NOT_FOUND',
        );
        var refreshed = await client.refresh(
          signedUp['refreshToken'] as String,
        );
        expect(refreshed.body, contains('INVALID_REFRESH_TOKEN'));
        await signUp('alice@example.com');
      });
    });

    test('createAuthUri does not tell which emails have accounts', () async {
      await signUp('alice@example.com');
      for (var email in ['alice@example.com', 'nobody@example.com']) {
        var response = await client.call('createAuthUri', {
          'identifier': email,
          'continueUri': 'https://app.example.com',
        });
        expect(response['registered'], false);
        expect(response['signinMethods'], isEmpty);
      }
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
