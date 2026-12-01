import 'package:paribase_server/src/database/errors.dart';
import 'package:paribase_server/src/database/paths.dart';
import 'package:paribase_server/src/database/push_ids.dart';
import 'package:paribase_server/src/database/values.dart';
import 'package:test/test.dart';

final throwsBadRequest = throwsA(
  isA<DatabaseException>().having((e) => e.statusCode, 'statusCode', 400),
);

void main() {
  group('normalize', () {
    test('drops nulls and empty objects', () {
      expect(
        normalize({
          'a': null,
          'b': {'c': null, 'd': {}},
          'e': 1,
        }),
        {'e': 1},
      );
      expect(normalize({'a': {}}), isNull);
      expect(normalize(null), isNull);
    });

    test('stores arrays as objects keyed by index', () {
      expect(normalize(['x', null, 'z']), {'0': 'x', '2': 'z'});
      expect(normalize([]), isNull);
    });

    test('checks keys for their depth', () {
      expect(() => normalize({'a.b': 1}), throwsBadRequest);
      expect(() => normalize({'user-profiles': {}}), throwsBadRequest);
      expect(normalize({'user-profiles': 1}, depth: 1), {'user-profiles': 1});
      expect(() => normalize({'x' * 128: 1}, depth: 1), throwsBadRequest);
      expect(normalize({'x' * 128: 1}, depth: 2), {'x' * 128: 1});
    });
  });

  group('setAt', () {
    test('creates missing objects', () {
      expect(setAt(null, ['a', 'b'], 1), {
        'a': {'b': 1},
      });
      expect(setAt('text', ['a'], 1), {'a': 1});
    });

    test('replaces a value and keeps its siblings', () {
      var root = {
        'a': {'b': 1, 'c': 2},
      };
      expect(setAt(root, ['a', 'b'], {'x': true}), {
        'a': {
          'b': {'x': true},
          'c': 2,
        },
      });
      expect(root, {
        'a': {'b': 1, 'c': 2},
      }, reason: 'the original is not changed');
    });

    test('removes objects left empty', () {
      expect(
        setAt(
          {
            'a': {
              'b': {'c': 1},
            },
            'd': 2,
          },
          ['a', 'b', 'c'],
          null,
        ),
        {'d': 2},
      );
      expect(setAt({'a': 1}, ['a'], null), isNull);
    });
  });

  test('getAt', () {
    var root = {
      'a': {'b': 1},
    };
    expect(getAt(root, []), root);
    expect(getAt(root, ['a', 'b']), 1);
    expect(getAt(root, ['a', 'b', 'c']), isNull);
    expect(getAt(root, ['x']), isNull);
  });

  test('shallow', () {
    expect(
      shallow({
        'a': 1,
        'b': {'c': 2},
      }),
      {'a': 1, 'b': true},
    );
    expect(shallow('text'), 'text');
  });

  group('present', () {
    test('returns objects keyed by indices as arrays', () {
      expect(present({'0': 'a', '1': 'b'}), ['a', 'b']);
      expect(present({'0': 'a', '2': 'c'}), ['a', null, 'c']);
      expect(present({'0': 'a', '5': 'f'}), {'0': 'a', '5': 'f'});
      expect(present({'1': 'a'}), {'1': 'a'});
      expect(present({'0': 'a', 'x': 'b'}), {'0': 'a', 'x': 'b'});
      expect(present({'00': 'a'}), {'00': 'a'});
    });

    test('orders keys', () {
      expect(
        (present({'b': 1, '10': 1, 'a': 1, '9': 1, '-1': 1}) as Map).keys,
        ['-1', '9', '10', 'a', 'b'],
      );
    });
  });

  group('paths', () {
    test('parseRequestPath', () {
      expect(parseRequestPath('/.json'), isEmpty);
      expect(parseRequestPath('/users/alice.json'), ['users', 'alice']);
      expect(parseRequestPath('/users//alice/.json'), ['users', 'alice']);
      expect(parseRequestPath('/users/a%20b.json'), ['users', 'a b']);
      expect(parseRequestPath('/users/alice'), isNull);
    });

    test('rejects invalid keys', () {
      for (var path in [
        '/user-profiles.json',
        '/_rules.json',
        '/users/a%2Eb.json',
        '/users/a%23b.json',
        '/users/a%ZZ.json',
        '/users/${'x' * 128}.json',
        '/users/alice/${'x' * 769}.json',
      ]) {
        expect(() => parseRequestPath(path), throwsBadRequest, reason: path);
      }
      expect(parseRequestPath('/users/alice/${'x' * 768}.json'), hasLength(3));
    });
  });

  group('PushIdGenerator', () {
    test('makes 20-character keys that sort in the order they were made', () {
      var time = 1700000000000;
      var generator = PushIdGenerator(now: () => time);
      var ids = <String>[];
      for (var i = 0; i < 100; i++) {
        ids.add(generator.next());
        if (i % 10 == 0) time++;
      }
      expect(ids.every((id) => id.length == 20), isTrue);
      expect(ids.toSet(), hasLength(100));
      expect([...ids]..sort(), ids);
    });

    test('starts with the time', () {
      var a = PushIdGenerator(now: () => 0).next();
      var b = PushIdGenerator(now: () => 1).next();
      expect(a.substring(0, 8), '--------');
      expect(b.substring(0, 8), '-------0');
    });
  });
}
