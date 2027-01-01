import 'package:paribase_server/src/database/errors.dart';
import 'package:paribase_server/src/database/query.dart';
import 'package:paribase_server/src/database/store.dart';
import 'package:paribase_server/src/database/values.dart';
import 'package:test/test.dart';

final throwsBadRequest = throwsA(
  isA<DatabaseException>().having((e) => e.statusCode, 'statusCode', 400),
);

Object? run(Map<String, String> parameters, Object? value) =>
    DatabaseQuery.parse(parameters)!.apply(value);

void main() {
  var scores = {
    'alice': {'score': 30, 'name': 'Alice'},
    'bob': {'score': 10, 'name': 'Bob'},
    'carol': {'score': 20, 'name': 'Carol'},
    'dave': {'name': 'Dave'},
    'erin': {'score': 'high', 'name': 'Erin'},
  };

  group('DatabaseQuery.parse', () {
    test('is null without query parameters', () {
      expect(DatabaseQuery.parse({'print': 'pretty'}), isNull);
    });

    test('rejects invalid queries', () {
      for (var parameters in <Map<String, String>>[
        {'limitToFirst': '1'},
        {'orderBy': r'$key'},
        {'orderBy': '"\$priority"'},
        {'orderBy': '""'},
        {'orderBy': '1'},
        {'orderBy': '"a.b"'},
        {'orderBy': '"score"', 'startAt': '{"a": 1}'},
        {'orderBy': '"\$key"', 'startAt': '1'},
        {'orderBy': '"score"', 'startAt': '1', 'startAfter': '2'},
        {'orderBy': '"score"', 'endAt': '1', 'endBefore': '2'},
        {'orderBy': '"score"', 'equalTo': '1', 'startAt': '1'},
        {'orderBy': '"score"', 'limitToFirst': '1', 'limitToLast': '1'},
        {'orderBy': '"score"', 'limitToFirst': '0'},
        {'orderBy': '"score"', 'limitToLast': 'x'},
      ]) {
        expect(
          () => DatabaseQuery.parse(parameters),
          throwsBadRequest,
          reason: '$parameters',
        );
      }
    });
  });

  group('orderBy a child', () {
    test('orders null, then numbers, then strings', () {
      expect(
        (run({'orderBy': '"score"', 'limitToFirst': '3'}, scores) as Map).keys,
        ['dave', 'bob', 'carol'],
      );
      expect(
        (run({'orderBy': '"score"', 'limitToLast': '2'}, scores) as Map).keys,
        ['alice', 'erin'],
      );
    });

    test('filters by bounds', () {
      expect(
        (run({'orderBy': '"score"', 'startAt': '20'}, scores) as Map).keys,
        ['carol', 'alice', 'erin'],
      );
      expect(
        (run({
          'orderBy': '"score"',
          'startAfter': '20',
          'endAt': '30',
        }, scores) as Map).keys,
        ['alice'],
      );
      expect(
        (run({'orderBy': '"score"', 'endBefore': '20'}, scores) as Map).keys,
        ['dave', 'bob'],
      );
      expect(run({'orderBy': '"score"', 'equalTo': '10'}, scores), {
        'bob': {'score': 10, 'name': 'Bob'},
      });
      expect(run({'orderBy': '"score"', 'equalTo': 'null'}, scores), {
        'dave': {'name': 'Dave'},
      });
      expect(run({'orderBy': '"score"', 'equalTo': '99'}, scores), isNull);
    });

    test('follows nested paths', () {
      var users = {
        'a': {
          'address': {'city': 'Ipoh'},
        },
        'b': {
          'address': {'city': 'Alor Setar'},
        },
      };
      expect(run({'orderBy': '"address/city"', 'equalTo': '"Ipoh"'}, users), {
        'a': {
          'address': {'city': 'Ipoh'},
        },
      });
    });

    test('breaks ties by key', () {
      var value = {'b': 1, 'a': 1, '2': 1, '10': 1};
      expect(
        (run({'orderBy': '"x"', 'limitToFirst': '3'}, value) as Map).keys,
        ['2', '10', 'a'],
      );
    });
  });

  test(r'orderBy $key orders integer keys first', () {
    var value = {'b': 1, 'a': 1, '10': 1, '9': 1};
    expect(
      (run({'orderBy': r'"$key"', 'limitToFirst': '3'}, value) as Map).keys,
      ['9', '10', 'a'],
    );
    expect(run({'orderBy': r'"$key"', 'startAt': '"a"'}, value), {
      'a': 1,
      'b': 1,
    });
  });

  test(r'orderBy $value orders by type, then value', () {
    var value = {
      'o': {'x': 1},
      's': 'text',
      'n': 5,
      't': true,
      'f': false,
    };
    expect(
      (run({'orderBy': r'"$value"', 'limitToFirst': '5'}, value) as Map).keys,
      ['f', 't', 'n', 's', 'o'],
    );
    expect(
      run({'orderBy': r'"$value"', 'startAt': '"a"', 'endAt': '"z"'}, value),
      {'s': 'text'},
    );
  });

  test('a query on a value that is not an object is null', () {
    expect(run({'orderBy': r'"$key"'}, 'text'), isNull);
    expect(run({'orderBy': r'"$key"'}, null), isNull);
  });

  group('server values', () {
    test('timestamps are replaced by the time of the request', () {
      expect(
        normalize({
          'at': {'.sv': 'timestamp'},
        }, now: 1234),
        {'at': 1234},
      );
    });

    test('increments add to the current number', () {
      var value = normalize({
        'n': {
          '.sv': {'increment': 2},
        },
        'm': {
          '.sv': {'increment': 1.5},
        },
      });
      expect(value, {'n': const Increment(2), 'm': const Increment(1.5)});
      expect(resolveIncrements(value, {'n': 40, 'm': 'text'}), {
        'n': 42,
        'm': 1.5,
      });
    });

    test('other server values are rejected', () {
      for (var value in [
        {'.sv': 'now'},
        {'.sv': 'timestamp', 'x': 1},
        {
          '.sv': {'increment': 'x'},
        },
        {
          '.sv': {'increment': 1, 'by': 2},
        },
      ]) {
        expect(() => normalize(value), throwsBadRequest, reason: '$value');
      }
    });
  });

  group('ETags', () {
    test('are the same however the value was read', () {
      expect(etagOf({'b': 1.0, 'a': 'x'}), etagOf({'a': 'x', 'b': 1}));
      expect(etagOf({'a': 1}), isNot(etagOf({'a': 2})));
      expect(etagOf(null), 'null_etag');
    });

    test('applyWrites changes neither the value nor what is written', () {
      var root = {
        'a': {'b': 1, 'c': 2},
      };
      var given = {'x': 1};
      var result = applyWrites(root, [
        PathWrite(['a', 'b'], 3),
        PathWrite(['a', 'c'], null),
        PathWrite(['d'], given),
        PathWrite(['d', 'y'], 2),
      ]);
      expect(result.value, {
        'a': {'b': 3},
        'd': {'x': 1, 'y': 2},
      });
      expect(result.written, [
        3,
        null,
        {'x': 1},
        2,
      ]);
      expect(root, {
        'a': {'b': 1, 'c': 2},
      });
      expect(given, {'x': 1});
    });

    test('applyWrites checks them', () {
      var root = {
        'a': {'b': 1},
      };
      expect(
        applyWrites(root, [
          PathWrite(['a', 'b'], 2, ifMatch: etagOf(1)),
        ]).value,
        {
          'a': {'b': 2},
        },
      );
      expect(
        () => applyWrites(root, [
          PathWrite(['a', 'b'], 2, ifMatch: etagOf(3)),
        ]),
        throwsA(
          isA<PreconditionFailed>().having((e) => e.current, 'current', 1),
        ),
      );
    });
  });
}
