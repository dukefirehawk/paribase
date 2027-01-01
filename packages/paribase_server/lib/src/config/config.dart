// Configuration of the PariBase server.

import 'package:angel3_configuration/angel3_configuration.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_jael/angel3_jael.dart';
import 'package:file/file.dart';

import 'plugins/plugins.dart' as plugins;

/// The prefix of the environment variables that override the values of
/// `config/`: `PARIBASE__<key>__<key>…`, with two underscores between the
/// keys, as `PARIBASE__AUTH__ENABLED=true` for `auth.enabled`. Values are
/// converted to the type of the one they override.
const configurationEnvPrefix = 'PARIBASE';

/// This is a perfect place to include configuration and load plug-ins.
AngelConfigurer configureServer(FileSystem fileSystem) {
  return (Angel app) async {
    // Load configuration from the `config/` directory, of the environment the
    // app runs in: `bin/prod.dart` runs it in production even when `ANGEL_ENV`
    // is not set, which would load the open rules of `development.yaml`.
    await app.configure(
      configuration(
        fileSystem,
        overrideEnvironmentName: app.environment.value,
        envPrefix: configurationEnvPrefix,
      ),
    );

    // Configure our application to render Jael templates from the `views/` directory.
    await app.configure(jael(fileSystem.directory('views')));

    // Apply another plug-ins, i.e. ones that *you* have written.
    //
    // Typically, the plugins in `lib/src/config/plugins/plugins.dart` are plug-ins
    // that add functionality specific to your application.
    //
    // If you write a plug-in that you plan to use again, or are
    // using one created by the community, include it in
    // `lib/src/config/config.dart`.
    await plugins.configureServer(app);
  };
}
