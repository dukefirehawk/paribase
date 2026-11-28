import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../config/plugins/rethinkdb.dart' show databaseName;
import 'handler.dart';
import 'store.dart';

export 'errors.dart';
export 'handler.dart';
export 'store.dart';
export 'watch.dart';

/// Serves the Firebase Realtime Database REST API (`docs/api-spec.md`) at
/// every path ending in `.json`, if `enabled` is set in the `database`
/// section of the configuration.
///
/// It is off by default: until authentication is implemented, anyone who can
/// reach the server can read and write the whole database.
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

  var api = DatabaseApi(
    store,
    maxBodyBytes: config['max_body_bytes'] as int? ?? 16 * 1024 * 1024,
    logger: app.logger,
  );
  app.fallback(api.handleRequest);
}
