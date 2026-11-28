import 'errors.dart';
import 'paths.dart';

/// Normalises a written JSON value at [depth] (the number of keys of its path)
/// as the Firebase Realtime Database stores it:
///
/// * `null` children are dropped, and objects left without children are
///   removed, so a value that ends up empty is `null`;
/// * arrays are stored as objects keyed by their indices;
/// * every key is checked with [checkKey], for its depth.
Object? normalize(Object? value, {int depth = 0}) {
  if (value == null || value is String || value is bool) return value;
  if (value is num) {
    if (!value.isFinite) {
      throw const DatabaseException.badRequest('Numbers must be finite.');
    }
    return value;
  }
  if (value is List) {
    return normalize({
      for (var i = 0; i < value.length; i++) '$i': value[i],
    }, depth: depth);
  }
  if (value is Map) {
    var result = <String, Object?>{};
    value.forEach((key, child) {
      if (key is! String) {
        throw const DatabaseException.badRequest('Keys must be strings.');
      }
      checkKey(key, depth: depth + 1);
      var normalized = normalize(child, depth: depth + 1);
      if (normalized != null) result[key] = normalized;
    });
    return result.isEmpty ? null : result;
  }
  throw DatabaseException.badRequest('Invalid value: $value');
}

/// Returns [root] with the value at [keys] below it replaced by [value],
/// which is normalised. Objects are copied, not changed. Missing objects on
/// the way are created, and a value that is not an object is replaced by
/// one. Objects left empty, as when [value] is `null`, are removed.
Object? setAt(Object? root, List<String> keys, Object? value) {
  if (keys.isEmpty) return value;
  var map = root is Map
      ? Map<String, Object?>.of(root.cast())
      : <String, Object?>{};
  var child = setAt(map[keys.first], keys.sublist(1), value);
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
