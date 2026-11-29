/// A Senangin server for the tests of its clients, as `senangin_client`'s:
/// its Auth and database APIs over RethinkDB, served on a local port, with
/// keys made for each server and settings that keep tests fast.
///
/// ```dart
/// if (!await SenanginTestServer.isAvailable()) return; // or skip the tests
/// var server = await SenanginTestServer.start(database: 'my_tests');
/// var senangin = Senangin.connect('${server.baseUrl}', apiKey: server.apiKey);
/// ...
/// await server.close(dropDatabase: true);
/// ```
///
/// It is not meant for production: passwords are hashed with parameters far
/// below OWASP's, rate limits are off, and its keys are kept in memory.
library;

import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;

import 'src/auth/auth.dart';
import 'src/auth/random.dart';
import 'src/database/database.dart';

/// The `iss` of the custom tokens of [SenanginTestServer.customToken].
const _customTokenIssuer = 'test-backend';

/// A Senangin server for tests, of its own RethinkDB database.
class SenanginTestServer {
  /// The URL of the server, as `http://127.0.0.1:<port>`.
  final Uri baseUrl;

  /// The API key of the Auth API.
  final String apiKey;

  /// The admin key, which the rules do not limit.
  final String adminKey;

  /// The RethinkDB database of the server.
  final String database;

  final Connection _connection;
  final RethinkDb _r;
  final AngelHttp _http;
  final MemoryRules _rules;
  final RethinkUserStatuses _users;
  final DatabaseApi _databaseApi;
  final List<int> _customSecret;

  SenanginTestServer._(
    this.baseUrl,
    this.apiKey,
    this.adminKey,
    this.database,
    this._connection,
    this._r,
    this._http,
    this._rules,
    this._users,
    this._databaseApi,
    this._customSecret,
  );

  /// The host of RethinkDB: `RETHINKDB_HOST`, or `localhost`.
  static String get _defaultHost =>
      Platform.environment['RETHINKDB_HOST'] ?? 'localhost';

  /// Whether RethinkDB can be reached on [host] (default `RETHINKDB_HOST`,
  /// or `localhost`), port 28015, so that tests can be skipped without it.
  static Future<bool> isAvailable({String? host}) async {
    try {
      var connection = await RethinkDb()
          .connect(host: host ?? _defaultHost)
          .timeout(const Duration(seconds: 2));
      connection.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Starts a server of [database] on RethinkDB on [host], which it creates
  /// if it is missing, with its tables. With [fresh], an existing database is
  /// dropped first.
  ///
  /// ID tokens are valid for [idTokenLifetime], shorter for tests of their
  /// expiry. Sign-in with a password, anonymously and with a custom token
  /// ([customToken]) is enabled. Until [setRules] sets rules, signed-in
  /// users can read and write everything, and others nothing.
  static Future<SenanginTestServer> start({
    required String database,
    String? host,
    bool fresh = false,
    Duration idTokenLifetime = const Duration(hours: 1),
  }) async {
    var r = RethinkDb();
    var connection = await r
        .connect(host: host ?? _defaultHost)
        .timeout(const Duration(seconds: 10));
    var databases = await r.dbList().run(connection) as List;
    if (fresh && databases.contains(database)) {
      await r.dbDrop(database).run(connection);
    }
    var auth = AuthStore(connection, r, database: database);
    await auth.ensureTables();

    var apiKey = randomToken(24);
    var adminKey = randomToken(32);
    var customSecret = randomBytes(32);
    var config = AuthConfig(
      projectId: 'senangin-test',
      issuer: 'http://127.0.0.1',
      apiKeys: {apiKey},
      signingKeys: [OpenIdSigningKey.generate(keyId: 'test-${randomToken(4)}')],
      idTokenLifetime: idTokenLifetime,
      enabledSignInMethods: {'password', 'anonymous', 'custom_token'},
      passwordSecurity: const Argon2Security('test', m: 64, t: 1, p: 1),
      customTokenKeys: {_customTokenIssuer: CustomTokenKey.hs256(customSecret)},
      adminKeys: {adminKey},
      rateLimits: const RateLimits(
        signInPerIpPerMinute: 1 << 30,
        signUpPerIpPerHour: 1 << 30,
        failedSignInsPerEmailPerHour: 1 << 30,
        sendOobCodePerEmailPerHour: 1 << 30,
        sendOobCodePerIpPerHour: 1 << 30,
      ),
    );

    var rules = MemoryRules(RuleSet.authenticated);
    var users = RethinkUserStatuses(connection, r, database: database);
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
    var app = Angel()
      ..fallback(AuthApi(config, auth).handleRequest)
      ..fallback(databaseApi.handleRequest);
    var http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);

    return SenanginTestServer._(
      Uri.parse('http://127.0.0.1:${server.port}'),
      apiKey,
      adminKey,
      database,
      connection,
      r,
      http,
      rules,
      users,
      databaseApi,
      customSecret,
    );
  }

  /// Sets the rules of the database, as the JSON of `/.settings/rules.json`,
  /// or, for `null`, the default ones: signed-in users can read and write
  /// everything.
  Future<void> setRules(String? rules) =>
      _rules.save(rules == null ? RuleSet.authenticated : RuleSet.parse(rules));

  /// A custom token of [uid], with [claims], for `signInWithCustomToken`.
  String customToken(String uid, {Map<String, Object?> claims = const {}}) =>
      signCustomToken(
        iss: _customTokenIssuer,
        secret: _customSecret,
        uid: uid,
        claims: claims,
      );

  /// Deletes the data and the users, and sets the default rules again, as
  /// between tests.
  Future<void> reset() async {
    await setRules(null);
    var tables = await _r.db(database).tableList().run(_connection) as List;
    for (var table in tables.cast<String>()) {
      // The rules stay in memory; the tables of the Auth API keep their
      // indexes.
      if (table == '_rules') continue;
      await _r.db(database).table(table).delete().run(_connection);
    }
  }

  /// Closes the WebSockets of streams, as when the server restarts.
  Future<void> dropSockets() => _databaseApi.sockets.close();

  /// Stops the server. With [dropDatabase], its database is dropped.
  Future<void> close({bool dropDatabase = false}) async {
    await _users.close();
    await _databaseApi.sockets.close();
    await _http.close();
    if (dropDatabase) {
      try {
        await _r.dbDrop(database).run(_connection);
      } on ReqlOpFailedError {
        // Dropped already, as by another server of it.
      }
    }
    _connection.close();
  }

  /// The base URL as a string, for `Senangin.connect`.
  @override
  String toString() => '$baseUrl';
}
