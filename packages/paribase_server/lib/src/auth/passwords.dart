import 'dart:convert';
import 'dart:isolate';

import 'package:hashlib/hashlib.dart';

import 'random.dart';

/// The Argon2id parameters of new password hashes: OWASP's minimum, 19 MiB of
/// memory, 2 iterations and 1 lane, unless the configuration raises them.
const defaultPasswordSecurity = Argon2Security.owasp2;

/// Hashes [password] with Argon2id, as a PHC string
/// (`$argon2id$v=19$m=…,t=…,p=…$<salt>$<hash>`), in another isolate, as
/// hashing takes long enough to hold up other requests.
Future<String> hashPassword(
  String password, {
  Argon2Security security = defaultPasswordSecurity,
}) {
  var salt = randomBytes(16);
  var m = security.m, t = security.t, p = security.p;
  return Isolate.run(
    () => argon2id(
      utf8.encode(password),
      salt,
      hashLength: 32,
      security: Argon2Security('custom', m: m, t: t, p: p),
    ).encoded(),
  );
}

/// Whether [password] is the password of [encoded], a hash of [hashPassword],
/// checked in another isolate.
Future<bool> verifyPassword(String encoded, String password) => Isolate.run(() {
  try {
    return argon2Verify(encoded, utf8.encode(password));
  } catch (_) {
    return false;
  }
});

/// Whether [encoded] was hashed with weaker parameters than [security], so
/// that the password is hashed again when it is next given.
bool needsRehash(
  String encoded, {
  Argon2Security security = defaultPasswordSecurity,
}) {
  var match = RegExp(r'^\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$')
      .firstMatch(encoded);
  if (match == null) return true;
  var m = int.parse(match[1]!), t = int.parse(match[2]!);
  var p = int.parse(match[3]!);
  return m < security.m || t < security.t || p < security.p;
}

/// A hash of a random password, which sign-in checks the password against
/// when the email has no account, so that it takes as long either way.
Future<String> dummyPasswordHash({
  Argon2Security security = defaultPasswordSecurity,
}) => hashPassword(base64.encode(randomBytes(16)), security: security);
