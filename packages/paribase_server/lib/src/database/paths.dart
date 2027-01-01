import 'dart:convert';

import 'errors.dart';

/// The largest key, in bytes of UTF-8.
const maxKeyBytes = 768;

/// The largest document key, in bytes of UTF-8: RethinkDB's limit for a
/// primary key.
const maxDocumentKeyBytes = 127;

/// The most keys of a path, with those nested in its value: the deepest that `belatuk_rethinkdb` can write.
/// Firebase's limit is 32.
const maxPathDepth = 20;

final _tableKey = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_]{0,63}$');

/// Parses the path of a database request, such as `/users/alice.json`, into
/// its keys (`['users', 'alice']`), decoding and checking them with
/// [checkPath]. The root, `/.json`, has no keys. Returns `null` when [path]
/// does not end in `.json`.
List<String>? parseRequestPath(String path) {
  if (!path.endsWith('.json')) return null;
  var keys = splitPath(
    path.substring(0, path.length - '.json'.length),
    decode: true,
  );
  checkPath(keys);
  return keys;
}

/// Splits [path] on `/` into keys, ignoring empty segments. With [decode],
/// each key is URL-decoded. The keys are not checked.
List<String> splitPath(String path, {bool decode = false}) {
  var keys = <String>[];
  for (var segment in path.split('/')) {
    if (segment.isEmpty) continue;
    if (decode) {
      try {
        segment = Uri.decodeComponent(segment);
      } on Object {
        throw DatabaseException.badRequest('Invalid path: $path');
      }
    }
    keys.add(segment);
  }
  return keys;
}

/// Checks the keys of a path: each must be a valid key, the first (a table)
/// a valid table key, and the second (a document) a valid document key. A
/// path has [maxPathDepth] keys at most.
void checkPath(List<String> keys) {
  if (keys.length > maxPathDepth) {
    throw const DatabaseException.badRequest(
      'A path must not have more than $maxPathDepth keys.',
    );
  }
  for (var i = 0; i < keys.length; i++) {
    checkKey(keys[i], depth: i + 1);
  }
}

/// Checks a key at [depth] in the tree, where the children of the root are at
/// depth 1 (tables) and their children at depth 2 (documents).
void checkKey(String key, {required int depth}) {
  if (depth > maxPathDepth) {
    throw const DatabaseException.badRequest(
      'The data must not be nested deeper than $maxPathDepth keys, with those '
      'of its path.',
    );
  }
  if (key.isEmpty) {
    throw const DatabaseException.badRequest('Keys must not be empty.');
  }
  var bytes = utf8.encode(key).length;
  if (bytes > maxKeyBytes) {
    throw DatabaseException.badRequest(
      'Key is longer than $maxKeyBytes bytes: ${_short(key)}',
    );
  }
  for (var unit in key.codeUnits) {
    if (unit < 32 || unit == 127 || '.\$#[]/'.codeUnits.contains(unit)) {
      throw DatabaseException.badRequest(
        'Invalid key: ${_short(key)}. Keys must not contain '
        "'.', '\$', '#', '[', ']', '/' or ASCII control characters.",
      );
    }
  }
  if (depth == 1 && !_tableKey.hasMatch(key)) {
    throw DatabaseException.badRequest(
      'Invalid top-level key: ${_short(key)}. Top-level keys are table names: '
      'up to 64 letters, digits and underscores, not starting with an '
      'underscore.',
    );
  }
  if (depth == 2 && bytes > maxDocumentKeyBytes) {
    throw DatabaseException.badRequest(
      'Second-level key is longer than $maxDocumentKeyBytes bytes: '
      '${_short(key)}',
    );
  }
}

/// Formats keys as a path, as `/users/alice`.
String formatPath(List<String> keys) => '/${keys.join('/')}';

String _short(String key) => key.length > 40 ? '${key.substring(0, 40)}…' : key;
