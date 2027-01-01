import 'dart:convert';
import 'dart:io';

import 'package:angel3_configuration/angel3_configuration.dart';
import 'package:angel3_framework/angel3_framework.dart' show angelEnv;
import 'package:file/local.dart';
import 'package:paribase_server/src/auth/tokens.dart';
import 'package:paribase_server/src/config/config.dart'
    show configurationEnvPrefix, environmentName;

/// Mints a custom token (docs/auth-spec.md, 3.4), signed with an HS256 secret
/// of `auth.custom_token_keys`, for development and scripts:
///
///     dart bin/token.dart --uid alice [--iss backend] [--claim role=editor]
///
/// It reads the development configuration unless `ANGEL_ENV` names another.
/// Sign in with it at `accounts:signInWithCustomToken`. A claim's value is
/// read as JSON if it is JSON (`--claim level=3`), and as a string otherwise.
void main(List<String> args) async {
  String? uid, iss;
  var claims = <String, Object?>{};
  for (var i = 0; i < args.length; i++) {
    var arg = args[i];
    var value = i + 1 < args.length ? args[i + 1] : null;
    if (arg == '--uid' && value != null) {
      uid = value;
      i++;
    } else if (arg == '--iss' && value != null) {
      iss = value;
      i++;
    } else if (arg == '--claim' && value != null && value.contains('=')) {
      var name = value.substring(0, value.indexOf('='));
      var text = value.substring(value.indexOf('=') + 1);
      Object? parsed;
      try {
        parsed = jsonDecode(text);
      } on FormatException {
        parsed = text;
      }
      claims[name] = parsed;
      i++;
    } else {
      uid = null;
      break;
    }
  }
  if (uid == null) {
    stderr.writeln(
      'Usage: dart bin/token.dart --uid <uid> [--iss <iss>] '
      '[--claim <name>=<value>]...',
    );
    exitCode = 64;
    return;
  }

  var configuration = await loadStandaloneConfiguration(
    const LocalFileSystem(),
    overrideEnvironmentName: environmentName(
      const LocalFileSystem(),
      angelEnv.value,
    ),
    envPrefix: configurationEnvPrefix,
  );
  var keys =
      (configuration['auth'] as Map?)?['custom_token_keys'] as Map? ?? {};
  iss ??= keys.length == 1 ? keys.keys.single as String : null;
  var secret = (keys[iss] as Map?)?['hs256_secret'];
  if (iss == null || secret is! String) {
    stderr.writeln(
      'auth.custom_token_keys has no hs256_secret'
      '${iss == null ? '' : ' for "$iss"'}: name one with --iss.',
    );
    exitCode = 1;
    return;
  }
  print(
    signCustomToken(
      iss: iss,
      secret: utf8.encode(secret),
      uid: uid,
      claims: claims,
    ),
  );
}
