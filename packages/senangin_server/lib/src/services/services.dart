// Declare services here!
import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_rethinkdb/angel3_rethinkdb.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../database/errors.dart';
import '../database/paths.dart';

/// The tables of the services, which `bin/migrate.dart up` creates, as
/// RethinkDB does not create them when they are first written to.
const tables = ['sample'];

/// The tables that `bin/migrate.dart up` creates: [tables], then those of
/// `database.tables` in [configuration], such as the tables of the database
/// API, without repeating any.
///
/// `database.tables` is a list of table names, which the database API
/// accepts as top-level keys: up to 64 letters, digits and underscores, not
/// starting with an underscore. It can be set without rebuilding, as
/// `SENANGIN__DATABASE__TABLES=[users, posts]`. Throws a [FormatException]
/// if it is not such a list.
List<String> tablesToCreate(Map configuration) {
  var database = configuration['database'];
  var extra = database is Map ? database['tables'] : null;
  if (extra == null) return tables;
  if (extra is! List) {
    throw FormatException(
      'database.tables must be a list of table names, as [users, posts], '
      'not "$extra".',
    );
  }
  var result = [...tables];
  for (var table in extra) {
    if (table is! String) {
      throw FormatException(
        'database.tables must be a list of table names, not "$table".',
      );
    }
    try {
      checkKey(table, depth: 1);
    } on DatabaseException catch (e) {
      throw FormatException('database.tables: ${e.message}');
    }
    if (!result.contains(table)) result.add(table);
  }
  return result;
}

/// Configure our application to use *services*.
/// Services must be wired to the app via `app.use`.
///
/// They provide many benefits, such as instant REST API generation,
/// and respond to both REST and WebSockets.
///
/// Read more here:
/// * https://angel3-docs.dukefirehawk.com/guides/service-basics
/// * https://pub.dev/packages/angel3_rethinkdb
Future configureServer(Angel app) async {
  // The sample records, stored in the `sample` table: `GET`, `POST`, `PATCH`,
  // `PUT` and `DELETE` on `/api/sample` and `/api/sample/:id`.
  //
  // The service also listens to the table's changefeed, so a change made by
  // anyone, in any instance of the server, fires the `afterCreated`,
  // `afterUpdated` and `afterRemoved` events of
  // `app.findHookedService('api/sample')`, e.g. to push it to clients over
  // WebSockets with `angel3_websocket`.
  if (app.container.has<Connection>()) {
    var r = app.container.make<RethinkDb>();
    var connection = app.container.make<Connection>();
    app.use('/api/sample', RethinkService(connection, r.table('sample')));
  } else {
    // The server could not connect to the database when it started (see
    // `config/plugins/rethinkdb.dart`).
    Never unavailable(RequestContext req, ResponseContext res) =>
        throw AngelHttpException(
          statusCode: 503,
          message: 'The database is not available.',
        );
    app
      ..all('/api/sample', unavailable)
      ..all('/api/sample/:id', unavailable);
  }
}
