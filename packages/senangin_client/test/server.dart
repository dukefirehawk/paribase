import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;
import 'package:senangin_server/src/auth/auth.dart';
import 'package:senangin_server/src/database/database.dart';

const apiKey = 'client-test-api-key';
const adminKey = 'client-test-admin-key-of-32-bytes!!';
final customSecret = utf8.encode('s' * 32);

/// A Senangin server, with its Auth and database APIs over RethinkDB, served
/// on a local port for the client's tests.
class TestServer {
  final AngelHttp _http;
  final Uri base;
  final MemoryRules rules;
  final RethinkUserStatuses _users;
  final DatabaseApi database;

  TestServer._(this._http, this.base, this.rules, this._users, this.database);

  /// Closes the WebSockets of streams, as when the server restarts.
  Future<void> dropSockets() => database.sockets.close();

  static Future<TestServer> start(
    Connection connection,
    RethinkDb r,
    String database, {
    Duration idTokenLifetime = const Duration(hours: 1),
  }) async {
    var auth = AuthStore(connection, r, database: database);
    await auth.ensureTables();
    var config = AuthConfig(
      projectId: 'demo',
      issuer: 'http://127.0.0.1',
      apiKeys: {apiKey},
      signingKeys: [OpenIdSigningKey.generate(keyId: 'client-test')],
      idTokenLifetime: idTokenLifetime,
      enabledSignInMethods: {'password', 'anonymous', 'custom_token'},
      passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
      customTokenKeys: {'backend': CustomTokenKey.hs256(customSecret)},
      adminKeys: {adminKey},
      rateLimits: const RateLimits(
        signInPerIpPerMinute: 10000,
        signUpPerIpPerHour: 10000,
      ),
    );
    var rules = MemoryRules(RuleSet.authenticated);
    var users = RethinkUserStatuses(connection, r, database: database);
    var app = Angel();
    app.fallback(AuthApi(config, auth).handleRequest);
    var databaseApi = DatabaseApi(
      RethinkStore(connection, r, database: database, autoCreateTables: true),
      security: DatabaseSecurity(
        idTokens: IdTokens.of(config),
        adminKeys: {adminKey},
        rules: rules,
        users: users,
      ),
      keepAliveInterval: const Duration(seconds: 2),
    );
    app.fallback(databaseApi.handleRequest);
    var http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);
    return TestServer._(
      http,
      Uri.parse('http://127.0.0.1:${server.port}'),
      rules,
      users,
      databaseApi,
    );
  }

  Future<void> close() async {
    await _users.close();
    await _http.close();
  }
}

/// RethinkDB on `RETHINKDB_HOST` (default `localhost`), or `null` if it is not
/// reachable, when the tests are skipped.
Future<(Connection?, RethinkDb)> connectToRethinkDb() async {
  var r = RethinkDb();
  try {
    var connection = await r
        .connect(host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost')
        .timeout(const Duration(seconds: 2));
    return (connection, r);
  } catch (_) {
    return (null, r);
  }
}
