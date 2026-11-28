import 'dart:convert';
import 'dart:io';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:senangin_server/src/auth/random.dart';

/// Generates the keys of the Auth API (docs/auth-spec.md, 6):
///
///     dart bin/keys.dart [--out config/keys]
///
/// It writes a new signing key, a private JSON Web Key, to the directory,
/// which `.gitignore` keeps out of the repository, and prints a new API key
/// and admin key, with the configuration that uses them.
void main(List<String> args) {
  var out = 'config/keys';
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--out' && i + 1 < args.length) {
      out = args[++i];
    } else {
      stderr.writeln('Usage: dart bin/keys.dart [--out <directory>]');
      exitCode = 64;
      return;
    }
  }

  var now = DateTime.now().toUtc();
  var date =
      '${now.year}${'${now.month}'.padLeft(2, '0')}${'${now.day}'.padLeft(2, '0')}';
  var keyId = 'auth-$date-${randomToken(4)}';
  var key = OpenIdSigningKey.generate(keyId: keyId);
  var file = File('$out/$keyId.json');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(key.toJson()),
  );
  if (!Platform.isWindows) {
    Process.runSync('chmod', ['600', file.path]);
  }

  var apiKey = randomToken(24);
  var adminKey = randomToken(32);
  print('''
Wrote the signing key ${file.path}. Keep it secret: it signs ID tokens.

In config/<environment>.yaml:

auth:
  enabled: true
  api_keys: ["$apiKey"]
  signing_keys: ["${file.path}"]

The admin key, to keep out of the repository (SENANGIN_AUTH_ADMIN_KEYS):

  $adminKey''');
}
