import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:http/http.dart' as http;
import 'package:paribase_server/src/auth/auth.dart';
import 'package:paribase_server/src/database/database.dart';
import 'package:paribase_server/src/database/values.dart';
import 'package:test/test.dart';

import 'memory_store.dart';
import 'stream_helpers.dart';

const adminKey = 'an-admin-key-of-at-least-32-bytes!!';
final signingKey = OpenIdSigningKey.generate(keyId: 'test');

IdTokens idTokens({Duration lifetime = const Duration(hours: 1)}) => IdTokens(
  keys: [signingKey],
  issuer: 'https://auth.example.com',
  projectId: 'demo',
  lifetime: lifetime,
);

const userRules = '''{
  "rules": {
    "public": {".read": true},
    "users": {
      "\$uid": {
        ".read": "auth.uid == \$uid",
        ".write": "auth.uid == \$uid"
      }
    },
    "posts": {
      ".read": "auth != null",
      ".write": "auth.token.role == 'editor'"
    }
  }
}''';

/// A store where something changes just as a stream of it opens.
class ChangingStore extends MemoryStore {
  final void Function() change;

  ChangingStore(this.change);

  @override
  Stream<PutEvent> watch(List<String> keys) {
    change();
    return super.watch(keys);
  }
}

void main() async {
  late MemoryStore store;
  late MemoryRules rules;
  late MemoryUserStatuses users;
  late DatabaseSecurity security;
  late TestClient client;

  /// An ID token of [uid], whose user is valid since a minute ago.
  String token(
    String uid, {
    Map<String, Object?> claims = const {},
    Duration lifetime = const Duration(hours: 1),
    DateTime? now,
  }) {
    users.statuses.putIfAbsent(
      uid,
      () => UserStatus(validSince: epochSeconds() - 60),
    );
    return idTokens(lifetime: lifetime).sign(
      uid: uid,
      authTime: epochSeconds(),
      signInProvider: 'password',
      userClaims: claims,
      now: now,
    );
  }

  setUp(() async {
    store = MemoryStore();
    rules = MemoryRules(RuleSet.authenticated);
    users = MemoryUserStatuses();
    security = DatabaseSecurity(
      idTokens: idTokens(),
      adminKeys: {adminKey},
      rules: rules,
      users: users,
    );
    var app = Angel();
    app.fallback(DatabaseApi(store, security: security).handleRequest);
    client = await connectTo(app);
  });

  tearDown(() => client.close());

  Future<http.Response> get(String path, {String? bearer}) => client.get(
    Uri.parse(path),
    headers: {'authorization': ?bearer == null ? null : 'Bearer $bearer'},
  );
  Future<http.Response> put(String path, Object? value, {String? bearer}) =>
      client.put(
        Uri.parse(path),
        headers: {'authorization': ?bearer == null ? null : 'Bearer $bearer'},
        body: jsonEncode(value),
      );
  Future<http.Response> patch(String path, Object? value, {String? bearer}) =>
      client.patch(
        Uri.parse(path),
        headers: {'authorization': ?bearer == null ? null : 'Bearer $bearer'},
        body: jsonEncode(value),
      );

  Matcher isError(int status, String message) => isA<http.Response>()
      .having((r) => r.statusCode, 'statusCode', status)
      .having((r) => jsonDecode(r.body), 'body', {'error': message});

  group('tokens', () {
    test('without one, the default rules refuse requests', () async {
      expect(await get('/users.json'), isError(401, 'Permission denied'));
      expect(await put('/users/a.json', 1), isError(401, 'Permission denied'));
    });

    test('a valid one, in the auth parameter or the header', () async {
      var alice = token('alice');
      expect(await put('/users/a.json?auth=$alice', 1), hasStatus(200));
      expect(await get('/users/a.json?access_token=$alice'), hasStatus(200));
      expect(await get('/users/a.json', bearer: alice), hasStatus(200));
      expect(
        await client.get(
          Uri.parse('/users/a.json?auth=$alice'),
          headers: {'authorization': 'Bearer $alice'},
        ),
        hasStatus(400),
      );
    });

    test('an invalid, expired or revoked one is a 401', () async {
      expect(
        await get('/users.json?auth=nonsense'),
        isError(401, 'Invalid token.'),
      );
      var expired = token(
        'alice',
        now: DateTime.now().subtract(const Duration(hours: 2)),
      );
      expect(
        await get('/users.json', bearer: expired),
        isError(401, 'Expired token.'),
      );

      var bob = token('bob');
      users.set('bob', UserStatus(validSince: epochSeconds() + 10));
      expect(
        await get('/users.json', bearer: bob),
        isError(401, 'Invalid token.'),
      );
      var carol = token('carol');
      users.set('carol', UserStatus(validSince: 0, disabled: true));
      expect(
        await get('/users.json', bearer: carol),
        isError(401, 'Invalid token.'),
      );
      var dave = token('dave');
      users.set('dave', null);
      expect(
        await get('/users.json', bearer: dave),
        isError(401, 'Invalid token.'),
      );
    });

    test('without signing keys, every token is refused', () async {
      var app = Angel();
      app.fallback(
        DatabaseApi(
          store,
          security: DatabaseSecurity(rules: MemoryRules(RuleSet.public)),
        ).handleRequest,
      );
      var keyless = await connectTo(app);
      expect(await keyless.get(Uri.parse('/x.json')), hasStatus(200));
      expect(
        await keyless.get(Uri.parse('/x.json?auth=${token('alice')}')),
        isError(401, 'Invalid token.'),
      );
      await keyless.close();
    });
  });

  group('rules', () {
    setUp(() => rules.save(RuleSet.parse(userRules)));

    test('limit reads and writes to what they allow', () async {
      var alice = token('alice');
      expect(
        await put('/users/alice.json', {'name': 'A'}, bearer: alice),
        hasStatus(200),
      );
      expect(
        await get('/users/alice/name.json', bearer: alice),
        hasStatus(200),
      );
      expect(
        await put('/users/bob.json', 1, bearer: alice),
        isError(401, 'Permission denied'),
      );
      expect(
        await get('/users/bob.json', bearer: alice),
        isError(401, 'Permission denied'),
      );
      expect(await get('/public/x.json'), hasStatus(200));
    });

    test('are not filters', () async {
      expect(
        await get('/users.json', bearer: token('alice')),
        isError(401, 'Permission denied'),
      );
      expect(
        await get('/users.json?shallow=true', bearer: token('alice')),
        isError(401, 'Permission denied'),
      );
    });

    test('see custom claims', () async {
      expect(
        await put('/posts/p1.json', 'Hi', bearer: token('alice')),
        isError(401, 'Permission denied'),
      );
      expect(
        await put(
          '/posts/p1.json',
          'Hi',
          bearer: token('bob', claims: {'role': 'editor'}),
        ),
        hasStatus(200),
      );
    });

    test('a PATCH writes only if every path is allowed', () async {
      var alice = token('alice');
      expect(
        await patch('/.json', {
          'users/alice/a': 1,
          'users/bob/a': 1,
        }, bearer: alice),
        isError(401, 'Permission denied'),
      );
      expect(store.root, isNull);
      expect(
        await patch('/users/alice.json', {'a': 1, 'b/c': 2}, bearer: alice),
        hasStatus(200),
      );
    });

    test('a POST is checked at its new child', () async {
      expect(
        await client.post(
          Uri.parse('/users/alice.json'),
          headers: {'authorization': 'Bearer ${token('alice')}'},
          body: '1',
        ),
        hasStatus(200),
      );
      expect(
        await client.post(
          Uri.parse('/users.json'),
          headers: {'authorization': 'Bearer ${token('alice')}'},
          body: '1',
        ),
        isError(401, 'Permission denied'),
      );
    });
  });

  group('admin', () {
    test('requests are not limited by the rules', () async {
      expect(
        await put('/anything.json', {'a': 1}, bearer: adminKey),
        hasStatus(200),
      );
      expect(await get('/.json', bearer: adminKey), hasStatus(200));
    });

    test('requests read and write the rules', () async {
      expect(
        jsonDecode((await get('/.settings/rules.json', bearer: adminKey)).body),
        jsonDecode(RuleSet.authenticated.source),
      );
      var response = await client.put(
        Uri.parse('/.settings/rules.json'),
        headers: {'authorization': 'Bearer $adminKey'},
        body: userRules,
      );
      expect(response, hasStatus(200));
      expect(jsonDecode(response.body), {'status': 'ok'});
      expect(rules.current.source, userRules);
      expect(await get('/public/x.json'), hasStatus(200));
    });

    test('invalid rules are refused with what is wrong', () async {
      var response = await client.put(
        Uri.parse('/.settings/rules.json'),
        headers: {'authorization': 'Bearer $adminKey'},
        body: '{"rules": {".validate": "true"}}',
      );
      expect(response, hasStatus(400));
      expect(response.body, contains('.validate'));
      expect(rules.current, RuleSet.authenticated);
    });

    test('only admins can read or write the rules', () async {
      expect(
        await get('/.settings/rules.json', bearer: token('alice')),
        isError(401, 'Permission denied'),
      );
      expect(
        await put('/.settings/rules.json', {'rules': {}}),
        isError(401, 'Permission denied'),
      );
    });
  });

  group('streams', () {
    late Server server;

    setUp(() async {
      server = await Server.start(store, security: security);
      await rules.save(RuleSet.parse(userRules));
    });

    tearDown(() => server.close());

    Future<StreamClient> watch(String path, String? bearer) => server.watch(
      path,
      headers: {'authorization': ?bearer == null ? null : 'Bearer $bearer'},
    );

    test('that the rules do not allow are a 401', () async {
      var stream = await watch('/users/bob.json', token('alice'));
      expect(stream.response.statusCode, 401);
      stream.close();
    });

    test('are cancelled when the rules stop allowing them', () async {
      var stream = await watch('/public.json', null);
      expect(await stream.nextPut(), {'path': '/', 'data': null});
      await rules.save(RuleSet.authenticated);
      expect(await stream.next(), (event: 'cancel', data: null));
      expect(await stream.ended, isTrue);
      stream.close();
    });

    test('end with auth_revoked when the user is revoked', () async {
      var alice = token('alice');
      var stream = await watch('/users/alice.json', alice);
      await stream.nextPut();
      users.set('alice', UserStatus(validSince: epochSeconds() + 10));
      var event = await stream.next();
      expect(event.event, 'auth_revoked');
      expect(await stream.ended, isTrue);
      stream.close();
    });

    test('end with auth_revoked when the token expires', () async {
      var short = token('alice', lifetime: const Duration(seconds: 2));
      var stream = await watch('/users/alice.json', short);
      await stream.nextPut();
      var event = await stream.next();
      expect(event.event, 'auth_revoked');
      expect(await stream.ended, isTrue);
      stream.close();
    });

    test('of admins are not cancelled by the rules', () async {
      var stream = await watch('/secret.json', adminKey);
      await stream.nextPut();
      await rules.save(RuleSet.parse('{"rules": {}}'));
      expect(await stream.isQuiet(), isTrue);
      stream.close();
    });
  });

  group('a stream that is opening', () {
    Future<StreamClient> open(void Function() change) async {
      var server = await Server.start(
        ChangingStore(change)
          ..root = {
            'notes': {'a': 1},
          },
        security: security,
      );
      addTearDown(server.close);
      var stream = await server.watch(
        '/notes.json',
        headers: {'authorization': 'Bearer ${token('alice')}'},
      );
      addTearDown(stream.close);
      return stream;
    }

    test('ends if the rules changed', () async {
      var stream = await open(() => rules.save(RuleSet.parse('{"rules": {}}')));
      expect(await stream.next(), (event: 'cancel', data: null));
      expect(await stream.ended, isTrue);
    });

    test('ends if the user was revoked', () async {
      var stream = await open(
        () => users.set('alice', UserStatus(validSince: 0, revocations: 1)),
      );
      expect((await stream.next()).event, 'auth_revoked');
      expect(await stream.ended, isTrue);
    });
  });

  test('a stream whose user cannot be checked again ends', () async {
    var failing = FailingUsers()..statuses['alice'] = UserStatus(validSince: 0);
    var server = await Server.start(
      store,
      security: DatabaseSecurity(
        idTokens: idTokens(),
        rules: rules,
        users: failing,
      ),
    );
    addTearDown(server.close);
    var stream = await server.watch(
      '/notes.json',
      headers: {'authorization': 'Bearer ${token('alice')}'},
    );
    addTearDown(stream.close);
    await stream.nextPut();
    failing.failing = true;
    failing.set(UserStatuses.everyone, null);
    expect(await stream.ended, isTrue);
  });

  group('data in rules', () {
    const dataRules = """{
  "rules": {
    ".read": true,
    "users": {
      "\$uid": {
        ".write": "auth.uid == \$uid",
        ".validate": "newData.hasChildren(['name'])",
        "name": {".validate": "newData.isString() && newData.val().length <= 20"},
        "created": {".validate": "newData.val() == now"},
        "visits": {".validate": "newData.isNumber() && newData.val() <= 3"},
        "\$other": {".validate": false}
      }
    },
    "posts": {
      "\$id": {
        ".write": "auth != null && (!data.exists() || data.child('author').val() == auth.uid)",
        ".validate": "newData.child('author').val() == auth.uid"
      }
    }
  }
}""";

    setUp(() => rules.save(RuleSet.parse(dataRules)));

    test('.validate refuses what does not fit', () async {
      var alice = token('alice');
      expect(
        await put('/users/alice.json', {'name': 'Alice'}, bearer: alice),
        hasStatus(200),
      );
      for (var invalid in [
        {'name': 7},
        {'name': 'A very long name, longer than twenty'},
        {'age': 30},
        {'name': 'Alice', 'role': 'admin'},
      ]) {
        expect(
          await put('/users/alice.json', invalid, bearer: alice),
          isError(401, 'Permission denied'),
          reason: '$invalid',
        );
      }
      expect(await get('/users/alice.json'), hasStatus(200));
      expect(store.root, {
        'users': {
          'alice': {'name': 'Alice'},
        },
      });
    });

    test('sees server values as written', () async {
      var alice = token('alice');
      expect(
        await put('/users/alice.json', {
          'name': 'Alice',
          'created': {'.sv': 'timestamp'},
        }, bearer: alice),
        hasStatus(200),
      );
      expect(
        await put('/users/alice/created.json', 5, bearer: alice),
        isError(401, 'Permission denied'),
      );
      var increment = {
        '.sv': {'increment': 1},
      };
      for (var i = 0; i < 3; i++) {
        expect(
          await put('/users/alice/visits.json', increment, bearer: alice),
          hasStatus(200),
        );
      }
      expect(
        await put('/users/alice/visits.json', increment, bearer: alice),
        isError(401, 'Permission denied'),
      );
    });

    test('a write of several documents writes nothing if one fails', () async {
      var admin = adminKey;
      expect(
        await put('/users/alice.json', {'name': 'Alice'}, bearer: admin),
        hasStatus(200),
      );
      expect(
        await patch('/.json', {
          'posts/p1': {'author': 'alice'},
          'posts/p2': {'author': 'bob'},
        }, bearer: token('alice')),
        isError(401, 'Permission denied'),
      );
      expect((store.root as Map).containsKey('posts'), isFalse);
    });

    test('.write sees the data: deleting only one\'s own', () async {
      var alice = token('alice'), bob = token('bob');
      expect(
        await put('/posts/p1.json', {'author': 'alice'}, bearer: alice),
        hasStatus(200),
      );
      expect(
        await client.delete(
          Uri.parse('/posts/p1.json'),
          headers: {'authorization': 'Bearer $bob'},
        ),
        isError(401, 'Permission denied'),
      );
      expect(
        await put('/posts/p1.json', {'author': 'bob'}, bearer: bob),
        isError(401, 'Permission denied'),
      );
      expect(
        await client.delete(
          Uri.parse('/posts/p1.json'),
          headers: {'authorization': 'Bearer $alice'},
        ),
        hasStatus(200),
      );
    });

    test('admins are not checked', () async {
      expect(
        await put('/users/alice.json', {'role': 'admin'}, bearer: adminKey),
        hasStatus(200),
      );
    });
  });

  group('data in reads, root and .matches()', () {
    const rules6b = r"""{
  "rules": {
    "admins": {".read": false, ".write": false},
    "posts": {
      "$id": {
        ".read": "data.child('public').val() == true || data.child('author').val() == auth.uid",
        ".write": "root.child('admins/' + auth.uid).exists() || (auth != null && newData.child('author').val() == auth.uid)",
        "slug": {".validate": "newData.isString() && newData.val().matches(/^[a-z0-9-]{3,40}$/)"}
      }
    }
  }
}""";

    setUp(() async {
      await rules.save(RuleSet.parse(rules6b));
      store.root = {
        'admins': {'carol': true},
        'posts': {
          'open': {'author': 'alice', 'public': true, 'text': 'Hi'},
          'secret': {'author': 'alice', 'text': 'Shh'},
        },
      };
    });

    test('reads are checked against the data they return', () async {
      var bob = token('bob'), alice = token('alice');
      expect(await get('/posts/open/text.json', bearer: bob), hasStatus(200));
      expect(
        await get('/posts/secret.json', bearer: bob),
        isError(401, 'Permission denied'),
      );
      var response = await client.get(
        Uri.parse('/posts/secret.json?shallow=true'),
        headers: {'authorization': 'Bearer $alice', 'x-firebase-etag': 'true'},
      );
      expect(response, hasStatus(200));
      expect(jsonDecode(response.body), {'author': 'alice', 'text': 'Shh'});
      expect(
        response.headers['etag'],
        etagOf({'author': 'alice', 'text': 'Shh'}),
      );
      // Rules are not filters: the table is not readable.
      expect(
        await get('/posts.json', bearer: alice),
        isError(401, 'Permission denied'),
      );
    });

    test('root lets admins write others\' posts', () async {
      expect(
        await put('/posts/open/text.json', 'Edited', bearer: token('carol')),
        hasStatus(200),
      );
      expect(
        await put('/posts/open/text.json', 'Edited', bearer: token('bob')),
        isError(401, 'Permission denied'),
      );
    });

    test('.matches() validates through the API', () async {
      var alice = token('alice');
      expect(
        await put('/posts/p1.json', {
          'author': 'alice',
          'slug': 'hello-world',
        }, bearer: alice),
        hasStatus(200),
      );
      expect(
        await put('/posts/p2.json', {
          'author': 'alice',
          'slug': 'Hello World!',
        }, bearer: alice),
        isError(401, 'Permission denied'),
      );
    });

    test('a stream ends when its data stops allowing the read', () async {
      var server = await Server.start(store, security: security);
      var stream = await server.watch(
        '/posts/open.json',
        headers: {'authorization': 'Bearer ${token('bob')}'},
      );
      expect((await stream.nextPut())['data'], {
        'author': 'alice',
        'public': true,
        'text': 'Hi',
      });
      await server.send('PUT', '/posts/open/public.json', false, {
        'authorization': 'Bearer $adminKey',
      });
      // The change is not sent: the stream is cancelled.
      expect(await stream.next(), (event: 'cancel', data: null));
      expect(await stream.ended, isTrue);
      stream.close();
      await server.close();
    });
  });

  Connection? connection;
  var r = RethinkDb();
  try {
    connection = await r
        .connect(host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost')
        .timeout(const Duration(seconds: 2));
  } catch (_) {
    // Not reachable: its tests are skipped.
  }

  group('in RethinkDB', () {
    const database = 'paribase_security_test';
    late final db = connection!;

    setUpAll(() async {
      if ((await r.dbList().run(db) as List).contains(database)) {
        await r.dbDrop(database).run(db);
      }
      await r.dbCreate(database).run(db);
    });

    tearDownAll(() async {
      await r.dbDrop(database).run(db);
      db.close();
    });

    Future<void> until(bool Function() condition) async {
      for (var i = 0; i < 100 && !condition(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(condition(), isTrue);
    }

    test('rules that cannot be read allow nothing', () async {
      var broken = await r.connect(
        host: Platform.environment['RETHINKDB_HOST'] ?? 'localhost',
      );
      broken.close();
      var rules = RethinkRules(
        broken,
        r,
        database: database,
        defaults: RuleSet.public,
      );
      await expectLater(
        rules.ready,
        throwsA(
          isA<DatabaseException>().having((e) => e.statusCode, 'status', 503),
        ),
      );
      expect(rules.current.checkRead(['users'], null), Decision.deny);

      // Requests are told to try again, rather than that they are denied, and
      // the rules are not shown as empty.
      var app = Angel()
        ..fallback(
          DatabaseApi(
            MemoryStore(),
            security: DatabaseSecurity(rules: rules, adminKeys: {adminKey}),
          ).handleRequest,
        );
      var client = await connectTo(app);
      expect((await client.get(Uri.parse('/users.json'))).statusCode, 503);
      var admin = {'authorization': 'Bearer $adminKey'};
      var stored = await client.get(
        Uri.parse('/.settings/rules.json'),
        headers: admin,
      );
      expect(stored.statusCode, 503);
      var read = await client.get(Uri.parse('/users.json'), headers: admin);
      expect(read.statusCode, 200);
      await client.close();
      await rules.close();
    });

    test('rules saved by one server process reach the others', () async {
      var one = RethinkRules(
        db,
        r,
        database: database,
        defaults: RuleSet.authenticated,
      );
      var other = RethinkRules(
        db,
        r,
        database: database,
        defaults: RuleSet.authenticated,
      );
      await one.ready;
      await other.ready;
      expect(other.current.source, RuleSet.authenticated.source);

      await one.save(RuleSet.parse(userRules));
      await until(() => other.current.source == userRules);

      // A third process starts with the saved rules.
      var third = RethinkRules(
        db,
        r,
        database: database,
        defaults: RuleSet.public,
      );
      await third.ready;
      await until(() => third.current.source == userRules);
      await Future.wait([one.close(), other.close(), third.close()]);
    });

    test('a check and its write are atomic', () async {
      var store = RethinkStore(
        db,
        r,
        database: database,
        autoCreateTables: true,
      );
      var rules = MemoryRules(
        RuleSet.parse(
          '{"rules": {"items": {"\$id": {".write": "!data.exists()"}}}}',
        ),
      );
      var app = Angel();
      app.fallback(
        DatabaseApi(
          store,
          security: DatabaseSecurity(rules: rules, adminKeys: {adminKey}),
        ).handleRequest,
      );
      var client = await connectTo(app);
      // Made once, by one of the writes at the same time.
      await client.put(
        Uri.parse('/items/seed.json'),
        headers: {'authorization': 'Bearer $adminKey'},
        body: '1',
      );
      var responses = await Future.wait([
        for (var i = 0; i < 10; i++)
          client.put(Uri.parse('/items/once.json'), body: '$i'),
      ]);
      expect(responses.where((r) => r.statusCode == 200), hasLength(1));
      expect(responses.where((r) => r.statusCode == 401), hasLength(9));

      // A write of several documents is checked before any is written.
      var patch = await client.patch(
        Uri.parse('/items.json'),
        body: '{"fresh": 1, "seed": 2}',
      );
      expect(patch, hasStatus(401));
      expect(await store.read(['items', 'fresh']), isNull);
      await client.close();
    });

    test('revocations reach every server process', () async {
      var auth = AuthStore(db, r, database: database);
      await auth.ensureTables();
      var now = epochSeconds();
      await auth.createUser(
        AuthUser(
          uid: 'alice',
          provider: 'password',
          validSince: now - 60,
          createdAt: 0,
        ),
      );
      var statuses = RethinkUserStatuses(db, r, database: database);
      expect((await statuses.status('alice'))!.validSince, now - 60);
      expect(await statuses.status('nobody'), isNull);

      var changed = statuses.changes.firstWhere((uid) => uid == 'alice');
      await auth.updateUser('alice', (u) => u.copyWith(validSince: now + 10));
      await changed.timeout(const Duration(seconds: 5));
      expect((await statuses.status('alice'))!.validSince, now + 10);
      await statuses.close();
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
