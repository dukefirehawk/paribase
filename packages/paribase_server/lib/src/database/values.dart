import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'errors.dart';
import 'paths.dart';

/// Normalises a written JSON value at [depth] (the number of keys of its path)
/// as the Firebase Realtime Database stores it:
///
/// * `null` children are dropped, and objects left without children are
///   removed, so a value that ends up empty is `null`;
/// * arrays are stored as objects keyed by their indices;
/// * every key is checked with [checkKey], for its depth;
/// * the server value `{".sv": "timestamp"}` is replaced by [now], in
///   milliseconds since the epoch, and `{".sv": {"increment": n}}` by an
///   [Increment], which [resolveIncrements] replaces once the current value is
///   known.
Object? normalize(Object? value, {int depth = 0, int? now}) {
  if (value == null || value is String || value is bool) return value;
  if (value is num) {
    if (!value.isFinite) {
      throw const DatabaseException.badRequest('Numbers must be finite.');
    }
    return value;
  }
  if (value is List) {
    return normalize(
      {for (var i = 0; i < value.length; i++) '$i': value[i]},
      depth: depth,
      now: now,
    );
  }
  if (value is Map) {
    if (value.containsKey('.sv')) return _serverValue(value, now);
    var result = <String, Object?>{};
    value.forEach((key, child) {
      if (key is! String) {
        throw const DatabaseException.badRequest('Keys must be strings.');
      }
      checkKey(key, depth: depth + 1);
      var normalized = normalize(child, depth: depth + 1, now: now);
      if (normalized != null) result[key] = normalized;
    });
    return result.isEmpty ? null : result;
  }
  throw DatabaseException.badRequest('Invalid value: $value');
}

Object _serverValue(Map value, int? now) {
  var sv = value['.sv'];
  if (value.length == 1) {
    if (sv == 'timestamp') return now ?? DateTime.now().millisecondsSinceEpoch;
    if (sv is Map && sv.length == 1) {
      var by = sv['increment'];
      if (by is num && by.isFinite) return Increment(by);
    }
  }
  throw DatabaseException.badRequest(
    'Invalid server value: ${_json(value)}. Server values are '
    '{".sv": "timestamp"} and {".sv": {"increment": <number>}}.',
  );
}

String _json(Object? value) {
  try {
    return canonicalJson(value);
  } catch (_) {
    return '$value';
  }
}

/// The server value `{".sv": {"increment": by}}`, in a normalised value: the
/// current number at its path plus [by], or [by] if there is no number.
class Increment {
  final num by;

  const Increment(this.by);

  @override
  bool operator ==(Object other) => other is Increment && other.by == by;

  @override
  int get hashCode => by.hashCode;

  @override
  String toString() => 'Increment($by)';
}

/// Replaces each [Increment] of a normalised [value] by the result of adding
/// it to the value at its path in [current], the value being replaced.
Object? resolveIncrements(Object? value, Object? current) {
  if (value is Increment) {
    return current is num ? current + value.by : value.by;
  }
  if (value is Map && containsIncrement(value)) {
    return {
      for (var MapEntry(:key, value: child) in value.entries)
        key as String: resolveIncrements(
          child,
          current is Map ? current[key] : null,
        ),
    };
  }
  return value;
}

/// Whether a normalised [value] contains an [Increment].
bool containsIncrement(Object? value) =>
    value is Increment || (value is Map && value.values.any(containsIncrement));

/// The ETag of a stored value: the base64 of the SHA-1 of its
/// [canonicalJson], or `null_etag` for `null`.
String etagOf(Object? value) {
  if (value == null) return 'null_etag';
  return base64.encode(sha1.convert(utf8.encode(canonicalJson(value))).bytes);
}

/// JSON with the keys of objects in the order of [compareKeys], no
/// whitespace, and numbers without a fraction written as integers (`1`, not
/// `1.0`), so that a value has one encoding whichever way it was read.
String canonicalJson(Object? value) {
  var buffer = StringBuffer();
  void write(Object? value) {
    if (value is Map) {
      var keys = value.keys.cast<String>().toList()..sort(compareKeys);
      buffer.write('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) buffer.write(',');
        buffer
          ..write(jsonEncode(keys[i]))
          ..write(':');
        write(value[keys[i]]);
      }
      buffer.write('}');
    } else if (value is double &&
        value == value.truncateToDouble() &&
        value.abs() < 9007199254740992) {
      buffer.write(value.toInt());
    } else {
      buffer.write(jsonEncode(value));
    }
  }

  write(value);
  return buffer.toString();
}

/// Orders values as the Firebase Realtime Database orders children by value:
/// `null`, then `false`, `true`, numbers in ascending order, strings by their
/// UTF-16 code units, and objects, which are all equal to each other.
int compareValues(Object? a, Object? b) {
  var rank = _rank(a).compareTo(_rank(b));
  if (rank != 0) return rank;
  if (a is num && b is num) return a.compareTo(b);
  if (a is String && b is String) return a.compareTo(b);
  return 0;
}

int _rank(Object? value) => switch (value) {
  null => 0,
  false => 1,
  true => 2,
  num() => 3,
  String() => 4,
  _ => 5,
};

/// Returns [root] with the value at [keys] below it replaced by [value],
/// which is normalised. Objects are copied, not changed. Missing objects on
/// the way are created, and a value that is not an object is replaced by
/// one. Objects left empty, as when [value] is `null`, are removed.
///
/// Several values are set in a row with one identity set of [copies], to
/// which the copies made are added: they are changed rather than copied
/// again, which would take as long for each value as the object is large.
Object? setAt(
  Object? root,
  List<String> keys,
  Object? value, {
  Set<Object>? copies,
}) {
  if (keys.isEmpty) return value;
  Map<String, Object?> map;
  if (root is Map<String, Object?> && copies != null && copies.contains(root)) {
    map = root;
  } else {
    map = root is Map ? Map.of(root.cast()) : {};
    copies?.add(map);
  }
  var child = setAt(map[keys.first], keys.sublist(1), value, copies: copies);
  if (child == null) {
    map.remove(keys.first);
  } else {
    map[keys.first] = child;
  }
  return map.isEmpty ? null : map;
}

/// The value at [keys] below [root], or `null`.
Object? getAt(Object? root, List<String> keys) {
  Object? value = root;
  for (var key in keys) {
    if (value is! Map) return null;
    value = value[key];
  }
  return value;
}

/// The value as `shallow=true` returns it: each child that is an object is
/// replaced by `true`.
Object? shallow(Object? value) {
  if (value is! Map) return value;
  return {
    for (var MapEntry(:key, value: child) in value.entries)
      key: child is Map ? true : child,
  };
}

/// The value as a response returns it: the children of objects in the order
/// of [compareKeys], and objects whose keys are array indices, at least half
/// of them present, as arrays, as the Firebase Realtime Database does.
Object? present(Object? value) {
  if (value is! Map) return value;
  var keys = value.keys.cast<String>().toList()..sort(compareKeys);

  var indices = <int>[];
  for (var key in keys) {
    var index = _arrayIndex(key);
    if (index == null) break;
    indices.add(index);
  }
  if (indices.length == keys.length && keys.isNotEmpty) {
    var length = indices.last + 1;
    if (keys.length * 2 > length) {
      var list = List<Object?>.filled(length, null);
      for (var key in keys) {
        list[int.parse(key)] = present(value[key]);
      }
      return list;
    }
  }
  return {for (var key in keys) key: present(value[key])};
}

/// Orders keys as the Firebase Realtime Database does: keys that are 32-bit
/// integers first, by their value, then the others, by their UTF-16 code
/// units.
int compareKeys(String a, String b) {
  var x = _int32(a), y = _int32(b);
  if (x != null && y != null) return x.compareTo(y);
  if (x != null) return -1;
  if (y != null) return 1;
  return a.compareTo(b);
}

final _canonicalInt = RegExp(r'^(0|-?[1-9][0-9]*)$');

int? _int32(String key) {
  if (!_canonicalInt.hasMatch(key) || key.length > 11) return null;
  var value = int.parse(key);
  return value >= -0x80000000 && value <= 0x7fffffff ? value : null;
}

int? _arrayIndex(String key) {
  var value = _int32(key);
  return value != null && value >= 0 ? value : null;
}
