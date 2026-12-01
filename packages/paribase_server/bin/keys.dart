import 'dart:convert';
import 'dart:io';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:paribase_server/src/auth/random.dart';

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
  // Made readable by its owner only before the key is written to it. The
  // image of the Containerfile has no `chmod`: the key is then left as the
  // umask makes it, and the command to run on the host is printed.
  file.createSync(exclusive: true);
  var restricted = Platform.isWindows || _restrict(file);
  file.writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(key.toJson()),
  );
  if (!restricted) {
    stderr.writeln(
      'Could not make ${file.path} readable by its owner only. Run '
      '`chmod 600 <the file>` where it is stored.\n',
    );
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

The admin key, to keep out of the repository (PARIBASE_AUTH_ADMIN_KEYS):

  $adminKey''');
}

/// Makes [file] readable and writable by its owner only, with `chmod 600`.
/// Returns whether it is: without `chmod`, whether the umask made it so, as
/// `podman run --umask 0077` does.
bool _restrict(File file) {
  try {
    if (Process.runSync('chmod', ['600', file.path]).exitCode == 0) {
      return true;
    }
  } on ProcessException {
    // No `chmod`, as in the image of the Containerfile.
  }
  return file.statSync().mode & 0x3f == 0; // No group or other bits (077).
}
