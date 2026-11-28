import 'package:senangin_server/src/database/rules.dart';
import 'package:senangin_server/src/database/values.dart';
import 'package:test/test.dart';

Map<String, Object?> user(
  String uid, [
  Map<String, Object?> claims = const {},
]) => {
  'uid': uid,
  'provider': 'password',
  'token': {'sub': uid, ...claims},
};

RuleSet rules(String json) => RuleSet.parse('{"rules": $json}');

const now = 1700000000000;

/// Whether [set] allows [auth] to write [value] at [keys], of the document
/// whose value is [before].
Future<bool> allows(
  RuleSet set,
  List<String> keys,
  Object? value, {
  Object? before,
  Map<String, Object?>? auth,
}) {
  var relative = keys.sublist(2);
  var after = setAt(before, relative, normalize(value, depth: keys.length));
  return set.allowsDocumentWrite(
    DocumentWrite(keys.sublist(0, 2), before, after, [relative]),
    auth,
    now: now,
  );
}

void main() {
  var alice = user('alice');

  group('.validate', () {
    var profile = rules('''{
      ".read": true, ".write": true,
      "users": {
        "\$uid": {
          ".validate": "newData.hasChildren(['name'])",
          "name": {".validate": "newData.isString() && newData.val().length <= 10"},
          "age": {".validate": "newData.isNumber() && newData.val() >= 0 && newData.val() % 1 == 0"},
          "tags": {"\$tag": {".validate": "newData.isBoolean()"}},
          "\$other": {".validate": false}
        }
      }
    }''');

    test('checks the value written', () async {
      expect(
        await allows(profile, ['users', 'a'], {'name': 'Alice', 'age': 3}),
        isTrue,
      );
      expect(
        await allows(profile, ['users', 'a'], {'name': 'Alice Liddell, of'}),
        isFalse,
      );
      expect(await allows(profile, ['users', 'a'], {'name': 7}), isFalse);
      expect(
        await allows(profile, ['users', 'a'], {'name': 'A', 'age': -1}),
        isFalse,
      );
      expect(
        await allows(profile, ['users', 'a'], {'name': 'A', 'age': 1.5}),
        isFalse,
      );
    });

    test('refuses unknown children, through the variable', () async {
      expect(
        await allows(profile, ['users', 'a'], {'name': 'A', 'role': 'admin'}),
        isFalse,
      );
      expect(
        await allows(
          profile,
          ['users', 'a'],
          {
            'name': 'A',
            'tags': {'x': true},
          },
        ),
        isTrue,
      );
      expect(
        await allows(
          profile,
          ['users', 'a'],
          {
            'name': 'A',
            'tags': {'x': 1},
          },
        ),
        isFalse,
      );
    });

    test(
      'checks the ancestors of a path written, with their new value',
      () async {
        expect(
          await allows(
            profile,
            ['users', 'a', 'age'],
            3,
            before: {'name': 'A'},
          ),
          isTrue,
        );
        // The document would have no name.
        expect(await allows(profile, ['users', 'a', 'age'], 3), isFalse);
      },
    );

    test('does not check deletes', () async {
      expect(
        await allows(
          profile,
          ['users', 'a', 'name'],
          null,
          before: {'name': 'A', 'age': 1},
        ),
        isFalse,
        reason: 'the document is left without a name',
      );
      expect(
        await allows(profile, ['users', 'a'], null, before: {'name': 'A'}),
        isTrue,
      );
    });

    test('is not inherited, and cannot grant access', () async {
      var set = rules('''{
        "t": {"\$d": {".validate": true, "x": {".validate": "newData.isString()"}}}
      }''');
      expect(set.checkWrite(['t', 'd'], alice), Decision.deny);
      expect(await allows(set, ['t', 'd'], {'x': 'a'}, auth: alice), isFalse);
    });
  });

  group('.write with data', () {
    var posts = rules('''{
      "posts": {
        "\$id": {
          ".read": true,
          ".write": "auth != null && (!data.exists() || data.child('author').val() == auth.uid)",
          ".validate": "newData.child('author').val() == auth.uid && newData.child('created').val() <= now"
        }
      }
    }''');

    test('creates and changes only one\'s own', () async {
      var post = {'author': 'alice', 'created': now};
      expect(await allows(posts, ['posts', 'p1'], post, auth: alice), isTrue);
      expect(
        await allows(posts, ['posts', 'p1'], post, before: post, auth: alice),
        isTrue,
      );
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          {'author': 'bob', 'created': now},
          before: {'author': 'bob', 'created': now},
          auth: user('bob'),
        ),
        isTrue,
      );
      // Not another's, nor forging the author, nor a time to come.
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          post,
          before: {'author': 'bob'},
          auth: alice,
        ),
        isFalse,
      );
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          {'author': 'bob', 'created': now},
          auth: alice,
        ),
        isFalse,
      );
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          {'author': 'alice', 'created': now + 1},
          auth: alice,
        ),
        isFalse,
      );
    });

    test('deletes only one\'s own', () async {
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          null,
          before: {'author': 'alice'},
          auth: alice,
        ),
        isTrue,
      );
      expect(
        await allows(
          posts,
          ['posts', 'p1'],
          null,
          before: {'author': 'bob'},
          auth: alice,
        ),
        isFalse,
      );
    });

    test('is unknown until the data is read', () async {
      expect(posts.checkWrite(['posts', 'p1'], alice), Decision.unknown);
      expect(posts.checkWrite(['other'], alice), Decision.deny);
      expect(posts.checksWrites, isTrue);
      expect(RuleSet.authenticated.checksWrites, isFalse);
    });
  });

  group('expressions', () {
    Future<bool> holds(
      String expression, {
      Object? before,
      Object? value,
      Map<String, Object?>? auth,
    }) {
      var set = rules('''{
        ".write": false,
        "t": {"\$d": {".write": ${_quote(expression)}}}
      }''');
      return allows(set, ['t', 'd'], value, before: before, auth: auth);
    }

    test('of snapshots', () async {
      var doc = {
        'name': 'Alice',
        'address': {'city': 'Ipoh'},
        'n': 3,
        'ok': true,
      };
      expect(
        await holds("data.child('address/city').val() == 'Ipoh'", before: doc),
        isTrue,
      );
      expect(
        await holds(
          "data.child('address').child('city').parent().hasChild('city')",
          before: doc,
        ),
        isTrue,
      );
      expect(
        await holds("data.hasChildren(['name', 'n'])", before: doc),
        isTrue,
      );
      expect(
        await holds("data.hasChildren(['name', 'x'])", before: doc),
        isFalse,
      );
      expect(await holds('data.hasChildren()', before: doc), isTrue);
      expect(
        await holds(
          "data.child('n').isNumber() && data.child('ok').isBoolean()",
          before: doc,
        ),
        isTrue,
      );
      expect(await holds("data.child('name').isString()", before: doc), isTrue);
      expect(
        await holds('!data.exists() && newData.exists()', value: 1),
        isTrue,
      );
      // Above the document, nothing is known.
      expect(
        await holds('data.parent().exists() || true', before: doc),
        isFalse,
      );
      expect(await holds("data.child('a/' + \$d).exists() == false"), isTrue);
    });

    test('of strings', () async {
      var doc = {'email': 'Alice@Example.com'};
      expect(
        await holds(
          "data.child('email').val().toLowerCase() == 'alice@example.com'",
          before: doc,
        ),
        isTrue,
      );
      expect(
        await holds("data.child('email').val().endsWith('.com')", before: doc),
        isTrue,
      );
      expect(
        await holds(
          "data.child('email').val().beginsWith('Alice')",
          before: doc,
        ),
        isTrue,
      );
      expect(
        await holds("data.child('email').val().contains('@')", before: doc),
        isTrue,
      );
      expect(
        await holds(
          "data.child('email').val().replace('Alice', 'Bob') == 'Bob@Example.com'",
          before: doc,
        ),
        isTrue,
      );
      expect(
        await holds(
          "data.child('email').val().toUpperCase().length == 17",
          before: doc,
        ),
        isTrue,
      );
      expect(await holds("'a' + 'b' == 'ab'"), isTrue);
    });

    test('of numbers and comparisons', () async {
      expect(await holds('1 + 2 * 3 == 7 && (1 + 2) * 3 == 9'), isTrue);
      expect(await holds('7 % 3 == 1 && 7 / 2 == 3.5 && -2 < 0'), isTrue);
      expect(await holds("'b' > 'a' && 2 >= 2 && 1 <= 2"), isTrue);
      expect(await holds("1 < 'a'"), isFalse);
      expect(await holds('now == $now'), isTrue);
      expect(await holds("true ? 'yes' == 'yes' : false"), isTrue);
      expect(await holds('false ? true : 1 == 1'), isTrue);
    });

    test('that fail are false', () async {
      expect(await holds('1 / 0 == 1'), isFalse);
      expect(await holds("'a' - 1 == 0"), isFalse);
      expect(await holds("data.val().length == 0", before: {'a': 1}), isFalse);
      expect(await holds("auth.token.email.contains('x')"), isFalse);
      expect(
        await holds("!(1 / 0 == 1)"),
        isFalse,
        reason: 'the error is of the whole rule',
      );
    });

    test('that take too many steps are false', () async {
      // A path of 10,000 segments, of 4 replace() calls.
      var path =
          "'a/a/a/a/a/a/a/a/a/a'${".replace('a', 'a/a/a/a/a/a/a/a/a/a')" * 3}";
      expect(await holds('data.child($path).exists() == false'), isFalse);
      expect(await holds("data.child('a/a').exists() == false"), isTrue);
      // A string that grows past 64 KB.
      var big = "'aaaa'${".replace('a', 'aaaa')" * 9}";
      expect(await holds('$big.length > 0'), isFalse);
    });
  });

  group('phase 6b', () {
    test('.matches() checks strings against patterns', () async {
      var set = rules(r"""{
        "users": {"$uid": {
          ".write": true,
          "name": {".validate": "newData.isString() && newData.val().matches(/^[a-z0-9_]{3,20}$/)"},
          "code": {".validate": "newData.val().matches(/^ab/i)"}
        }}
      }""");
      expect(await allows(set, ['users', 'a', 'name'], 'alice_1'), isTrue);
      expect(await allows(set, ['users', 'a', 'name'], 'Al'), isFalse);
      expect(await allows(set, ['users', 'a', 'name'], 'has space'), isFalse);
      expect(await allows(set, ['users', 'a', 'code'], 'ABc'), isTrue);
      expect(await allows(set, ['users', 'a', 'code'], 7), isFalse);
      // A longer string than the steps left fails.
      expect(
        await allows(set, ['users', 'a', 'code'], 'ab${'x' * 20000}'),
        isFalse,
      );
    });

    test('data in .read', () async {
      var set = rules(r"""{
        "posts": {"$id": {
          ".read": "data.child('public').val() == true || data.child('author').val() == auth.uid"
        }}
      }""");
      expect(set.checkRead(['posts', 'p1'], alice), Decision.unknown);
      expect(set.checkRead(['posts'], alice), Decision.deny);
      expect(set.checksReads, isTrue);
      Future<bool> read(
        Object? document, {
        List<String> keys = const ['posts', 'p1'],
      }) => set.allowsRead(keys, alice, document: document, now: now);
      expect(await read({'public': true}), isTrue);
      expect(await read({'author': 'alice'}), isTrue);
      expect(await read({'author': 'bob'}), isFalse);
      expect(await read(null), isFalse);
      // A path below: the rule of the document applies, with its data.
      expect(
        await read(
          {'public': true, 'text': 'Hi'},
          keys: ['posts', 'p1', 'text'],
        ),
        isTrue,
      );
    });

    test('root reads other documents', () async {
      var reads = <String>[];
      var tree = {
        'admins': {'alice': true},
        'groups': {
          'g1': {
            'members': {'bob': true},
          },
        },
      };
      Future<Object?> reader(List<String> keys) async {
        reads.add(keys.join('/'));
        return getAt(tree, keys);
      }

      var set = rules(r"""{
        "posts": {"$id": {
          ".write": "root.child('admins/' + auth.uid).exists()",
          ".read": "root.child('groups').child(data.child('group').val()).child('members').hasChild(auth.uid)"
        }},
        "tables": {".read": "root.child('admins').exists()"}
      }""");
      expect(set.checkWrite(['posts', 'p1'], alice), Decision.unknown);
      expect(set.checksWrites, isTrue);
      var write = DocumentWrite(['posts', 'p1'], null, {'x': 1}, [const []]);
      expect(
        await set.allowsDocumentWrite(write, alice, now: now, root: reader),
        isTrue,
      );
      expect(reads, ['admins/alice']);
      expect(
        await set.allowsDocumentWrite(
          write,
          user('bob'),
          now: now,
          root: reader,
        ),
        isFalse,
      );
      // Without a reader, root is not known.
      expect(await set.allowsDocumentWrite(write, alice, now: now), isFalse);

      expect(
        await set.allowsRead(
          ['posts', 'p1'],
          user('bob'),
          document: {'group': 'g1'},
          now: now,
          root: reader,
        ),
        isTrue,
      );
      expect(
        await set.allowsRead(
          ['posts', 'p1'],
          alice,
          document: {'group': 'g1'},
          now: now,
          root: reader,
        ),
        isFalse,
      );
      // root reads documents, not tables.
      expect(
        await set.allowsRead(['tables'], alice, now: now, root: reader),
        isFalse,
      );
    });

    test('root reads 20 documents at most', () async {
      var count = 0;
      Future<Object?> reader(List<String> keys) async {
        count++;
        return true;
      }

      String reading(int n) =>
          [for (var i = 0; i < n; i++) "root.child('t/d$i').exists()"]
              .join(' && ');
      var few = rules('{"t": {"\$d": {".write": "${reading(20)}"}}}');
      var many = rules('{"t": {"\$d": {".write": "${reading(21)}"}}}');
      var write = DocumentWrite(['t', 'x'], null, 1, [const []]);
      expect(
        await few.allowsDocumentWrite(write, alice, now: now, root: reader),
        isTrue,
      );
      count = 0;
      expect(
        await many.allowsDocumentWrite(write, alice, now: now, root: reader),
        isFalse,
      );
      expect(count, 20);
    });
  });

  test('limits', () async {
    expect(
      () => rules(
        '{"t": {"\$d": {".write": ${_quote('true || ' * 600 + 'true')}}}}',
      ),
      throwsA(isA<RulesException>()),
    );
    expect(
      () => RuleSet.parse('{"rules": {"x": "${'y' * (256 * 1024)}"}}'),
      throwsA(isA<RulesException>()),
    );
  });
}

String _quote(String expression) =>
    '"${expression.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
