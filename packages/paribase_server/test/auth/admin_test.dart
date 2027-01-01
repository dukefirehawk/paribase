import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:http/http.dart' as http;
import 'package:paribase_server/src/auth/auth.dart';
import 'package:test/test.dart';

const testDatabase = 'paribase_auth_admin_test';
const apiKey = 'test-api-key';
const adminKey = 'test-admin-key-of-at-least-32-bytes!';
final signingKey = OpenIdSigningKey.generate(keyId: 'test-key');

DateTime clock = DateTime.now();

void main() async {
  Connection? connection;
  var r = RethinkDb();
  try {
    connection = await r
        .connect(host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost')
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // Not reachable: the tests are skipped.
  }

  group('admin requests', () {
    late final db = connection!;
    late AuthStore store;
    late AuthApi api;
    late TestClient client;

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
      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'https://auth.example.com',
        apiKeys: {apiKey},
        allowedOrigins: {'https://app.example.com'},
        signingKeys: [signingKey],
        passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
        adminKeys: {adminKey},
      );
      api = AuthApi(config, store, now: () => clock);
      var app = Angel();
      app.fallback(api.handleRequest);
      client = await connectTo(app);
    });

    tearDown(() => client.close());

    /// A call of [method], as an admin unless [admin] is false.
    Future<http.Response> raw(
      String method,
      Object? body, {
      bool admin = true,
      String? authorization,
      String path = '',
    }) => client.post(
      Uri.parse(
        '/identitytoolkit.googleapis.com/v1/${path}accounts:$method'
        '${admin ? '' : '?key=$apiKey'}',
      ),
      headers: {
        'authorization':
            ?(authorization ?? (admin ? 'Bearer $adminKey' : null)),
      },
      body: jsonEncode(body),
    );

    Future<Map<String, Object?>> call(
      String method,
      Object? body, {
      bool admin = true,
      String path = '',
    }) async {
      var response = await raw(method, body, admin: admin, path: path);
      expect(response, hasStatus(200), reason: response.body);
      return jsonDecode(response.body) as Map<String, Object?>;
    }

    Future<String> error(
      String method,
      Object? body, {
      bool admin = true,
    }) async {
      var response = await raw(method, body, admin: admin);
      expect(response.statusCode, isNot(200), reason: response.body);
      return ((jsonDecode(response.body) as Map)['error'] as Map)['message']
          as String;
    }

    Future<Map<String, Object?>> signUp(String email) => call('signUp', {
      'email': email,
      'password': 'secret1',
      'returnSecureToken': true,
    }, admin: false);

    Future<http.Response> refresh(String token) => client.post(
      Uri.parse('/securetoken.googleapis.com/v1/token?key=$apiKey'),
      headers: {'content-type': 'application/x-www-form-urlencoded'},
      body: 'grant_type=refresh_token&refresh_token=$token',
    );

    group('authentication', () {
      test('an admin key needs no API key', () async {
        expect((await call('batchGet', {}))['users'], isEmpty);
      });

      test('another Authorization is a 401', () async {
        var response = await raw('batchGet', {}, authorization: 'Bearer wrong');
        expect(response, hasStatus(401));
        expect(
          ((jsonDecode(response.body) as Map)['error'] as Map)['status'],
          'UNAUTHENTICATED',
        );
      });

      test('without one, admin calls and fields are refused', () async {
        expect(
          await error('batchGet', {}, admin: false),
          'INSUFFICIENT_PERMISSION',
        );
        var user = await signUp('alice@example.com');
        for (var field in [
          {'customAttributes': '{"admin": true}'},
          {'disableUser': false},
          {'emailVerified': true},
          {'validSince': '0'},
        ]) {
          expect(
            await error('update', {
              'idToken': user['idToken'],
              ...field,
            }, admin: false),
            'INSUFFICIENT_PERMISSION',
            reason: '$field',
          );
        }
        var response = await raw(
          'batchGet',
          {},
          admin: false,
          path: 'projects/demo/',
        );
        expect(response, hasStatus(403));
      });
    });

    group('signUp', () {
      test('creates users of the fields given, without signing in', () async {
        var response = await call('signUp', {
          'localId': 'alice',
          'email': 'Alice@example.com',
          'password': 'secret1',
          'displayName': 'Alice',
          'emailVerified': true,
        });
        expect(response, {
          'kind': 'identitytoolkit#SignupNewUserResponse',
          'localId': 'alice',
          'email': 'alice@example.com',
          'displayName': 'Alice',
        });
        var signedIn = await call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret1',
          'returnSecureToken': true,
        }, admin: false);
        expect(
          api.idTokens.verify(
            signedIn['idToken'] as String,
            now: clock,
          )['email_verified'],
          true,
        );

        expect(
          await error('signUp', {'localId': 'alice'}),
          'DUPLICATE_LOCAL_ID',
        );
        // Created again with the same email, as by an import run twice, the
        // user keeps the email.
        expect(
          await error('signUp', {
            'localId': 'alice',
            'email': 'alice@example.com',
          }),
          'DUPLICATE_LOCAL_ID',
        );
        expect((await store.userByEmail('alice@example.com'))?.uid, 'alice');
        expect(
          await error('signUp', {'email': 'alice@example.com'}),
          'EMAIL_EXISTS',
        );
        var generated = await call('signUp', {'email': 'bob@example.com'});
        expect(generated['localId'], matches(RegExp(r'^[A-Za-z0-9]{28}$')));
      });
    });

    test('lookup by localId and email', () async {
      await call('signUp', {'localId': 'a', 'email': 'a@example.com'});
      await call('signUp', {'localId': 'b', 'email': 'b@example.com'});
      var response = await call('lookup', {
        'localId': ['a', 'missing'],
        'email': ['B@example.com'],
      });
      expect(
        [for (var user in response['users'] as List) (user as Map)['localId']],
        ['a', 'b'],
      );
      expect(
        await call('lookup', {
          'localId': ['missing'],
        }),
        {'kind': 'identitytoolkit#GetAccountInfoResponse'},
      );
    });

    group('update', () {
      test('sets custom claims, in the tokens of the next refresh', () async {
        var user = await signUp('alice@example.com');
        var response = await call('update', {
          'localId': user['localId'],
          'customAttributes': '{"role": "editor", "level": 3}',
        });
        expect(response['customAttributes'], '{"role":"editor","level":3}');
        var refreshed = await refresh(user['refreshToken'] as String);
        var idToken = (jsonDecode(refreshed.body) as Map)['id_token'] as String;
        var claims = api.idTokens.verify(idToken, now: clock);
        expect(claims['role'], 'editor');
        expect(claims['level'], 3);

        await call('update', {
          'localId': user['localId'],
          'customAttributes': '{}',
        });
        refreshed = await refresh(user['refreshToken'] as String);
        idToken = (jsonDecode(refreshed.body) as Map)['id_token'] as String;
        expect(
          api.idTokens.verify(idToken, now: clock).containsKey('role'),
          isFalse,
        );
      });

      test('refuses invalid custom claims', () async {
        var uid = (await signUp('alice@example.com'))['localId'];
        expect(
          await error('update', {
            'localId': uid,
            'customAttributes': '{"sub": "x"}',
          }),
          'FORBIDDEN_CLAIM : sub',
        );
        expect(
          await error('update', {'localId': uid, 'customAttributes': '[1]'}),
          'INVALID_CLAIMS',
        );
        expect(
          await error('update', {
            'localId': uid,
            'customAttributes': jsonEncode({'x': 'y' * 1000}),
          }),
          'CLAIMS_TOO_LARGE',
        );
      });

      test('disabling a user stops its tokens at once', () async {
        var user = await signUp('alice@example.com');
        clock = clock.add(const Duration(seconds: 5));
        var response = await call('update', {
          'localId': user['localId'],
          'disableUser': true,
        });
        expect(response['disabled'], true);
        expect(
          await error('lookup', {'idToken': user['idToken']}, admin: false),
          'INVALID_ID_TOKEN',
        );
        expect(
          (await refresh(user['refreshToken'] as String)).body,
          contains('INVALID_REFRESH_TOKEN'),
        );
        expect(
          await error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'secret1',
          }, admin: false),
          'USER_DISABLED',
        );

        await call('update', {
          'localId': user['localId'],
          'disableUser': false,
        });
        await call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret1',
        }, admin: false);
      });

      test('validSince revokes the tokens issued before', () async {
        var user = await signUp('alice@example.com');
        clock = clock.add(const Duration(seconds: 5));
        await call('update', {
          'localId': user['localId'],
          'validSince': '${epochSeconds(clock)}',
        });
        expect(
          await error('lookup', {'idToken': user['idToken']}, admin: false),
          'INVALID_ID_TOKEN',
        );
      });

      test('validSince in the past keeps the tokens issued after it', () async {
        var user = await signUp('alice@example.com');
        clock = clock.add(const Duration(minutes: 5));
        await call('update', {
          'localId': user['localId'],
          'validSince':
              '${epochSeconds(clock.subtract(const Duration(hours: 1)))}',
        });
        await call('lookup', {'idToken': user['idToken']}, admin: false);
        expect(await refresh(user['refreshToken'] as String), hasStatus(200));

        // Nor does it keep those of before.
        await call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret1',
          'returnSecureToken': true,
        }, admin: false);
        await call('update', {
          'localId': user['localId'],
          'validSince':
              '${epochSeconds(clock.subtract(const Duration(minutes: 1)))}',
        });
        expect(
          await refresh(user['refreshToken'] as String),
          isNot(hasStatus(200)),
        );
      });

      test('validSince revokes the tokens of the same second', () async {
        var user = await signUp('alice@example.com');
        await call('update', {
          'localId': user['localId'],
          'validSince': '${epochSeconds(clock)}',
        });
        expect(
          await error('lookup', {'idToken': user['idToken']}, admin: false),
          'INVALID_ID_TOKEN',
        );
      });

      test('verifies an email, and changes the profile', () async {
        var user = await signUp('alice@example.com');
        var response = await call('update', {
          'localId': user['localId'],
          'emailVerified': true,
          'displayName': 'Alice',
        });
        expect(response['emailVerified'], true);
        expect(response['displayName'], 'Alice');
        expect(response.containsKey('idToken'), isFalse);
      });

      test('of a user that does not exist', () async {
        expect(
          await error('update', {'localId': 'nobody', 'disableUser': true}),
          'USER_NOT_FOUND',
        );
      });
    });

    test('delete', () async {
      var user = await signUp('alice@example.com');
      await call('delete', {'localId': user['localId']});
      expect(
        await call('lookup', {
          'localId': [user['localId']],
        }),
        {'kind': 'identitytoolkit#GetAccountInfoResponse'},
      );
      expect(
        await error('delete', {'localId': user['localId']}),
        'USER_NOT_FOUND',
      );
      await signUp('alice@example.com');
    });

    test('batchGet lists users a page at a time', () async {
      for (var i = 0; i < 5; i++) {
        await call('signUp', {'localId': 'user$i'});
      }
      var first = await call('batchGet', {'maxResults': 2});
      expect(
        [for (var u in first['users'] as List) (u as Map)['localId']],
        ['user0', 'user1'],
      );
      expect(first['nextPageToken'], 'user1');
      // As Firebase's, with a GET of the project's path.
      var response = await client.get(
        Uri.parse(
          '/identitytoolkit.googleapis.com/v1/projects/demo/accounts:batchGet'
          '?maxResults=2&nextPageToken=user1',
        ),
        headers: {'authorization': 'Bearer $adminKey'},
      );
      expect(response, hasStatus(200));
      var second = jsonDecode(response.body) as Map;
      expect(
        [for (var u in second['users'] as List) (u as Map)['localId']],
        ['user2', 'user3'],
      );
      var last = await call('batchGet', {'nextPageToken': 'user3'});
      expect(
        [for (var u in last['users'] as List) (u as Map)['localId']],
        ['user4'],
      );
      expect(last.containsKey('nextPageToken'), isFalse);

      expect(
        await raw('batchGet', {}, path: 'projects/other/'),
        hasStatus(404),
      );
      expect(await error('batchGet', {'maxResults': 0}), 'INVALID_MAX_RESULTS');
    });

    test('sendOobCode returns links rather than sending them', () async {
      await signUp('alice@example.com');
      var response = await call('sendOobCode', {
        'requestType': 'PASSWORD_RESET',
        'email': 'alice@example.com',
        'returnOobLink': true,
      });
      var link = Uri.parse(response['oobLink'] as String);
      expect(
        link.toString(),
        startsWith('https://auth.example.com/auth/action?'),
      );
      expect(link.queryParameters['mode'], 'resetPassword');
      expect(link.queryParameters['apiKey'], apiKey);
      await call('resetPassword', {
        'oobCode': link.queryParameters['oobCode'],
        'newPassword': 'secret2',
      }, admin: false);
      await call('signInWithPassword', {
        'email': 'alice@example.com',
        'password': 'secret2',
      }, admin: false);

      expect(
        await error('sendOobCode', {
          'requestType': 'VERIFY_EMAIL',
          'email': 'nobody@example.com',
          'returnOobLink': true,
        }),
        'EMAIL_NOT_FOUND',
      );
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
