// Values as the database API stores and returns them (see the server's
// `docs/api-spec.md`, 2.3), to keep a streamed value up to date.

/// [value] with arrays as objects keyed by index, and without `null`s or
/// empty objects.
Object? normalize(Object? value) {
  if (value is List) {
    return normalize({for (var i = 0; i < value.length; i++) '$i': value[i]});
  }
  if (value is Map) {
    var result = <String, Object?>{};
    value.forEach((key, child) {
      var normalized = normalize(child);
      if (normalized != null) result['$key'] = normalized;
    });
    return result.isEmpty ? null : result;
  }
  return value;
}

/// [root], normalised, with the value at [keys] replaced by [value].
Object? setAt(Object? root, List<String> keys, Object? value) {
  if (keys.isEmpty) return normalize(value);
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

/// [value] as the server returns it: objects whose keys are array indices,
/// more than half of them present, as arrays.
Object? present(Object? value) {
  if (value is! Map) return value;
  var keys = value.keys.cast<String>().toList();
  var indices = [for (var key in keys) _index(key)];
  if (keys.isNotEmpty && !indices.contains(null)) {
    var length = indices.cast<int>().reduce((a, b) => a > b ? a : b) + 1;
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

final _canonicalIndex = RegExp(r'^(0|[1-9][0-9]{0,9})$');

int? _index(String key) {
  if (!_canonicalIndex.hasMatch(key)) return null;
  var value = int.parse(key);
  return value <= 0x7fffffff ? value : null;
}

/// The keys of [path], as `users/alice` has `users` and `alice`.
List<String> keysOf(String path) =>
    path.split('/').where((key) => key.isNotEmpty).toList();
