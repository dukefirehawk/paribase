import 'package:angel3_configuration/angel3_configuration.dart';
import 'package:file/local.dart';
import 'package:senangin_server/src/config/config.dart'
    show configurationEnvPrefix;
import 'package:senangin_server/src/services/services.dart';
import 'package:test/test.dart';

void main() {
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
            'tables': ['users', 'posts', 'users', tables.first],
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

    test('is set by SENANGIN__DATABASE__TABLES, as a YAML list', () async {
      var configuration = await loadStandaloneConfiguration(
        const LocalFileSystem(),
        envPrefix: configurationEnvPrefix,
        environment: {'SENANGIN__DATABASE__TABLES': '[users, posts]'},
      );
      expect(tablesToCreate(configuration), [...tables, 'users', 'posts']);
    });
  });
}
