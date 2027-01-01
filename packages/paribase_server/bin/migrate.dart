import 'dart:io';

import 'package:angel3_configuration/angel3_configuration.dart';
import 'package:angel3_production/angel3_production.dart' show Runner;
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:file/local.dart';
import 'package:paribase_server/src/auth/store.dart';
import 'package:paribase_server/src/config/plugins/rethinkdb.dart';
import 'package:paribase_server/src/services/services.dart' show tablesToCreate;
import 'package:paribase_server/src/config/config.dart'
    show configurationEnvPrefix, environmentName;

/// Creates the database and the tables of the services, which RethinkDB does
/// not create when they are first written to:
///
///     dart bin/migrate.dart up
///
/// It reads the production configuration unless `ANGEL_ENV` names another, as
/// the server of `bin/prod.dart` does.
///
/// It only adds what is missing, so it can be run again, as after adding a
/// table to `tables` in `lib/src/services/services.dart`, or to
/// `database.tables` in `config/` (`PARIBASE__DATABASE__TABLES=[users,
/// posts]`), which needs no rebuild.
void main(List<String> args) async {
  if (args.length != 1 || args.first != 'up') {
    stderr.writeln('Usage: dart bin/migrate.dart up');
    exitCode = 64;
    return;
  }

  var configuration = await loadStandaloneConfiguration(
    const LocalFileSystem(),
    overrideEnvironmentName: environmentName(
      const LocalFileSystem(),
      Runner.environment.value,
    ),
    envPrefix: configurationEnvPrefix,
  );
  var database = databaseName(configuration);
  // Checked before connecting, so that a mistake in it changes nothing.
  List<String> tables;
  try {
    tables = tablesToCreate(configuration);
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    exitCode = 78; // EX_CONFIG
    return;
  }
  var r = RethinkDb();
  var connection = await connectToRethinkDb(configuration);

  try {
    var databases = await r.dbList().run(connection) as List;
    if (!databases.contains(database)) {
      await r.dbCreate(database).run(connection);
      print('Created the database "$database".');
    }

    var existing = await r.db(database).tableList().run(connection) as List;
    for (var table in tables) {
      if (!existing.contains(table)) {
        await r.db(database).tableCreate(table).run(connection);
        print('Created the table "$table".');
      }
    }
    // The rules of the database API.
    existing = await r.db(database).tableList().run(connection) as List;
    if (!existing.contains('_rules')) {
      await r.db(database).tableCreate('_rules').run(connection);
      print('Created the table "_rules".');
    }
    // The tables of the Auth API, and their indexes.
    await AuthStore(connection, r, database: database).ensureTables();
    print('The database "$database" is up to date.');
  } finally {
    connection.close();
  }
}
