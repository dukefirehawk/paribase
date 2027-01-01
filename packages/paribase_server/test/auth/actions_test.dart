import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_jael/angel3_jael.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:file/local.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:paribase_server/src/auth/auth.dart';
import 'package:test/test.dart';

const testDatabase = 'paribase_auth_actions_test';
const apiKey = 'test-api-key';
final signingKey = OpenIdSigningKey.generate(keyId: 'test-key');

/// Keeps the emails it is given, for the tests to follow their links.
class MemoryEmailSender implements EmailSender {
  final emails = <Email>[];
  final _sent = StreamController<Email>.broadcast();

  @override
  Future<void> send(Email email) async {
    emails.add(email);
    _sent.add(email);
  }

  /// The next email, or the last one if it was sent already.
  Future<Email> next() =>
      _sent.stream.first.timeout(const Duration(seconds: 5));
}

/// The link of [email].
Uri linkOf(Email email) =>
    Uri.parse(RegExp(r'https?://\S+').firstMatch(email.text)![0]!);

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

  group('email actions', () {
    late final db = connection!;
    late AuthStore store;
    late MemoryEmailSender sender;
    late TestClient client;

    Future<TestClient> clientOf({
      Set<String> methods = const {'password', 'anonymous', 'email_link'},
      bool email = true,
      RateLimits rateLimits = const RateLimits(
        signInPerIpPerMinute: 1000,
        signUpPerIpPerHour: 1000,
        sendOobCodePerIpPerHour: 1000,
        sendOobCodePerEmailPerHour: 3,
      ),
    }) async {
      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'https://auth.example.com',
        apiKeys: {apiKey},
        allowedOrigins: {'https://app.example.com'},
        signingKeys: [signingKey],
        enabledSignInMethods: methods,
        passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
        rateLimits: rateLimits,
        email: email
            ? EmailConfig(
                actionUrl: 'https://auth.example.com/auth/action',
                from: const EmailAddress('no-reply@example.com', 'Demo'),
                sender: sender,
              )
            : null,
      );
      var app = Angel();
      await app.configure(jael(const LocalFileSystem().directory('views')));
      var api = AuthApi(
        config,
        store,
        render: app.viewGenerator,
        now: () => clock,
      );
      app.fallback(api.handleRequest);
      return connectTo(app);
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
      sender = MemoryEmailSender();
      client = await clientOf();
    });

    tearDown(() => client.close());

    Future<http.Response> raw(String method, Object? body, [TestClient? c]) =>
        (c ?? client).post(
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

    Future<String> error(String method, Object? body, [TestClient? c]) async {
      var response = await raw(method, body, c);
      expect(response.statusCode, isNot(200), reason: response.body);
      return ((jsonDecode(response.body) as Map)['error'] as Map)['message']
          as String;
    }

    Future<Map<String, Object?>> signUp(String email) => call('signUp', {
      'email': email,
      'password': 'secret1',
      'returnSecureToken': true,
    });

    /// Sends a code, and returns the link of its email.
    Future<Uri> send(Map<String, Object?> body) async {
      var next = sender.next();
      await call('sendOobCode', body);
      return linkOf(await next);
    }

    group('password reset', () {
      test('sends a link that resets the password', () async {
        var signedUp = await signUp('alice@example.com');
        var next = sender.next();
        var response = await call('sendOobCode', {
          'requestType': 'PASSWORD_RESET',
          'email': 'Alice@example.com',
          'continueUrl': 'https://app.example.com/done',
        });
        expect(response, {
          'kind': 'identitytoolkit#GetOobConfirmationCodeResponse',
          'email': 'alice@example.com',
        });
        var email = await next;
        expect(email.to, 'alice@example.com');
        expect(email.subject, 'Reset your password for demo');
        var link = linkOf(email);
        expect(link.path, '/auth/action');
        expect(link.queryParameters['mode'], 'resetPassword');
        expect(link.queryParameters['apiKey'], apiKey);
        expect(
          link.queryParameters['continueUrl'],
          'https://app.example.com/done',
        );
        expect(email.html, contains(htmlEscape.convert(link.toString())));
        var code = link.queryParameters['oobCode']!;

        expect(await call('resetPassword', {'oobCode': code}), {
          'kind': 'identitytoolkit#ResetPasswordResponse',
          'email': 'alice@example.com',
          'requestType': 'PASSWORD_RESET',
        });
        clock = clock.add(const Duration(seconds: 2));
        await call('resetPassword', {
          'oobCode': code,
          'newPassword': 'secret2',
        });

        expect(
          await error('signInWithPassword', {
            'email': 'alice@example.com',
            'password': 'secret1',
          }),
          'INVALID_LOGIN_CREDENTIALS',
        );
        var signedIn = await call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret2',
          'returnSecureToken': true,
        });
        var lookup = await call('lookup', {'idToken': signedIn['idToken']});
        expect(
          ((lookup['users'] as List).single as Map)['emailVerified'],
          true,
        );
        // The sessions of before are revoked, and the code is used.
        expect(
          await error('lookup', {'idToken': signedUp['idToken']}),
          'INVALID_ID_TOKEN',
        );
        expect(
          await error('resetPassword', {
            'oobCode': code,
            'newPassword': 'x' * 8,
          }),
          'INVALID_OOB_CODE',
        );
      });

      for (var verified in [false, true]) {
        test(
          verified
              ? 'keeps the providers of a verified account'
              : 'unlinks the providers of an account never verified',
          () async {
            var uid = (await signUp('dave@example.com'))['localId'] as String;
            await store.reserveIdentity('github.com', '43', uid);
            await store.updateUser(
              uid,
              (u) => u.copyWith(
                emailVerified: verified,
                identities: [
                  const ProviderIdentity(providerId: 'github.com', rawId: '43'),
                ],
              ),
            );
            clock = clock.add(const Duration(seconds: 2));
            var link = await send({
              'requestType': 'PASSWORD_RESET',
              'email': 'dave@example.com',
            });
            await call('resetPassword', {
              'oobCode': link.queryParameters['oobCode'],
              'newPassword': 'secret2',
            });

            var user = (await store.user(uid))!;
            expect(user.emailVerified, isTrue);
            expect(user.identities, hasLength(verified ? 1 : 0));
            var linked = await store.userByIdentity('github.com', '43');
            expect(linked?.uid, verified ? uid : null);
            // An unlinked identity is free for another user.
            var reserved = store.reserveIdentity('github.com', '43', 'another');
            await (verified
                ? expectLater(reserved, throwsA(isA<AuthException>()))
                : reserved);
            await call('signInWithPassword', {
              'email': 'dave@example.com',
              'password': 'secret2',
            });
          },
        );
      }

      test('to an email without an account answers the same', () async {
        var response = await call('sendOobCode', {
          'requestType': 'PASSWORD_RESET',
          'email': 'nobody@example.com',
        });
        expect(response['email'], 'nobody@example.com');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(sender.emails, isEmpty);
      });

      test('codes expire', () async {
        await signUp('alice@example.com');
        var link = await send({
          'requestType': 'PASSWORD_RESET',
          'email': 'alice@example.com',
        });
        clock = clock.add(const Duration(hours: 2));
        expect(
          await error('resetPassword', {
            'oobCode': link.queryParameters['oobCode'],
            'newPassword': 'secret2',
          }),
          'EXPIRED_OOB_CODE',
        );
      });

      test('codes of before a change of password are stale', () async {
        var signedUp = await signUp('alice@example.com');
        var link = await send({
          'requestType': 'PASSWORD_RESET',
          'email': 'alice@example.com',
        });
        clock = clock.add(const Duration(seconds: 5));
        await call('update', {
          'idToken': signedUp['idToken'],
          'password': 'secret3',
        });
        expect(
          await error('resetPassword', {
            'oobCode': link.queryParameters['oobCode'],
            'newPassword': 'secret2',
          }),
          'INVALID_OOB_CODE',
        );
      });

      test('weak passwords are refused, and keep the code', () async {
        await signUp('alice@example.com');
        var code = (await send({
          'requestType': 'PASSWORD_RESET',
          'email': 'alice@example.com',
        })).queryParameters['oobCode'];
        expect(
          await error('resetPassword', {'oobCode': code, 'newPassword': '123'}),
          'WEAK_PASSWORD : Password should be at least 6 characters',
        );
        await call('resetPassword', {
          'oobCode': code,
          'newPassword': 'secret2',
        });
      });

      test('are limited by email', () async {
        for (var i = 0; i < 3; i++) {
          await call('sendOobCode', {
            'requestType': 'PASSWORD_RESET',
            'email': 'alice@example.com',
          });
        }
        expect(
          await error('sendOobCode', {
            'requestType': 'PASSWORD_RESET',
            'email': 'alice@example.com',
          }),
          'TOO_MANY_ATTEMPTS_TRY_LATER',
        );
      });
    });

    test('email verification', () async {
      var signedUp = await signUp('alice@example.com');
      var link = await send({
        'requestType': 'VERIFY_EMAIL',
        'idToken': signedUp['idToken'],
      });
      expect(link.queryParameters['mode'], 'verifyEmail');
      var code = link.queryParameters['oobCode'];
      expect(
        (await call('resetPassword', {'oobCode': code}))['requestType'],
        'VERIFY_EMAIL',
      );
      expect(await call('update', {'oobCode': code}), {
        'kind': 'identitytoolkit#SetAccountInfoResponse',
        'localId': signedUp['localId'],
        'email': 'alice@example.com',
        'emailVerified': true,
      });
      var lookup = await call('lookup', {'idToken': signedUp['idToken']});
      expect(((lookup['users'] as List).single as Map)['emailVerified'], true);
      expect(await error('update', {'oobCode': code}), 'INVALID_OOB_CODE');
    });

    test('email change, once verified', () async {
      var signedUp = await signUp('alice@example.com');
      await signUp('bob@example.com');
      expect(
        await error('sendOobCode', {
          'requestType': 'VERIFY_AND_CHANGE_EMAIL',
          'idToken': signedUp['idToken'],
          'newEmail': 'bob@example.com',
        }),
        'EMAIL_EXISTS',
      );
      var next = sender.next();
      await call('sendOobCode', {
        'requestType': 'VERIFY_AND_CHANGE_EMAIL',
        'idToken': signedUp['idToken'],
        'newEmail': 'alicia@example.com',
      });
      var email = await next;
      expect(email.to, 'alicia@example.com');
      var code = linkOf(email).queryParameters['oobCode'];
      expect(await call('resetPassword', {'oobCode': code}), {
        'kind': 'identitytoolkit#ResetPasswordResponse',
        'email': 'alice@example.com',
        'requestType': 'VERIFY_AND_CHANGE_EMAIL',
        'newEmail': 'alicia@example.com',
      });
      expect(
        (await call('update', {'oobCode': code}))['email'],
        'alicia@example.com',
      );
      await call('signInWithPassword', {
        'email': 'alicia@example.com',
        'password': 'secret1',
      });
      await signUp('alice@example.com');
    });

    test('a password reset revokes what was issued in its second', () async {
      // The clock stands still.
      var signedUp = await signUp('alice@example.com');
      var uid = signedUp['localId'] as String;
      var before = (await store.user(uid))!;
      var change = await send({
        'requestType': 'VERIFY_AND_CHANGE_EMAIL',
        'idToken': signedUp['idToken'],
        'newEmail': 'mallory@example.com',
      });
      var reset = await send({
        'requestType': 'PASSWORD_RESET',
        'email': 'alice@example.com',
      });
      await call('resetPassword', {
        'oobCode': reset.queryParameters['oobCode'],
        'newPassword': 'secret2',
      });
      expect(
        await error('lookup', {'idToken': signedUp['idToken']}),
        'INVALID_ID_TOKEN',
      );
      expect(
        await error('update', {'oobCode': change.queryParameters['oobCode']}),
        'INVALID_OOB_CODE',
      );
      // A request that checked its token before the reset, and writes after.
      await expectLater(
        store.updateUser(
          uid,
          (u) => u.copyWith(email: 'mallory@example.com'),
          revocations: before.revocations,
        ),
        throwsA(AuthException.invalidIdToken),
      );
      expect((await store.user(uid))!.email, 'alice@example.com');

      var again = await call('signInWithPassword', {
        'email': 'alice@example.com',
        'password': 'secret2',
        'returnSecureToken': true,
      });
      await call('lookup', {'idToken': again['idToken']});
    });

    test('email change codes of before a password reset are stale', () async {
      var signedUp = await signUp('alice@example.com');
      var change = await send({
        'requestType': 'VERIFY_AND_CHANGE_EMAIL',
        'idToken': signedUp['idToken'],
        'newEmail': 'mallory@example.com',
      });
      clock = clock.add(const Duration(seconds: 2));
      var reset = await send({
        'requestType': 'PASSWORD_RESET',
        'email': 'alice@example.com',
      });
      await call('resetPassword', {
        'oobCode': reset.queryParameters['oobCode'],
        'newPassword': 'secret2',
      });
      expect(
        await error('update', {'oobCode': change.queryParameters['oobCode']}),
        'INVALID_OOB_CODE',
      );
      await call('signInWithPassword', {
        'email': 'alice@example.com',
        'password': 'secret2',
      });
    });

    group('email link sign-in', () {
      Future<Map<String, Object?>> signInByLink(String email) async {
        var link = await send({
          'requestType': 'EMAIL_SIGNIN',
          'email': email,
          'continueUrl': 'https://app.example.com/finish',
        });
        return call('signInWithEmailLink', {
          'email': email,
          'oobCode': link.queryParameters['oobCode'],
        });
      }

      test('takes an account never verified from who made it', () async {
        // Made by someone who does not have the email.
        var squatter = await signUp('carol@example.com');
        var uid = squatter['localId'] as String;
        await store.reserveIdentity('github.com', '42', uid);
        await store.updateUser(
          uid,
          (u) => u.copyWith(
            identities: [
              const ProviderIdentity(providerId: 'github.com', rawId: '42'),
            ],
          ),
        );
        clock = clock.add(const Duration(seconds: 2));

        var response = await signInByLink('carol@example.com');
        expect(response['localId'], uid);
        await call('lookup', {'idToken': response['idToken']});
        expect(
          await error('signInWithPassword', {
            'email': 'carol@example.com',
            'password': 'secret1',
          }),
          'INVALID_LOGIN_CREDENTIALS',
        );
        expect(
          await error('lookup', {'idToken': squatter['idToken']}),
          'INVALID_ID_TOKEN',
        );
        expect(
          await store.refreshToken(
            hashToken(squatter['refreshToken'] as String),
          ),
          isNull,
        );
        expect(await store.userByIdentity('github.com', '42'), isNull);
        await store.reserveIdentity('github.com', '42', 'another');
      });

      test('revokes the tokens its maker got in the same second', () async {
        var squatter = await signUp('carol@example.com');
        var response = await signInByLink('carol@example.com');
        expect(response['localId'], squatter['localId']);
        await call('lookup', {'idToken': response['idToken']});
        expect(
          await error('lookup', {'idToken': squatter['idToken']}),
          'INVALID_ID_TOKEN',
        );
      });

      test('keeps the password of a verified account', () async {
        var signedUp = await signUp('carol@example.com');
        var link = await send({
          'requestType': 'VERIFY_EMAIL',
          'idToken': signedUp['idToken'],
        });
        await call('update', {'oobCode': link.queryParameters['oobCode']});
        clock = clock.add(const Duration(seconds: 2));
        await signInByLink('carol@example.com');
        await call('signInWithPassword', {
          'email': 'carol@example.com',
          'password': 'secret1',
        });
        await call('lookup', {'idToken': signedUp['idToken']});
      });

      test('signs in, making the account once', () async {
        var link = await send({
          'requestType': 'EMAIL_SIGNIN',
          'email': 'carol@example.com',
          'continueUrl': 'https://app.example.com/finish',
        });
        expect(link.queryParameters['mode'], 'signIn');
        var response = await call('signInWithEmailLink', {
          'email': 'carol@example.com',
          'oobCode': link.queryParameters['oobCode'],
          'returnSecureToken': true,
        });
        expect(response['kind'], 'identitytoolkit#EmailLinkSigninResponse');
        expect(response['isNewUser'], true);
        var lookup = await call('lookup', {'idToken': response['idToken']});
        var user = (lookup['users'] as List).single as Map;
        expect(user['emailVerified'], true);
        expect(user['email'], 'carol@example.com');

        link = await send({
          'requestType': 'EMAIL_SIGNIN',
          'email': 'carol@example.com',
          'continueUrl': 'https://app.example.com/finish',
        });
        response = await call('signInWithEmailLink', {
          'email': 'carol@example.com',
          'oobCode': link.queryParameters['oobCode'],
        });
        expect(response['isNewUser'], false);
        expect(response['localId'], user['localId']);
      });

      test('needs the email the link was sent to', () async {
        var link = await send({
          'requestType': 'EMAIL_SIGNIN',
          'email': 'carol@example.com',
          'continueUrl': 'https://app.example.com/finish',
        });
        expect(
          await error('signInWithEmailLink', {
            'email': 'mallory@example.com',
            'oobCode': link.queryParameters['oobCode'],
          }),
          startsWith('INVALID_EMAIL'),
        );
      });

      test('needs an allowed continueUrl, and the method enabled', () async {
        expect(
          await error('sendOobCode', {
            'requestType': 'EMAIL_SIGNIN',
            'email': 'carol@example.com',
          }),
          'MISSING_CONTINUE_URI',
        );
        expect(
          await error('sendOobCode', {
            'requestType': 'EMAIL_SIGNIN',
            'email': 'carol@example.com',
            'continueUrl': 'https://evil.example.com/',
          }),
          'UNAUTHORIZED_DOMAIN : Domain not allowlisted by project',
        );
        var limited = await clientOf(methods: {'password'});
        expect(
          await error('sendOobCode', {
            'requestType': 'EMAIL_SIGNIN',
            'email': 'carol@example.com',
            'continueUrl': 'https://app.example.com/',
          }, limited),
          'OPERATION_NOT_ALLOWED',
        );
        await limited.close();
      });
    });

    test('without email settings, codes are not sent', () async {
      var noEmail = await clientOf(email: false);
      expect(
        await error('sendOobCode', {
          'requestType': 'PASSWORD_RESET',
          'email': 'a@example.com',
        }, noEmail),
        'OPERATION_NOT_ALLOWED',
      );
      await noEmail.close();
    });

    group('the action page', () {
      Future<http.Response> open(Uri link) => client.get(
        Uri(path: link.path, queryParameters: link.queryParameters),
      );

      test('asks for a new password, and sets it', () async {
        await signUp('alice@example.com');
        var link = await send({
          'requestType': 'PASSWORD_RESET',
          'email': 'alice@example.com',
        });
        var page = await open(link);
        expect(page, hasStatus(200));
        expect(page.headers['referrer-policy'], 'no-referrer');
        expect(page.headers['cache-control'], 'no-store');
        expect(page.body, contains('name="newPassword"'));
        expect(page.body, contains(link.queryParameters['oobCode']!));

        var weak = await client.post(
          Uri.parse('/auth/action'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: {
            'mode': 'resetPassword',
            'oobCode': link.queryParameters['oobCode']!,
            'apiKey': apiKey,
            'newPassword': '123',
          },
        );
        expect(weak, hasStatus(400));
        expect(weak.body, contains('at least 6 characters'));

        var done = await client.post(
          Uri.parse('/auth/action'),
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: {
            'mode': 'resetPassword',
            'oobCode': link.queryParameters['oobCode']!,
            'apiKey': apiKey,
            'newPassword': 'secret2',
          },
        );
        expect(done, hasStatus(200));
        expect(done.body, contains('Your password has been changed'));
        await call('signInWithPassword', {
          'email': 'alice@example.com',
          'password': 'secret2',
        });
      });

      test('verifies an email', () async {
        var signedUp = await signUp('alice@example.com');
        var link = await send({
          'requestType': 'VERIFY_EMAIL',
          'idToken': signedUp['idToken'],
        });
        var page = await open(link);
        expect(page, hasStatus(200));
        expect(page.body, contains('Your email has been verified'));
        page = await open(link);
        expect(page, hasStatus(400));
        expect(page.body, contains('expired or has already been used'));
      });

      test('sends an email link on to the app', () async {
        var link = await send({
          'requestType': 'EMAIL_SIGNIN',
          'email': 'carol@example.com',
          'continueUrl': 'https://app.example.com/finish?x=1',
        });
        var response = await open(link);
        expect(response, hasStatus(303));
        var target = Uri.parse(response.headers['location']!);
        expect(target.origin, 'https://app.example.com');
        expect(target.queryParameters['x'], '1');
        expect(target.queryParameters['mode'], 'signIn');
        expect(
          target.queryParameters['oobCode'],
          link.queryParameters['oobCode'],
        );
      });

      test('refuses links of other API keys', () async {
        var response = await client.get(
          Uri.parse('/auth/action?mode=verifyEmail&oobCode=x&apiKey=wrong'),
        );
        expect(response, hasStatus(400));
        expect(response.body, contains('This link is not valid'));
      });
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
