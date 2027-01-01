import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:http/http.dart' as http;
import 'package:paribase_server/src/auth/auth.dart';
import 'package:paribase_server/src/auth/providers.dart';
import 'package:test/test.dart';

import 'fake_provider.dart';

const testDatabase = 'paribase_auth_idp_test';
const apiKey = 'test-api-key';
const adminKey = 'test-admin-key-of-at-least-32-bytes!';
final signingKey = OpenIdSigningKey.generate(keyId: 'test-key');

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

  group('identity providers', () {
    late final db = connection!;
    late AuthStore store;
    late FakeProvider provider;
    late AuthApi api;
    late TestClient client;

    setUpAll(() async {
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(testDatabase)) {
        await r.dbDrop(testDatabase).run(db);
      }
      store = AuthStore(db, r, database: testDatabase);
      await store.ensureTables();
      provider = await FakeProvider.start();
    });

    tearDownAll(() async {
      await provider.close();
      await r.dbDrop(testDatabase).run(db);
      db.close();
    });

    setUp(() async {
      for (var table in authTables) {
        await r.db(testDatabase).table('_auth_$table').delete().run(db);
      }
      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'https://auth.example.com',
        apiKeys: {apiKey},
        allowedOrigins: {'https://app.example.com'},
        signingKeys: [signingKey],
        enabledSignInMethods: {'password', 'anonymous'},
        passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
        adminKeys: {adminKey},
        providers: providersOf(provider.providers, environment: const {}),
      );
      api = AuthApi(config, store);
      var app = Angel();
      app.fallback(api.handleRequest);
      client = await connectTo(app);
    });

    tearDown(() => client.close());

    Future<http.Response> raw(String method, Object? body) => client.post(
      Uri.parse(
        '/identitytoolkit.googleapis.com/v1/accounts:$method?key=$apiKey',
      ),
      body: jsonEncode(body),
    );

    Future<Map<String, Object?>> call(String method, Object? body) async {
      var response = await raw(method, body);
      expect(response, hasStatus(200), reason: response.body);
      return jsonDecode(response.body) as Map<String, Object?>;
    }

    Future<String> error(String method, Object? body) async {
      var response = await raw(method, body);
      expect(response.statusCode, isNot(200), reason: response.body);
      return ((jsonDecode(response.body) as Map)['error'] as Map)['message']
          as String;
    }

    /// Signs in with an ID token of the OpenID provider, as
    /// `signInWithCredential` does.
    Future<http.Response> withIdToken(String idToken, {String? userToken}) =>
        raw('signInWithIdp', {
          'postBody': 'id_token=$idToken&providerId=oidc.test',
          'requestUri': 'http://localhost',
          'returnSecureToken': true,
          'returnIdpCredential': true,
          'idToken': ?userToken,
        });

    Future<Map<String, Object?>> signIn(
      String idToken, {
      String? userToken,
    }) async {
      var response = await withIdToken(idToken, userToken: userToken);
      expect(response, hasStatus(200), reason: response.body);
      return jsonDecode(response.body) as Map<String, Object?>;
    }

    Map<String, Object?> claims(Map<String, Object?> response) =>
        api.idTokens.verify(response['idToken'] as String);

    group('with a credential', () {
      test('signs in, making the user once', () async {
        var token = provider.idToken(
          'sub-1',
          claims: {
            'email': 'Alice@Example.com',
            'email_verified': true,
            'name': 'Alice Liddell',
            'given_name': 'Alice',
            'family_name': 'Liddell',
            'picture': 'https://example.com/a.png',
          },
        );
        var response = await signIn(token);
        expect(response['kind'], 'identitytoolkit#VerifyAssertionResponse');
        expect(response['isNewUser'], true);
        expect(response['providerId'], 'oidc.test');
        expect(response['federatedId'], 'sub-1');
        expect(response['email'], 'alice@example.com');
        expect(response['emailVerified'], true);
        expect(response['firstName'], 'Alice');
        expect(response['oauthIdToken'], token);
        expect(jsonDecode(response['rawUserInfo'] as String)['sub'], 'sub-1');
        var idClaims = claims(response);
        expect(idClaims['firebase'], {
          'identities': {
            'oidc.test': ['sub-1'],
            'email': ['alice@example.com'],
          },
          'sign_in_provider': 'oidc.test',
        });

        var lookup = await call('lookup', {'idToken': response['idToken']});
        var user = (lookup['users'] as List).single as Map;
        expect(user['displayName'], 'Alice Liddell');
        expect(user['providerUserInfo'], [
          {
            'providerId': 'oidc.test',
            'federatedId': 'sub-1',
            'rawId': 'sub-1',
            'email': 'Alice@Example.com',
            'displayName': 'Alice Liddell',
            'photoUrl': 'https://example.com/a.png',
          },
        ]);

        var again = await signIn(provider.idToken('sub-1'));
        expect(again['isNewUser'], false);
        expect(again['localId'], response['localId']);
      });

      test('refuses ID tokens that are not valid', () async {
        Future<String> refused(String token) async {
          var response = await withIdToken(token);
          expect(response, hasStatus(400));
          return ((jsonDecode(response.body) as Map)['error'] as Map)['message']
              as String;
        }

        expect(
          await refused(provider.idToken('s', aud: 'another-client')),
          'INVALID_IDP_RESPONSE : ID token of another client',
        );
        expect(
          await refused(provider.idToken('s', iss: 'https://evil.example.com')),
          'INVALID_IDP_RESPONSE : ID token of another issuer',
        );
        expect(
          await refused(provider.idToken('s', age: const Duration(hours: 2))),
          'INVALID_IDP_RESPONSE : expired ID token',
        );
        expect(
          await refused(
            provider.idToken(
              's',
              signer: OpenIdSigningKey.generate(keyId: 'provider-key'),
            ),
          ),
          'INVALID_IDP_RESPONSE : invalid signature',
        );
        expect(
          await error('signInWithIdp', {
            'postBody':
                'id_token=${provider.idToken('s', claims: {'nonce': 'a'})}'
                '&providerId=oidc.test&nonce=b',
            'requestUri': 'http://localhost',
          }),
          'MISSING_OR_INVALID_NONCE',
        );
        expect(
          await error('signInWithIdp', {
            'postBody': 'id_token=x&providerId=facebook.com',
            'requestUri': 'http://localhost',
          }),
          'INVALID_PROVIDER_ID',
        );
      });

      test('does not link an account by its email', () async {
        await call('signUp', {
          'email': 'alice@example.com',
          'password': 'secret1',
        });
        var response = await signIn(
          provider.idToken(
            'sub-1',
            claims: {'email': 'alice@example.com', 'email_verified': true},
          ),
        );
        expect(response['needConfirmation'], true);
        expect(response['email'], 'alice@example.com');
        expect(response.containsKey('idToken'), isFalse);
        expect(await store.userByIdentity('oidc.test', 'sub-1'), isNull);
      });

      test('does not take an email the provider did not verify', () async {
        var response = await signIn(
          provider.idToken(
            'sub-1',
            claims: {'email': 'bob@example.com', 'email_verified': false},
          ),
        );
        var user = await store.user(response['localId'] as String);
        expect(user!.email, isNull);
        // So the owner of the email can still sign up with it.
        await call('signUp', {
          'email': 'bob@example.com',
          'password': 'secret1',
        });
      });

      test(
        'refuses a key the provider withdrew, once the cache ends',
        () async {
          var oidc = OidcProvider(
            'oidc.test',
            issuer: provider.issuer,
            settings: const ProviderSettings(
              clientId: FakeProvider.clientId,
              clientIds: {FakeProvider.clientId},
            ),
            client: http.Client(),
            cacheLifetime: const Duration(milliseconds: 500),
          );
          var token = provider.idToken('sub-1');
          await oidc.verifyIdToken(token);
          provider.keyWithdrawn = true;
          addTearDown(() => provider.keyWithdrawn = false);
          await oidc.verifyIdToken(token);
          await Future<void>.delayed(const Duration(milliseconds: 600));
          await expectLater(
            oidc.verifyIdToken(token),
            throwsA(isA<AuthException>()),
          );
        },
      );

      test('skips keys of kinds it does not know', () async {
        provider.otherKeys.addAll([
          {'kty': 'OKP', 'crv': 'Ed25519', 'kid': 'ed', 'x': 'AAAA'},
          {'kty': 'future', 'kid': 'new'},
        ]);
        addTearDown(provider.otherKeys.clear);
        var oidc = OidcProvider(
          'oidc.test',
          issuer: provider.issuer,
          settings: const ProviderSettings(
            clientId: FakeProvider.clientId,
            clientIds: {FakeProvider.clientId},
          ),
          client: http.Client(),
        );
        await oidc.verifyIdToken(provider.idToken('sub-1'));
      });

      test('an outage of the provider does not stop sign-ins', () async {
        OidcProvider oidc({required Duration stale}) => OidcProvider(
          'oidc.test',
          issuer: provider.issuer,
          settings: const ProviderSettings(
            clientId: FakeProvider.clientId,
            clientIds: {FakeProvider.clientId},
          ),
          client: http.Client(),
          cacheLifetime: const Duration(milliseconds: 300),
          staleLifetime: stale,
        );
        var token = provider.idToken('sub-1');
        var lasting = oidc(stale: const Duration(hours: 1));
        var brief = oidc(stale: const Duration(milliseconds: 100));
        await lasting.verifyIdToken(token);
        await brief.verifyIdToken(token);

        provider.keysFail = true;
        addTearDown(() => provider.keysFail = false);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        provider.keyRequests = 0;
        await Future.wait([
          for (var i = 0; i < 3; i++) lasting.verifyIdToken(token),
        ]);
        await lasting.verifyIdToken(token);
        // Asked once for all of them, and not again for a minute.
        expect(provider.keyRequests, 1);
        // Not for ever: a key may have been withdrawn.
        await expectLater(
          brief.verifyIdToken(token),
          throwsA(isA<AuthException>()),
        );
      });

      test('refuses disabled users', () async {
        var response = await signIn(provider.idToken('sub-1'));
        await store.updateUser(
          response['localId'] as String,
          (u) => u.copyWith(disabled: true),
        );
        var again = await withIdToken(provider.idToken('sub-1'));
        expect(again.body, contains('USER_DISABLED'));
      });
    });

    group('linking', () {
      test('links a provider to a signed-in user', () async {
        var signedUp = await call('signUp', {
          'email': 'alice@example.com',
          'password': 'secret1',
          'returnSecureToken': true,
        });
        var linked = await signIn(
          provider.idToken('sub-1'),
          userToken: signedUp['idToken'] as String,
        );
        expect(linked['localId'], signedUp['localId']);
        var again = await signIn(provider.idToken('sub-1'));
        expect(again['localId'], signedUp['localId']);
        var lookup = await call('lookup', {'idToken': again['idToken']});
        expect(
          [
            for (var info
                in ((lookup['users'] as List).single as Map)['providerUserInfo']
                    as List)
              (info as Map)['providerId'],
          ],
          ['password', 'oidc.test'],
        );
      });

      test('linking twice at once keeps the identity', () async {
        for (var i = 0; i < 5; i++) {
          var user = await call('signUp', {'returnSecureToken': true});
          await Future.wait([
            for (var j = 0; j < 3; j++)
              withIdToken(
                provider.idToken('twice-$i'),
                userToken: user['idToken'] as String,
              ),
          ]);
          expect(
            (await store.userByIdentity('oidc.test', 'twice-$i'))?.uid,
            user['localId'],
          );
        }
      });

      test('refuses an identity of another user', () async {
        await signIn(provider.idToken('sub-1'));
        var other = await call('signUp', {'returnSecureToken': true});
        var response = await withIdToken(
          provider.idToken('sub-1'),
          userToken: other['idToken'] as String,
        );
        expect(response.body, contains('FEDERATED_USER_ID_ALREADY_LINKED'));
        var second = await signIn(
          provider.idToken('sub-2'),
          userToken: other['idToken'] as String,
        );
        response = await withIdToken(
          provider.idToken('sub-3'),
          userToken: second['idToken'] as String,
        );
        expect(response.body, contains('PROVIDER_ALREADY_LINKED'));
      });

      test('an anonymous user given a provider is anonymous no more', () async {
        var anonymous = await call('signUp', {'returnSecureToken': true});
        var linked = await signIn(
          provider.idToken('sub-1'),
          userToken: anonymous['idToken'] as String,
        );
        expect(linked['localId'], anonymous['localId']);
        var user = await store.user(anonymous['localId'] as String);
        expect(user!.provider, 'oidc.test');
      });

      test('deleteProvider unlinks a provider', () async {
        var first = await signIn(provider.idToken('sub-1'));
        var updated = await call('update', {
          'idToken': first['idToken'],
          'deleteProvider': ['oidc.test'],
        });
        expect(updated['providerUserInfo'], isEmpty);
        expect(await store.userByIdentity('oidc.test', 'sub-1'), isNull);
        var again = await signIn(provider.idToken('sub-1'));
        expect(again['isNewUser'], true);
        expect(again['localId'], isNot(first['localId']));
      });

      test('deleting a user frees its identities', () async {
        var first = await signIn(provider.idToken('sub-1'));
        await call('delete', {'idToken': first['idToken']});
        expect((await signIn(provider.idToken('sub-1')))['isNewUser'], true);
      });
    });

    group('with a redirect', () {
      Future<(Uri, String)> start({
        String? continueUri,
        String id = 'oidc.test',
      }) async {
        var response = await call('createAuthUri', {
          'providerId': id,
          'continueUri': continueUri ?? 'https://app.example.com/callback',
        });
        expect(response['providerId'], id);
        return (
          Uri.parse(response['authUri'] as String),
          response['sessionId'] as String,
        );
      }

      test('the server completes an OpenID sign-in', () async {
        var (authUri, sessionId) = await start();
        expect(authUri.toString(), startsWith('${provider.issuer}/authorize?'));
        expect(authUri.queryParameters['response_type'], 'code');
        expect(authUri.queryParameters['code_challenge_method'], 'S256');
        expect(authUri.queryParameters['scope'], contains('openid'));
        var back = provider.authorize(
          authUri,
          claims: {'email': 'carol@example.com', 'email_verified': true},
        );
        var response = await call('signInWithIdp', {
          'requestUri': '$back',
          'sessionId': sessionId,
          'returnSecureToken': true,
        });
        expect(response['email'], 'carol@example.com');
        expect(response['isNewUser'], true);
        expect(claims(response)['email'], 'carol@example.com');

        // A session is used once.
        expect(
          await error('signInWithIdp', {
            'requestUri': '$back',
            'sessionId': sessionId,
          }),
          startsWith('INVALID_IDP_RESPONSE'),
        );
      });

      test('sessions never completed are deleted once expired', () async {
        await start();
        await store.deleteExpiredIdpSessions();
        var sessions = r.db(testDatabase).table('_auth_idp_sessions');
        expect(await sessions.count().run(db), 1);
        await store.deleteExpiredIdpSessions(
          now: DateTime.now().add(const Duration(minutes: 11)),
        );
        expect(await sessions.count().run(db), 0);
      });

      test('refuses a state that is not its own', () async {
        var (authUri, sessionId) = await start();
        var back = provider.authorize(authUri);
        var forged = back.replace(
          queryParameters: {...back.queryParameters, 'state': 'forged'},
        );
        expect(
          await error('signInWithIdp', {
            'requestUri': '$forged',
            'sessionId': sessionId,
          }),
          'INVALID_IDP_RESPONSE : state mismatch',
        );
      });

      test('refuses continueUris of other origins, and errors', () async {
        expect(
          await error('createAuthUri', {
            'providerId': 'oidc.test',
            'continueUri': 'https://evil.example.com/callback',
          }),
          'UNAUTHORIZED_DOMAIN : Domain not allowlisted by project',
        );
        expect(
          await error('createAuthUri', {
            'providerId': 'oidc.test',
            'continueUri': 'myapp://callback',
          }),
          'UNAUTHORIZED_DOMAIN : Domain not allowlisted by project',
        );
        var (authUri, appSession) = await start();
        var back = provider.authorize(authUri);
        expect(
          await error('signInWithIdp', {
            'requestUri': 'myapp://callback?${back.query}',
            'sessionId': appSession,
          }),
          'INVALID_IDP_RESPONSE : requestUri is not the continueUri',
        );
        var (_, sessionId) = await start();
        expect(
          await error('signInWithIdp', {
            'requestUri':
                'https://app.example.com/callback?error=access_denied',
            'sessionId': sessionId,
          }),
          'INVALID_IDP_RESPONSE : access_denied',
        );
      });
    });

    group('GitHub', () {
      test('signs in with an access token, with its verified email', () async {
        provider.githubUsers['token-1'] = {
          'id': 42,
          'login': 'octocat',
          'name': 'The Octocat',
          'avatar_url': 'https://example.com/o.png',
        };
        provider.githubEmails['token-1'] = [
          {'email': 'old@example.com', 'primary': false, 'verified': true},
          {'email': 'octo@example.com', 'primary': true, 'verified': true},
        ];
        var response = await call('signInWithIdp', {
          'postBody': 'access_token=token-1&providerId=github.com',
          'requestUri': 'http://localhost',
          'returnSecureToken': true,
        });
        expect(response['federatedId'], '42');
        expect(response['email'], 'octo@example.com');
        expect(response['displayName'], 'The Octocat');
        expect(
          (claims(response)['firebase'] as Map)['sign_in_provider'],
          'github.com',
        );

        expect(
          await error('signInWithIdp', {
            'postBody': 'access_token=wrong&providerId=github.com',
            'requestUri': 'http://localhost',
          }),
          'INVALID_IDP_RESPONSE : access token of another client, or invalid',
        );
      });

      test('refuses an access token of another app', () async {
        provider.githubUsers['token-2'] = {'id': 43, 'login': 'victim'};
        provider.foreignTokens.add('token-2');
        expect(
          await error('signInWithIdp', {
            'postBody': 'access_token=token-2&providerId=github.com',
            'requestUri': 'http://localhost',
          }),
          'INVALID_IDP_RESPONSE : access token of another client, or invalid',
        );
      });

      test('refuses access tokens without the client secret', () async {
        var github = GitHubProvider(
          settings: const ProviderSettings(
            clientId: FakeProvider.clientId,
            clientIds: {FakeProvider.clientId},
          ),
          client: http.Client(),
          apiUrl: '${provider.base}/github/api',
        );
        await expectLater(
          github.verifyCredential({'access_token': 'token-1'}),
          throwsA(
            isA<AuthException>().having(
              (e) => e.message,
              'message',
              contains('client_secret'),
            ),
          ),
        );
      });

      test('the server completes a GitHub sign-in', () async {
        var response = await call('createAuthUri', {
          'providerId': 'github.com',
          'continueUri': 'https://app.example.com/callback',
        });
        var authUri = Uri.parse(response['authUri'] as String);
        expect(authUri.path, '/github/login/oauth/authorize');
        var back = provider.authorize(
          authUri,
          claims: {'id': 7, 'login': 'hubot'},
        );
        var signedIn = await call('signInWithIdp', {
          'requestUri': '$back',
          'sessionId': response['sessionId'],
          'returnSecureToken': true,
        });
        expect(signedIn['federatedId'], '7');
        expect(signedIn['displayName'], 'hubot');
      });
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
