// Declare services here!
import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';

import '../database/errors.dart';
import '../database/paths.dart';

/// The tables of the services, which `bin/migrate.dart up` creates, as
/// RethinkDB does not create them when they are first written to. Add the
/// table of each service of [configureServer] here.
const tables = <String>[];

/// The tables that `bin/migrate.dart up` creates: [tables], then those of
/// `database.tables` in [configuration], such as the tables of the database
/// API, without repeating any.
///
/// `database.tables` is a list of table names, which the database API
/// accepts as top-level keys: up to 64 letters, digits and underscores, not
/// starting with an underscore. It can be set without rebuilding, as
/// `PARIBASE__DATABASE__TABLES=[users, posts]`. Throws a [FormatException]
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

/// Mounts the application's own services, with `app.use`. There are none
/// yet: the database API and the Auth API are configured apart, in
/// `lib/src/database/` and `lib/src/auth/`.
///
/// A service serves a REST API, and its events over the WebSockets of `/ws`
/// (`config/plugins/websocket.dart`). Neither the rules of the database API
/// nor its tokens apply to services: check requests in the service's own
/// hooks. For one over a RethinkDB table, with `angel3_rethinkdb`:
///
/// ```dart
/// if (app.container.has<Connection>()) {
///   var r = app.container.make<RethinkDb>();
///   var connection = app.container.make<Connection>();
///   app.use('/api/notes', NotesService(connection, r.table('notes')));
/// }
///
/// class NotesService extends RethinkService {
///   NotesService(super.connection, super.table);
///
///   // The connection is replaced when it is lost: a `RethinkService` keeps
///   // the one it is given.
///   @override
///   Connection get connection => ConnectionKeeper.currentOf(super.connection);
/// }
/// ```
///
/// The changefeed of a `RethinkService` ends with its connection: call
/// `listenToQuery` to start it again.
///
/// and add `notes` to [tables]. Without a `Connection`, the server could not
/// connect to the database when it started (see `config/plugins/rethinkdb.dart`).
///
/// Read more here:
/// * https://angel3-docs.dukefirehawk.com/guides/service-basics
/// * https://pub.dev/packages/angel3_rethinkdb
Future<void> configureServer(Angel app) async {}
