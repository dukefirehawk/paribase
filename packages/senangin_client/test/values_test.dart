import 'package:senangin_client/src/values.dart';
import 'package:test/test.dart';

void main() {
  group('normalize', () {
    test('makes arrays objects keyed by index', () {
      expect(normalize(['a', 'b']), {'0': 'a', '1': 'b'});
      expect(
        normalize({
          'x': [
            1,
            [2],
          ],
        }),
        {
          'x': {
            '0': 1,
            '1': {'0': 2},
          },
        },
      );
    });

    test('drops nulls and empty objects', () {
      expect(normalize({'a': null, 'b': {}, 'c': 1}), {'c': 1});
      expect(
        normalize({
          'a': {'b': null},
        }),
        isNull,
      );
      expect(normalize([]), isNull);
      expect(normalize(['a', null]), {'0': 'a'});
    });

    test('keeps other values', () {
      expect(normalize(1), 1);
      expect(normalize('a'), 'a');
      expect(normalize(true), true);
      expect(normalize(null), isNull);
    });
  });

  group('setAt', () {
    test('replaces the root', () {
      expect(setAt({'a': 1}, [], {'b': 2}), {'b': 2});
      expect(setAt({'a': 1}, [], null), isNull);
    });

    test('sets a value below the root, making the objects on its way', () {
      expect(setAt(null, ['a', 'b'], 1), {
        'a': {'b': 1},
      });
      expect(setAt({'a': 1}, ['b'], 2), {'a': 1, 'b': 2});
      expect(setAt('scalar', ['a'], 1), {'a': 1});
    });

    test('removes a value, and the objects it leaves empty', () {
      expect(
        setAt(
          {
            'a': {'b': 1},
            'c': 2,
          },
          ['a', 'b'],
          null,
        ),
        {'c': 2},
      );
      expect(
        setAt(
          {
            'a': {'b': 1},
          },
          ['a', 'b'],
          null,
        ),
        isNull,
      );
    });

    test('does not change the tree it is given', () {
      var tree = {
        'a': {'b': 1},
      };
      setAt(tree, ['a', 'c'], 2);
      expect(tree, {
        'a': {'b': 1},
      });
    });
  });

  group('present', () {
    test(
      'makes objects of array indices arrays, if more than half are there',
      () {
        expect(present({'0': 'a', '1': 'b'}), ['a', 'b']);
        expect(present({'0': 'a', '2': 'c'}), ['a', null, 'c']);
        expect(present({'0': 'a', '3': 'd'}), {'0': 'a', '3': 'd'});
      },
    );

    test('keeps objects of other keys', () {
      expect(present({'a': 1}), {'a': 1});
      expect(present({'0': 'a', 'b': 'b'}), {'0': 'a', 'b': 'b'});
      // Not canonical indices.
      expect(present({'01': 'a'}), {'01': 'a'});
      expect(present({'-1': 'a'}), {'-1': 'a'});
      expect(present({'2147483648': 'a'}), {'2147483648': 'a'});
    });

    test('applies to nested objects', () {
      expect(
        present({
          'a': {'0': 'x'},
        }),
        {
          'a': ['x'],
        },
      );
      expect(
        present({
          '0': {'0': 'x'},
        }),
        [
          ['x'],
        ],
      );
    });

    test('keeps other values', () {
      expect(present(1), 1);
      expect(present(null), isNull);
    });
  });

  test('keysOf splits a path, without empty keys', () {
    expect(keysOf(''), isEmpty);
    expect(keysOf('/'), isEmpty);
    expect(keysOf('users/alice'), ['users', 'alice']);
    expect(keysOf('/users//alice/'), ['users', 'alice']);
  });
}
