import 'dart:io';

import 'package:file/local.dart';
import 'package:paribase_server/src/config/config.dart';
import 'package:test/test.dart';

void main() {
  test('ANGEL_ENV of config/.env names the environment', () {
    var previous = Directory.current;
    var project = Directory.systemTemp.createTempSync('paribase_env');
    Directory('${project.path}/config').createSync();
    Directory.current = project;
    addTearDown(() {
      Directory.current = previous;
      project.deleteSync(recursive: true);
    });
    const files = LocalFileSystem();
    var file = File('config/.env');

    expect(environmentName(files, 'production'), 'production');
    file.writeAsStringSync('OTHER=1\n');
    expect(environmentName(files, 'production'), 'production');
    file.writeAsStringSync('ANGEL_ENV=staging\n');
    expect(environmentName(files, 'production'), 'staging');
  }, skip: Platform.environment.containsKey('ANGEL_ENV') ? 'ANGEL_ENV' : false);
}
