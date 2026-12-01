import 'package:paribase_server/src/database/rules.dart';
import 'package:test/test.dart';

Map<String, Object?> user(
  String uid, {
  Map<String, Object?> claims = const {},
  String provider = 'password',
}) => {
  'uid': uid,
  'provider': provider,
  'token': {'sub': uid, ...claims},
};

RuleSet rules(String json) => RuleSet.parse('{"rules": $json}');

void main() {
  group('access', () {
    var set = rules('''{
      ".read": false,
      "public": {".read": true},
      "users": {
        "\$uid": {
          ".read": "auth != null",
          ".write": "auth.uid == \$uid && auth.token.email_verified == true",
          "private": {".read": "auth.uid == \$uid"}
        },
        "admin": {".write": "auth.token.role == 'admin'"}
      }
    }''');

    test('is allowed by a rule on the way, and inherited below', () {
      expect(set.canRead(['public'], null), isTrue);
      expect(set.canRead(['public', 'a', 'b'], null), isTrue);
      expect(set.canRead([], null), isFalse);
      expect(set.canRead(['other'], null), isFalse);
    });

    test('is not allowed by rules below the path', () {
      expect(set.canRead(['users', 'alice'], user('bob')), isTrue);
      // Rules are not filters: reading the parent needs its own rule.
      expect(set.canRead(['users'], user('alice')), isFalse);
    });

    test('binds variables to keys', () {
      var verified = user('alice', claims: {'email_verified': true});
      expect(set.canWrite(['users', 'alice'], verified), isTrue);
      expect(set.canWrite(['users', 'alice', 'name'], verified), isTrue);
      expect(set.canWrite(['users', 'bob'], verified), isFalse);
      expect(set.canWrite(['users', 'alice'], user('alice')), isFalse);
      expect(set.canWrite(['users', 'alice'], null), isFalse);
    });

    test('takes a named child over the variable', () {
      expect(
        set.canWrite(['users', 'admin'], user('admin')),
        isFalse,
        reason: 'not matched by \$uid',
      );
      expect(
        set.canWrite(['users', 'admin'], user('x', claims: {'role': 'admin'})),
        isTrue,
      );
    });

    test('of a child of a variable', () {
      expect(set.canRead(['users', 'alice', 'private'], null), isFalse);
      expect(set.canRead(['users', 'alice', 'private'], user('alice')), isTrue);
    });
  });

  group('expressions', () {
    bool allows(String expression, Map<String, Object?>? auth) =>
        rules('{".read": ${_quote(expression)}}').canRead([], auth);

    var alice = user(
      'alice',
      claims: {
        'level': 3,
        'admin': true,
        'firebase': {'sign_in_provider': 'password'},
      },
    );

    test('compare values', () {
      expect(allows('auth.token.level == 3', alice), isTrue);
      expect(allows('auth.token.level != 3', alice), isFalse);
      expect(allows('auth.token.level == 3.0', alice), isTrue);
      expect(allows("auth.provider == 'password'", alice), isTrue);
      expect(allows('auth.provider == "anonymous"', alice), isFalse);
      expect(
        allows("auth.token.firebase.sign_in_provider == 'password'", alice),
        isTrue,
      );
      expect(allows('auth.token.admin == true', alice), isTrue);
      expect(allows('auth.token.admin === true', alice), isTrue);
      expect(allows('auth.token.admin', alice), isTrue);
    });

    test('read missing claims, and auth without a user, as null', () {
      expect(allows('auth.token.missing == null', alice), isTrue);
      expect(allows('auth == null', null), isTrue);
      expect(allows('auth.uid == null', null), isTrue);
      expect(allows('auth.token.level == 3', null), isFalse);
      expect(allows('auth != null', null), isFalse);
    });

    test('combine with &&, || and !', () {
      expect(allows('auth != null && auth.token.level == 3', alice), isTrue);
      expect(allows('auth == null || auth.token.level == 4', alice), isFalse);
      expect(allows('!(auth.token.level == 4)', alice), isTrue);
      expect(
        allows('auth.token.level == 4 || (auth != null && !false)', alice),
        isTrue,
      );
      expect(allows('true && false', alice), isFalse);
    });
  });

  group('invalid rules are refused', () {
    for (var (name, json) in [
      ('not JSON', '{'),
      ('without "rules"', '{"read": true}'),
      ('.validate on the root', '{"rules": {".validate": "true"}}'),
      ('.validate on a table', '{"rules": {"t": {".validate": "true"}}}'),
      (
        'data in .read on a table',
        '{"rules": {"t": {".read": "data.exists()"}}}',
      ),
      (
        'newData in .read',
        '{"rules": {"t": {"\$d": {".read": "newData.exists()"}}}}',
      ),
      (
        'newData on a table',
        '{"rules": {"t": {".write": "newData.val() == 1"}}}',
      ),
      (
        'a backreference',
        r'{"rules": {".read": "auth.uid.matches(/(a)\\1/)"}}',
      ),
      (
        'an unterminated regular expression',
        '{"rules": {".read": "auth.uid.matches(/a)"}}',
      ),
      (
        'unknown methods',
        '{"rules": {"t": {"\$d": {".validate": "newData.size()"}}}}',
      ),
      ('auth.other', '{"rules": {".read": "auth.email == \'x\'"}}'),
      ('an unbound variable', '{"rules": {".read": "auth.uid == \$uid"}}'),
      ('two variables', '{"rules": {"\$a": {}, "\$b": {}}}'),
      ('an unterminated string', '{"rules": {".read": "auth.uid == \'x"}}'),
      ('a number as a rule', '{"rules": {".read": 1}}'),
      ('a child that is not an object', '{"rules": {"x": true}}'),
    ]) {
      test(name, () {
        expect(() => RuleSet.parse(json), throwsA(isA<RulesException>()));
      });
    }
  });

  test('the defaults', () {
    expect(RuleSet.authenticated.canRead(['x'], null), isFalse);
    expect(RuleSet.authenticated.canWrite(['x'], user('a')), isTrue);
    expect(RuleSet.public.canWrite(['x'], null), isTrue);
  });
}

String _quote(String expression) =>
    '"${expression.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
