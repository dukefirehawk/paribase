import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

final _random = Random.secure();

/// [length] cryptographically secure random bytes.
Uint8List randomBytes(int length) =>
    Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

/// [length] random bytes, in base64url without padding.
String randomToken([int length = 32]) =>
    base64Url.encode(randomBytes(length)).replaceAll('=', '');

const _uidAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

/// Whether [a] and [b] are equal, in a time that does not depend on where they
/// differ, as of keys and hashes compared with secrets.
bool constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// A new uid: 28 random characters of `[A-Za-z0-9]`, as Firebase's.
String newUid() => String.fromCharCodes(
  List.generate(28, (_) => _uidAlphabet.codeUnitAt(_random.nextInt(62))),
);
