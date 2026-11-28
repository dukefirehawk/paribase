import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:senangin_server/src/auth/auth.dart';
import 'package:senangin_server/src/auth/providers.dart';
import 'package:test/test.dart';

import 'fake_provider.dart';

const testDatabase = 'senangin_auth_sdk_test';

/// Runs the Firebase JS SDK (`test/sdk/auth.mjs`) against the Auth API,
/// served on a local port, with RethinkDB on `RETHINKDB_HOST` (default
/// `localhost`). Skipped without Node, without the SDK
/// (`npm install` in `test/sdk`), or without RethinkDB.
void main() async {
  var node = Process.runSync('node', ['--version'], runInShell: true);
  var hasSdk = Directory('test/sdk/node_modules/firebase').existsSync();

  Connection? connection;
  var r = RethinkDb();
  try {
    connection = await r
        .connect(host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost')
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // Not reachable: the test is skipped.
  }

  var skip = node.exitCode != 0
      ? 'Node is not installed'
      : !hasSdk
      ? 'The Firebase SDK is not installed: run npm install in test/sdk'
      : connection == null
      ? 'RethinkDB is not reachable'
      : false;

  tearDownAll(() => connection?.close());

  test(
    'the Firebase JS SDK signs up, signs in and manages users',
    () async {
      var db = connection!;
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(testDatabase)) {
        await r.dbDrop(testDatabase).run(db);
      }
      var store = AuthStore(db, r, database: testDatabase);
      await store.ensureTables();

      var secret = utf8.encode('s' * 32);
      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'http://127.0.0.1',
        apiKeys: {'sdk-api-key'},
        signingKeys: [OpenIdSigningKey.generate(keyId: 'sdk')],
        enabledSignInMethods: {'password', 'anonymous', 'custom_token'},
        passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
        customTokenKeys: {'backend': CustomTokenKey.hs256(secret)},
      );
      var app = Angel();
      app.fallback(AuthApi(config, store).handleRequest);
      var http = AngelHttp(app);
      var server = await http.startServer('127.0.0.1', 0);

      try {
        var result = await Process.run('node', [
          'test/sdk/auth.mjs',
          'http://127.0.0.1:${server.port}',
          'sdk-api-key',
          signCustomToken(
            iss: 'backend',
            secret: secret,
            uid: 'sdk-custom-user',
            claims: {'role': 'editor'},
          ),
        ]).timeout(const Duration(seconds: 60));
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await http.close();
        await r.dbDrop(testDatabase).run(db);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'the Firebase JS SDK sends and uses email action codes',
    () async {
      var db = connection!;
      const database = '${testDatabase}_email';
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(database)) await r.dbDrop(database).run(db);
      var store = AuthStore(db, r, database: database);
      await store.ensureTables();

      var emails = <Email>[];
      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'http://127.0.0.1',
        apiKeys: {'sdk-api-key'},
        allowedOrigins: {'https://app.example.com'},
        signingKeys: [OpenIdSigningKey.generate(keyId: 'sdk')],
        enabledSignInMethods: {'password', 'email_link'},
        passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
        email: EmailConfig(
          actionUrl: 'https://auth.example.com/auth/action',
          from: const EmailAddress('no-reply@example.com'),
          sender: _Collect(emails),
        ),
      );
      var app = Angel();
      app.fallback(AuthApi(config, store).handleRequest);
      var http = AngelHttp(app);
      var server = await http.startServer('127.0.0.1', 0);
      var url = 'http://127.0.0.1:${server.port}';
      const email = 'sdk-email@example.com';
      const linkEmail = 'sdk-link@example.com';

      Future<void> node(List<String> args) async {
        var result = await Process.run('node', [
          'test/sdk/auth_email.mjs',
          url,
          'sdk-api-key',
          ...args,
        ]).timeout(const Duration(seconds: 60));
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      }

      try {
        await node(['send', email, linkEmail]);
        // The emails are sent in the background.
        for (var i = 0; i < 50 && emails.length < 3; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        Uri link(String mode) => Uri.parse(
          RegExp(r'https?://\S+').firstMatch(
            emails.firstWhere((e) => e.text.contains('mode=$mode')).text,
          )![0]!,
        );
        await node([
          'confirm',
          email,
          linkEmail,
          link('verifyEmail').queryParameters['oobCode']!,
          link('resetPassword').queryParameters['oobCode']!,
          '${link('signIn')}',
        ]);
      } finally {
        await http.close();
        await r.dbDrop(database).run(db);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'the Firebase JS SDK signs in with an OpenID provider',
    () async {
      var db = connection!;
      const database = '${testDatabase}_idp';
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(database)) await r.dbDrop(database).run(db);
      var store = AuthStore(db, r, database: database);
      await store.ensureTables();
      var provider = await FakeProvider.start();

      var config = AuthConfig(
        projectId: 'demo',
        issuer: 'http://127.0.0.1',
        apiKeys: {'sdk-api-key'},
        signingKeys: [OpenIdSigningKey.generate(keyId: 'sdk')],
        enabledSignInMethods: {'anonymous'},
        providers: providersOf(provider.providers, environment: const {}),
      );
      var app = Angel();
      app.fallback(AuthApi(config, store).handleRequest);
      var http = AngelHttp(app);
      var server = await http.startServer('127.0.0.1', 0);
      try {
        var result = await Process.run('node', [
          'test/sdk/auth_idp.mjs',
          'http://127.0.0.1:${server.port}',
          'sdk-api-key',
          provider.idToken(
            'sdk-sub-1',
            claims: {'email': 'idp@example.com', 'email_verified': true},
          ),
          provider.idToken('sdk-sub-2'),
        ]).timeout(const Duration(seconds: 60));
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await http.close();
        await provider.close();
        await r.dbDrop(database).run(db);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}

class _Collect implements EmailSender {
  final List<Email> emails;

  _Collect(this.emails);

  @override
  Future<void> send(Email email) async => emails.add(email);
}
