import 'package:angel3_configuration/angel3_configuration.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:file/local.dart';
import 'package:paribase_server/src/config/config.dart' as config;
import 'package:paribase_server/src/services/services.dart';
import 'package:test/test.dart';

void main() {
  test('a server in production does not use the development rules', () async {
    var app = Angel(environment: const AngelEnvironment('production'));
    await app.configure(config.configureServer(const LocalFileSystem()));
    expect(app.configuration['debug'], false);
    expect(app.configuration['database']['default_rules'], 'authenticated');
    await app.close();
  });

  group('tablesToCreate', () {
    test('without database.tables, the tables of the services', () {
      expect(tablesToCreate({}), tables);
      expect(tablesToCreate({'database': {}}), tables);
      expect(
        tablesToCreate({
          'database': {'tables': []},
        }),
        tables,
      );
    });

    test('adds database.tables after the services\', once each', () {
      expect(
        tablesToCreate({
          'database': {
            'tables': ['users', 'posts', 'users'],
          },
        }),
        [...tables, 'users', 'posts'],
      );
    });

    test('refuses what is not a list of table names', () {
      for (var value in [
        'users,posts',
        ['_rules'],
        ['bad-name'],
        ['a' * 65],
        [''],
        [42],
      ]) {
        expect(
          () => tablesToCreate({
            'database': {'tables': value},
          }),
          throwsFormatException,
          reason: '$value',
        );
      }
    });

    test('is set by PARIBASE__DATABASE__TABLES, as a YAML list', () async {
      var configuration = await loadStandaloneConfiguration(
        const LocalFileSystem(),
        envPrefix: config.configurationEnvPrefix,
        environment: {'PARIBASE__DATABASE__TABLES': '[users, posts]'},
      );
      expect(tablesToCreate(configuration), [...tables, 'users', 'posts']);
    });
  });
}
