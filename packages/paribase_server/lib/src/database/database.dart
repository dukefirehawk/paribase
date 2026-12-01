import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../auth/config.dart';
import '../auth/tokens.dart';
import '../config/plugins/rethinkdb.dart' show databaseName;
import 'handler.dart';
import 'rules.dart';
import 'security.dart';
import 'store.dart';

export 'errors.dart';
export 'handler.dart';
export 'rules.dart';
export 'security.dart';
export 'socket.dart' show StreamSockets, streamsPath, streamsProtocol;
export 'store.dart';
export 'watch.dart';

/// Serves the Firebase Realtime Database REST API (`docs/api-spec.md`) at
/// every path ending in `.json`, if `enabled` is set in the `database`
/// section of the configuration.
///
/// Requests are checked against the rules (docs/api-spec.md, 8), with the ID
/// tokens of the Auth API, verified with the signing keys of the `auth`
/// section, whether or not its routes are enabled. Without rules, the
/// `default_rules` of the `database` section apply: `authenticated` (the
/// default) or `public`.
///
/// Configure it before the handlers that serve static files, which would
/// otherwise answer those paths.
Future<void> configureServer(Angel app) async {
  var config = app.configuration['database'] as Map? ?? const {};
  if (config['enabled'] != true) return;

  DatabaseStore? store;
  if (app.container.has<Connection>()) {
    store = RethinkStore(
      app.container.make<Connection>(),
      app.container.make<RethinkDb>(),
      database: databaseName(app.configuration),
      autoCreateTables: config['auto_create_tables'] == true,
    );
  }

  var defaults = switch (config['default_rules'] ?? 'authenticated') {
    'authenticated' => RuleSet.authenticated,
    'public' => RuleSet.public,
    var other => throw ArgumentError(
      'database.default_rules must be authenticated or public, not $other.',
    ),
  };
  var auth = AuthConfig.fromConfiguration(
    app.configuration,
    production: app.environment.isProduction,
  );

  RulesSource rules;
  UserStatuses? users;
  if (app.container.has<Connection>()) {
    var connection = app.container.make<Connection>();
    var r = app.container.make<RethinkDb>();
    var database = databaseName(app.configuration);
    var rethinkRules = RethinkRules(
      connection,
      r,
      database: database,
      defaults: defaults,
      logger: app.logger,
    );
    var statuses = RethinkUserStatuses(
      connection,
      r,
      database: database,
      logger: app.logger,
    );
    app.shutdownHooks.add((_) async {
      await rethinkRules.close();
      await statuses.close();
    });
    rules = rethinkRules;
    users = statuses;
  } else {
    rules = MemoryRules(defaults);
  }

  var api = DatabaseApi(
    store,
    security: DatabaseSecurity(
      idTokens: auth.signingKeys.isEmpty ? null : IdTokens.of(auth),
      adminKeys: auth.adminKeys,
      rules: rules,
      users: users,
    ),
    maxBodyBytes: config['max_body_bytes'] as int? ?? 16 * 1024 * 1024,
    allowedOrigins: auth.allowedOrigins,
    logger: app.logger,
  );
  app.shutdownHooks.add((_) => api.sockets.close());
  app.fallback(api.handleRequest);
}
