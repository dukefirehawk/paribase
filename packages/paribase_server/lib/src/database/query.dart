import 'dart:convert';

import 'errors.dart';
import 'paths.dart';
import 'values.dart';

/// The query parameters of a `GET`.
const queryParameters = {
  'orderBy',
  'startAt',
  'startAfter',
  'endAt',
  'endBefore',
  'equalTo',
  'limitToFirst',
  'limitToLast',
};

/// What the children of a query are ordered by.
sealed class OrderBy {
  const OrderBy();
}

/// `orderBy="$key"`.
class OrderByKey extends OrderBy {
  const OrderByKey();
}

/// `orderBy="$value"`.
class OrderByValue extends OrderBy {
  const OrderByValue();
}

/// `orderBy="<child path>"`.
class OrderByChild extends OrderBy {
  final List<String> path;

  const OrderByChild(this.path);
}

/// A bound of a query: its value, and whether children equal to it are kept.
class Bound {
  final Object? value;
  final bool inclusive;

  const Bound(this.value, {required this.inclusive});
}

/// A query on the children of a value, as the Firebase Realtime Database
/// REST API's query parameters give it.
class DatabaseQuery {
  final OrderBy orderBy;
  final Bound? start;
  final Bound? end;
  final int? limitToFirst;
  final int? limitToLast;

  const DatabaseQuery(
    this.orderBy, {
    this.start,
    this.end,
    this.limitToFirst,
    this.limitToLast,
  });

  /// Parses the query parameters, or returns `null` if there are none.
  static DatabaseQuery? parse(Map<String, String> parameters) {
    if (!queryParameters.any(parameters.containsKey)) return null;

    var orderByJson = parameters['orderBy'];
    if (orderByJson == null) {
      throw const DatabaseException.badRequest(
        'orderBy must be defined when other query parameters are defined.',
      );
    }
    var orderBy = switch (_decode('orderBy', orderByJson)) {
      r'$key' => const OrderByKey(),
      r'$value' => const OrderByValue(),
      r'$priority' => throw const DatabaseException.badRequest(
        r'orderBy="$priority" is not supported: there are no priorities.',
      ),
      String path when path.isNotEmpty => OrderByChild(_childPath(path)),
      _ => throw const DatabaseException.badRequest(
        'orderBy must be a JSON string: "\$key", "\$value" or a child path.',
      ),
    };

    Bound? bound(String inclusive, String exclusive) {
      var a = parameters[inclusive], b = parameters[exclusive];
      if (a != null && b != null) {
        throw DatabaseException.badRequest(
          '$inclusive and $exclusive cannot both be defined.',
        );
      }
      if (a == null && b == null) return null;
      var name = a != null ? inclusive : exclusive;
      return Bound(_boundValue(name, a ?? b!, orderBy), inclusive: a != null);
    }

    var start = bound('startAt', 'startAfter');
    var end = bound('endAt', 'endBefore');
    var equalTo = parameters['equalTo'];
    if (equalTo != null) {
      if (start != null || end != null) {
        throw const DatabaseException.badRequest(
          'equalTo cannot be defined with startAt, startAfter, endAt or '
          'endBefore.',
        );
      }
      var value = _boundValue('equalTo', equalTo, orderBy);
      start = end = Bound(value, inclusive: true);
    }

    var first = _limit(parameters, 'limitToFirst');
    var last = _limit(parameters, 'limitToLast');
    if (first != null && last != null) {
      throw const DatabaseException.badRequest(
        'limitToFirst and limitToLast cannot both be defined.',
      );
    }

    return DatabaseQuery(
      orderBy,
      start: start,
      end: end,
      limitToFirst: first,
      limitToLast: last,
    );
  }

  /// The children of [value] that the query keeps, or `null` if there are
  /// none, or if [value] is not an object.
  Object? apply(Object? value) {
    if (value is! Map) return null;
    var children = [
      for (var MapEntry(:key, value: child) in value.entries)
        (key: key as String, value: child, sortValue: _sortValue(child)),
    ];

    int compare(Object? a, Object? b) => orderBy is OrderByKey
        ? compareKeys(a as String, b as String)
        : compareValues(a, b);

    children.sort((a, b) {
      if (orderBy is OrderByKey) return compareKeys(a.key, b.key);
      var byValue = compareValues(a.sortValue, b.sortValue);
      return byValue != 0 ? byValue : compareKeys(a.key, b.key);
    });

    var kept = children.where((child) {
      var sortValue = orderBy is OrderByKey ? child.key : child.sortValue;
      if (start case var start?) {
        var c = compare(sortValue, start.value);
        if (c < 0 || (c == 0 && !start.inclusive)) return false;
      }
      if (end case var end?) {
        var c = compare(sortValue, end.value);
        if (c > 0 || (c == 0 && !end.inclusive)) return false;
      }
      return true;
    }).toList();

    if (limitToFirst case var n? when kept.length > n) {
      kept = kept.sublist(0, n);
    }
    if (limitToLast case var n? when kept.length > n) {
      kept = kept.sublist(kept.length - n);
    }

    if (kept.isEmpty) return null;
    return {for (var child in kept) child.key: child.value};
  }

  Object? _sortValue(Object? child) => switch (orderBy) {
    OrderByKey() => null,
    OrderByValue() => child,
    OrderByChild(:var path) => getAt(child, path),
  };
}

Object? _decode(String name, String json) {
  try {
    return jsonDecode(json);
  } on FormatException {
    throw DatabaseException.badRequest(
      '$name must be JSON: strings are quoted, as $name="text".',
    );
  }
}

List<String> _childPath(String path) {
  var keys = splitPath(path);
  for (var key in keys) {
    // Any depth but 1 and 2, whose keys have more rules than a child's.
    checkKey(key, depth: 3);
  }
  if (keys.isEmpty) {
    throw DatabaseException.badRequest('Invalid orderBy child path: $path');
  }
  return keys;
}

Object? _boundValue(String name, String json, OrderBy orderBy) {
  var value = _decode(name, json);
  if (orderBy is OrderByKey) {
    if (value is! String) {
      throw DatabaseException.badRequest(
        '$name must be a string when orderBy is "\$key".',
      );
    }
  } else if (value is Map || value is List) {
    throw DatabaseException.badRequest(
      '$name must be a string, a number, a boolean or null.',
    );
  }
  return value;
}

int? _limit(Map<String, String> parameters, String name) {
  var text = parameters[name];
  if (text == null) return null;
  var value = int.tryParse(text);
  if (value == null || value < 1) {
    throw DatabaseException.badRequest('$name must be a positive integer.');
  }
  return value;
}
