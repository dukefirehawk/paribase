import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../config/plugins/rethinkdb.dart' show databaseName;
import 'config.dart';
import 'handler.dart';
import 'store.dart';

export 'config.dart';
export 'email.dart';
export 'errors.dart';
export 'handler.dart';
export 'store.dart';
export 'tokens.dart';
export 'users.dart';

/// Serves the Firebase Auth–compatible API of `docs/auth-spec.md`, if
/// `enabled` is set in the `auth` section of the configuration. Its tables
/// are created by `dart bin/migrate.dart up`.
Future<void> configureServer(Angel app) async {
  var config = AuthConfig.fromConfiguration(
    app.configuration,
    production: app.environment.isProduction,
  );
  if (!config.enabled) return;

  AuthStore? store;
  if (app.container.has<Connection>()) {
    store = AuthStore(
      app.container.make<Connection>(),
      app.container.make<RethinkDb>(),
      database: databaseName(app.configuration),
    );
  }
  var api = AuthApi(
    config,
    store,
    render: app.viewGenerator,
    logger: app.logger,
  );
  app.container.registerSingleton<AuthApi>(api);
  app.fallback(api.handleRequest);
}
