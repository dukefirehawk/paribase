import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:http/http.dart' as http;
import 'package:paribase_server/src/database/database.dart';
import 'package:paribase_server/src/database/values.dart';
import 'package:test/test.dart';

import 'memory_store.dart';

const testDatabase = 'paribase_test';

/// Runs the API's tests against the tree in memory, and against RethinkDB on
/// `RETHINKDB_HOST` (default `localhost`) port 28015, in the database
/// `paribase_test`, if it can be reached.
void main() async {
  group('MemoryStore', () {
    apiTests(() async => MemoryStore(), clear: (_) async {});
  });

  group('CORS', () {
    const app = 'https://app.example.com';
    late TestClient client;

    setUp(() async {
      client = await _client(MemoryStore(), allowedOrigins: {app});
    });

    tearDown(() => client.close());

    Future<http.Response> preflight(String origin) async =>
        http.Response.fromStream(
          await client.send(
            http.Request('OPTIONS', Uri.parse('/users/alice.json'))
              ..headers.addAll({
                'origin': origin,
                'access-control-request-method': 'PUT',
                'access-control-request-headers': 'authorization, if-match',
              }),
          ),
        );

    test('a preflight of an allowed origin is allowed', () async {
      var response = await preflight(app);
      expect(response, hasStatus(204));
      expect(response.headers['access-control-allow-origin'], app);
      expect(
        response.headers['access-control-allow-methods'],
        'GET, PUT, POST, PATCH, DELETE, OPTIONS',
      );
      expect(
        response.headers['access-control-allow-headers'],
        'authorization, if-match',
      );
      expect(response.headers['vary'], 'Origin');
    });

    test('a preflight of another origin is not allowed', () async {
      var response = await preflight('https://evil.example.com');
      expect(response, hasStatus(204));
      expect(response.headers, isNot(contains('access-control-allow-origin')));
      expect(response.headers, isNot(contains('access-control-allow-methods')));
    });

    test(
      'responses to an allowed origin allow it, and expose the ETag',
      () async {
        var put = await client.put(
          Uri.parse('/users/alice.json'),
          body: '{"name":"Alice"}',
          headers: {'origin': app},
        );
        expect(put, hasStatus(200));
        expect(put.headers['access-control-allow-origin'], app);
        expect(put.headers['access-control-expose-headers'], 'ETag');

        var get = await client.get(
          Uri.parse('/users/alice.json'),
          headers: {'origin': app, 'x-firebase-etag': 'true'},
        );
        expect(get.headers['access-control-allow-origin'], app);
        expect(get.headers, contains('etag'));
      },
    );

    test('errors to an allowed origin allow it, so it can read them', () async {
      var response = await client.get(
        Uri.parse('/users.json?orderBy=name'),
        headers: {'origin': app},
      );
      expect(response, hasStatus(400));
      expect(response.headers['access-control-allow-origin'], app);
    });

    test('responses to other origins, or without one, have no CORS', () async {
      var other = await client.get(
        Uri.parse('/users.json'),
        headers: {'origin': 'https://evil.example.com'},
      );
      expect(other, hasStatus(200));
      expect(other.headers, isNot(contains('access-control-allow-origin')));
      expect(other.headers['vary'], 'Origin');

      var none = await client.get(Uri.parse('/users.json'));
      expect(none.headers, isNot(contains('access-control-allow-origin')));
      expect(none.headers, isNot(contains('vary')));
    });

    test('paths outside the database are left to the next handlers', () async {
      var response = await client.get(
        Uri.parse('/index.html'),
        headers: {'origin': app},
      );
      expect(response.body, contains('not the database'));
      expect(response.headers, isNot(contains('access-control-allow-origin')));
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

  group('RethinkStore', () {
    // Used only when the database is reachable: otherwise the tests are
    // skipped.
    late final db = connection!;

    setUpAll(() async {
      var databases = await r.dbList().run(db) as List;
      if (databases.contains(testDatabase)) {
        await r.dbDrop(testDatabase).run(db);
      }
      await r.dbCreate(testDatabase).run(db);
      db.use(testDatabase);
    });

    tearDownAll(() async {
      await r.dbDrop(testDatabase).run(db);
      db.close();
    });

    Future<void> clear(DatabaseStore _) async {
      for (var table in await r.tableList().run(db) as List) {
        await r.tableDrop(table).run(db);
      }
    }

    apiTests(
      () async =>
          RethinkStore(db, r, database: testDatabase, autoCreateTables: true),
      clear: clear,
    );

    test('without automatic table creation, a write to a new table is a '
        '404', () async {
      var client = await _client(RethinkStore(db, r, database: testDatabase));
      await clear(RethinkStore(db, r, database: testDatabase));
      var response = await client.put(
        Uri.parse('/users/alice.json'),
        body: '1',
      );
      expect(response, hasStatus(404));
      expect(jsonDecode(response.body), {
        'error': 'The table "users" does not exist.',
      });
      // A delete of a table that does not exist is no error.
      expect(
        await client.delete(Uri.parse('/users/alice.json')),
        hasStatus(200),
      );
      expect(await _get(client, '/users.json'), isNull);
      await client.close();
    });

    test(
      'without the database, reads are null and a write creates it',
      () async {
        const missing = 'paribase_test_missing';
        if ((await r.dbList().run(db) as List).contains(missing)) {
          await r.dbDrop(missing).run(db);
        }
        var client = await _client(
          RethinkStore(db, r, database: missing, autoCreateTables: true),
        );
        expect(await _get(client, '/.json'), isNull);
        expect(await _get(client, '/users/alice.json'), isNull);
        expect(
          await client.put(Uri.parse('/users/alice.json'), body: '1'),
          hasStatus(200),
        );
        expect(await _get(client, '/.json'), {
          'users': {'alice': 1},
        });
        await r.dbDrop(missing).run(db);
        await client.close();
      },
    );

    test('concurrent writes to a new table create it once', () async {
      var store = RethinkStore(
        db,
        r,
        database: testDatabase,
        autoCreateTables: true,
      );
      var client = await _client(store);
      await clear(store);
      await client.patch(
        Uri.parse('/users.json'),
        body: jsonEncode({for (var i = 0; i < 10; i++) 'u$i': i}),
      );
      var tables = await r.tableList().run(db) as List;
      expect(tables, ['users']);
      expect(await _get(client, '/users.json'), hasLength(10));
      await client.close();
    });

    test('concurrent writes to one document are all kept', () async {
      var store = RethinkStore(
        db,
        r,
        database: testDatabase,
        autoCreateTables: true,
      );
      var client = await _client(store);
      await clear(store);
      await client.put(Uri.parse('/counters/a.json'), body: '{"start": 0}');
      var responses = await Future.wait([
        for (var i = 0; i < 20; i++)
          client.patch(Uri.parse('/counters/a.json'), body: '{"n$i": $i}'),
      ]);
      for (var response in responses) {
        expect(response, hasStatus(200));
      }
      var value = await _get(client, '/counters/a.json') as Map;
      expect(value, hasLength(21));
      await client.close();
    });

    test('documents without a value are not part of the tree', () async {
      var store = RethinkStore(
        db,
        r,
        database: testDatabase,
        autoCreateTables: true,
      );
      var client = await _client(store);
      await clear(store);
      // As a service of `angel3_rethinkdb` would write them.
      await client.put(Uri.parse('/notes/a.json'), body: '"Hi"');
      await r.table('notes').insert({'id': 'b', 'message': 'Hello'}).run(db);
      expect(await _get(client, '/notes.json'), {'a': 'Hi'});
      expect(await _get(client, '/notes.json?shallow=true'), {'a': 'Hi'});
      await client.delete(Uri.parse('/notes/a.json'));
      expect(await _get(client, '/.json?shallow=true'), isNull);
      await client.close();
    });

    test('stores each child of a table as a document', () async {
      var store = RethinkStore(
        db,
        r,
        database: testDatabase,
        autoCreateTables: true,
      );
      var client = await _client(store);
      await clear(store);
      await client.put(
        Uri.parse('/users.json'),
        body: '{"alice": {"name": "Alice"}, "bob": 2}',
      );
      var documents = await r.table('users').orderBy('id').run(db) as List;
      expect(documents, [
        {
          'id': 'alice',
          'value': {'name': 'Alice'},
        },
        {'id': 'bob', 'value': 2},
      ]);
      await client.close();
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}

Future<TestClient> _client(
  DatabaseStore? store, {
  int? maxBodyBytes,
  Set<String> allowedOrigins = const {},
}) async {
  var app = Angel();
  var api = DatabaseApi(
    store,
    security: DatabaseSecurity.allowAll(),
    maxBodyBytes: maxBodyBytes ?? 16 * 1024 * 1024,
    allowedOrigins: allowedOrigins,
  );
  app.fallback(api.handleRequest);
  app.fallback((req, res) => 'not the database');
  return connectTo(app);
}

Future<Object?> _get(http.Client client, String path) async {
  var response = await client.get(Uri.parse(path));
  expect(response, hasStatus(200), reason: response.body);
  return jsonDecode(response.body);
}

void apiTests(
  Future<DatabaseStore> Function() makeStore, {
  required Future<void> Function(DatabaseStore) clear,
}) {
  late DatabaseStore store;
  late TestClient client;

  setUp(() async {
    store = await makeStore();
    await clear(store);
    client = await _client(store);
  });

  tearDown(() => client.close());

  Future<http.Response> put(String path, Object? value) =>
      client.put(Uri.parse(path), body: jsonEncode(value));
  Future<http.Response> patch(String path, Object? value) =>
      client.patch(Uri.parse(path), body: jsonEncode(value));
  Future<Object?> get(String path) => _get(client, path);

  Matcher isError(int status, [Object? message]) => allOf(
    hasStatus(status),
    isA<http.Response>().having(
      (r) => jsonDecode(r.body),
      'error',
      message == null ? contains('error') : {'error': message},
    ),
  );

  test('a missing value is null', () async {
    expect(await get('/.json'), isNull);
    expect(await get('/users.json'), isNull);
    expect(await get('/users/alice.json'), isNull);
    expect(await get('/users/alice/name.json'), isNull);
  });

  test('PUT writes at every depth, and GET reads it', () async {
    var response = await put('/users/alice.json', {
      'name': 'Alice',
      'address': {'city': 'Ipoh'},
    });
    expect(response, hasStatus(200));
    expect(response.headers['content-type'], startsWith('application/json'));
    expect(jsonDecode(response.body), {
      'address': {'city': 'Ipoh'},
      'name': 'Alice',
    });

    expect(await put('/users/alice/address/zip.json', '30000'), hasStatus(200));
    expect(await put('/users/bob.json', 'text'), hasStatus(200));

    expect(await get('/users/alice/address.json'), {
      'city': 'Ipoh',
      'zip': '30000',
    });
    expect(await get('/users/alice/name.json'), 'Alice');
    expect(await get('/users.json'), {
      'alice': {
        'address': {'city': 'Ipoh', 'zip': '30000'},
        'name': 'Alice',
      },
      'bob': 'text',
    });
    expect(await get('/.json'), {
      'users': {
        'alice': {
          'address': {'city': 'Ipoh', 'zip': '30000'},
          'name': 'Alice',
        },
        'bob': 'text',
      },
    });
  });

  test('PUT replaces a value that is not an object by one', () async {
    await put('/users/alice.json', 'text');
    await put('/users/alice/name.json', 'Alice');
    expect(await get('/users/alice.json'), {'name': 'Alice'});
  });

  test('PUT of null deletes, and removes the objects left empty', () async {
    await put('/users/alice/address/city.json', 'Ipoh');
    await put('/users/bob.json', 1);
    var response = await put('/users/alice/address/city.json', null);
    expect(response, hasStatus(200));
    expect(response.body, 'null');
    expect(await get('/users.json'), {'bob': 1});
  });

  test('PUT of a table replaces its children', () async {
    await put('/users/alice.json', 1);
    await put('/users.json', {'bob': 2, 'carol': 3});
    expect(await get('/users.json'), {'bob': 2, 'carol': 3});
    await put('/users.json', null);
    expect(await get('/users.json'), isNull);
  });

  test('the value of a table must be an object', () async {
    expect(await put('/users.json', 'text'), isError(400));
    expect(await patch('/.json', {'users': 1}), isError(400));
  });

  test('arrays are stored as objects, and read as arrays', () async {
    expect(jsonDecode((await put('/lists/a.json', ['x', 'y'])).body), [
      'x',
      'y',
    ]);
    expect(await get('/lists/a/1.json'), 'y');
    await put('/lists/a/3.json', 'z');
    expect(await get('/lists/a.json'), ['x', 'y', null, 'z']);
    await put('/lists/a/9.json', 'w');
    expect(await get('/lists/a.json'), {
      '0': 'x',
      '1': 'y',
      '3': 'z',
      '9': 'w',
    });
  });

  test('POST adds a child under a push ID', () async {
    var response = await client.post(
      Uri.parse('/messages.json'),
      body: '{"text": "Hi"}',
    );
    expect(response, hasStatus(200));
    var name = (jsonDecode(response.body) as Map)['name'] as String;
    expect(name, hasLength(20));

    var second = await client.post(
      Uri.parse('/messages/$name/replies.json'),
      body: '"Hello"',
    );
    var reply = (jsonDecode(second.body) as Map)['name'] as String;
    expect(reply.compareTo(name), greaterThan(0));

    expect(await get('/messages.json'), {
      name: {
        'replies': {reply: 'Hello'},
        'text': 'Hi',
      },
    });
  });

  test('PATCH replaces the children it names, and keeps the others', () async {
    await put('/users/alice.json', {
      'name': 'Alice',
      'age': 30,
      'address': {'city': 'Ipoh', 'zip': '30000'},
    });
    var body = {
      'name': 'Alicia',
      'address': {'city': 'Kuala Lumpur'},
      'email': null,
    };
    var response = await patch('/users/alice.json', body);
    expect(response, hasStatus(200));
    expect(jsonDecode(response.body), body);
    expect(await get('/users/alice.json'), {
      'address': {'city': 'Kuala Lumpur'},
      'age': 30,
      'name': 'Alicia',
    });
  });

  test('PATCH writes several paths, across documents and tables', () async {
    await put('/users/alice.json', {'name': 'Alice', 'age': 30});
    await put('/users/bob.json', {'name': 'Bob'});
    expect(
      await patch('/.json', {
        'users/alice/age': 31,
        'users/bob': null,
        'users/carol/name': 'Carol',
        'posts': {'p1': 'Hello'},
      }),
      hasStatus(200),
    );
    expect(await get('/.json'), {
      'posts': {'p1': 'Hello'},
      'users': {
        'alice': {'age': 31, 'name': 'Alice'},
        'carol': {'name': 'Carol'},
      },
    });
  });

  test('a path has 20 keys at most', () async {
    var path = ['users', for (var i = 1; i < 20; i++) 'a'].join('/');
    var ok = await client.patch(Uri.parse('/.json'), body: '{"$path": 1}');
    expect(ok.statusCode, 200);
    for (var response in [
      await client.patch(Uri.parse('/.json'), body: '{"$path/a": 1}'),
      await client.get(Uri.parse('/$path/a.json')),
    ]) {
      expect(response.statusCode, 400);
      expect(response.body, contains('20 keys'));
    }
  });

  test('data has 20 keys at most, with those of its path', () async {
    Object? nested(int keys) {
      Object? value = 1;
      for (var i = 0; i < keys; i++) {
        value = {'a': value};
      }
      return value;
    }

    // At the limit, in a document, a table and a list of paths.
    expect(await put('/deep/a.json', nested(18)), hasStatus(200));
    expect(await put('/deep/a.json', nested(18)), hasStatus(200));
    expect(await put('/deep.json', nested(19)), hasStatus(200));
    expect(await patch('/deep.json', {'a/a': nested(17)}), hasStatus(200));

    var path = ['deep', for (var i = 1; i < 20; i++) 'a'].join('/');
    for (var response in [
      await put('/deep/a.json', nested(19)),
      await put('/deep.json', nested(20)),
      await put('/deep/a.json', nested(200)),
      await patch('/deep.json', {'b': 1, 'a/a': nested(18)}),
      await client.post(Uri.parse('/$path.json'), body: '1'),
    ]) {
      expect(response.statusCode, 400);
      expect(response.body, contains('20 keys'));
    }
    expect((await client.get(Uri.parse('/deep/b.json'))).body, 'null');
  });

  test('a PATCH may name paths whose keys start alike', () async {
    var response = await client.patch(
      Uri.parse('/users.json'),
      body: '{"a/b": 1, "a-c/b": 2, "ab": {"c": 3}, "a/b!": 4, "a/bc": 5}',
    );
    expect(response.statusCode, 200);
  });

  test('PATCH must not name a path and its ancestor', () async {
    expect(
      await patch('/users.json', {'alice': 1, 'alice/name': 'Alice'}),
      isError(
        400,
        'Path /users/alice is an ancestor of /users/alice/name '
        'in the same update.',
      ),
    );
    // Whichever comes first.
    expect(
      await patch('/users.json', {'alice/name': 'Alice', 'alice': 1}),
      isError(
        400,
        'Path /users/alice is an ancestor of /users/alice/name '
        'in the same update.',
      ),
    );
    expect(
      await patch('/users.json', {'alice/name': 'Alice', '/alice/name': 'Al'}),
      isError(400),
    );
    expect(await patch('/users.json', 'text'), isError(400));
    expect(await patch('/users.json', {}), isError(400));
    expect(await patch('/users.json', {'a.b': 1}), isError(400));
    expect(await get('/users.json'), isNull);
  });

  test('PATCH of many paths does not hold up the server', () async {
    // Compared with one another, they took 27 seconds.
    var stopwatch = Stopwatch()..start();
    var response = await patch('/users/alice.json', {
      for (var i = 0; i < 20000; i++) 'k$i': 1,
    });
    expect(response, hasStatus(200));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('DELETE removes the value at every depth', () async {
    await put('/users.json', {
      'alice': {'name': 'Alice', 'age': 30},
      'bob': {'name': 'Bob'},
    });
    var response = await client.delete(Uri.parse('/users/alice/age.json'));
    expect(response, hasStatus(200));
    expect(response.body, 'null');
    expect(await get('/users/alice.json'), {'name': 'Alice'});

    await client.delete(Uri.parse('/users/alice.json'));
    expect(await get('/users.json'), {
      'bob': {'name': 'Bob'},
    });

    await client.delete(Uri.parse('/users.json'));
    expect(await get('/users.json'), isNull);
    expect(await client.delete(Uri.parse('/missing/x.json')), hasStatus(200));
  });

  test('PUT, POST and DELETE at the root are not allowed', () async {
    expect(await put('/.json', {'users': {}}), isError(405));
    expect(await client.post(Uri.parse('/.json'), body: '{}'), isError(405));
    expect(await client.delete(Uri.parse('/.json')), isError(405));
  });

  test('shallow=true replaces objects by true', () async {
    await put('/users.json', {
      'alice': {'name': 'Alice'},
      'bob': 2,
    });
    expect(await get('/users.json?shallow=true'), {'alice': true, 'bob': 2});
    expect(await get('/.json?shallow=true'), {'users': true});
    expect(await get('/users/bob.json?shallow=true'), 2);
    expect(
      await client.get(Uri.parse('/users.json?shallow=yes')),
      isError(400),
    );
  });

  test('print=pretty indents, and print=silent sends no body', () async {
    await put('/users/alice.json', {'name': 'Alice'});
    var response = await client.get(
      Uri.parse('/users/alice.json?print=pretty'),
    );
    expect(response.body, '{\n  "name": "Alice"\n}');

    response = await client.put(
      Uri.parse('/users/bob.json?print=silent'),
      body: '1',
    );
    expect(response, hasStatus(204));
    expect(response.body, isEmpty);
    expect(await get('/users/bob.json'), 1);

    expect(await client.get(Uri.parse('/users.json?print=loud')), isError(400));
  });

  test('callback wraps the response for JSONP', () async {
    await put('/users/alice.json', 1);
    var response = await client.get(
      Uri.parse('/users/alice.json?callback=app.receive'),
    );
    expect(response.body, 'app.receive(1);');
    expect(
      response.headers['content-type'],
      startsWith('application/javascript'),
    );
    expect(
      await client.get(Uri.parse('/users.json?callback=alert(1)')),
      isError(400),
    );
  });

  test('download sends the response as a file', () async {
    var response = await client.get(
      Uri.parse('/users.json?download=users.json'),
    );
    expect(
      response.headers['content-disposition'],
      'attachment; filename="users.json"',
    );
  });

  test('a POST can override its method', () async {
    await put('/users/alice.json', 1);
    var response = await client.post(
      Uri.parse('/users/alice.json'),
      headers: {'X-HTTP-Method-Override': 'DELETE'},
    );
    expect(response, hasStatus(200));
    expect(await get('/users/alice.json'), isNull);

    await client.post(
      Uri.parse('/users/bob.json?x-http-method-override=PUT'),
      body: '2',
    );
    expect(await get('/users/bob.json'), 2);
  });

  test('invalid requests are a 400', () async {
    expect(
      await client.put(Uri.parse('/users/alice.json'), body: '{oops'),
      isError(
        400,
        "Invalid data; couldn't parse JSON object, array, or "
        'value.',
      ),
    );
    expect(
      await client.put(Uri.parse('/users/alice.json'), body: ''),
      isError(400),
    );
    expect(await put('/user-profiles/a.json', 1), isError(400));
    expect(await put('/users/a%2Eb.json', 1), isError(400));
    expect(await put('/users/alice.json', {'a.b': 1}), isError(400));
    expect(
      await client.get(Uri.parse('/users.json?limitToFirst=1')),
      isError(
        400,
        'orderBy must be defined when other query parameters are defined.',
      ),
    );
    expect(
      await client.put(
        Uri.parse('/users.json'),
        headers: {'if-match': 'x'},
        body: '{}',
      ),
      isError(400, 'if-match is not supported on the root or a top-level key.'),
    );
    expect(await client.head(Uri.parse('/users.json')), hasStatus(405));
  });

  test('keys are URL-decoded', () async {
    await put('/users/a%20b.json', 1);
    expect(await get('/users.json'), {'a b': 1});
  });

  test('a path not ending in .json is left to the next handlers', () async {
    var response = await client.get(Uri.parse('/users'));
    expect(response.body, '"not the database"');
  });

  test('a body larger than the limit is a 413', () async {
    var small = await _client(store, maxBodyBytes: 10);
    expect(
      await small.put(Uri.parse('/users/alice.json'), body: '"${'x' * 20}"'),
      isError(413),
    );
    await small.close();
  });

  test('without a database, requests are a 503', () async {
    var unavailable = await _client(null);
    expect(
      await unavailable.get(Uri.parse('/users.json')),
      isError(503, 'The database is not available.'),
    );
    await unavailable.close();
  });

  group('queries', () {
    setUp(() async {
      await put('/scores.json', {
        'alice': {'score': 30},
        'bob': {'score': 10},
        'carol': {'score': 20},
        'dave': {'name': 'Dave'},
      });
    });

    test('filter and limit the children of a table', () async {
      expect(await get('/scores.json?orderBy="score"&startAt=15'), {
        'alice': {'score': 30},
        'carol': {'score': 20},
      });
      expect(await get('/scores.json?orderBy="score"&limitToLast=1'), {
        'alice': {'score': 30},
      });
      expect(
        await get(
          '/scores.json?orderBy="\$key"&startAfter="bob"&endAt="carol"',
        ),
        {
          'carol': {'score': 20},
        },
      );
      expect(await get('/scores.json?orderBy="score"&equalTo=99'), isNull);
    });

    test('filter the children of the root and of documents', () async {
      await put('/users/alice.json', {'a': 1, 'b': 2, 'c': 3});
      expect(await get('/users/alice.json?orderBy="\$value"&startAt=2'), {
        'b': 2,
        'c': 3,
      });
      expect(await get('/.json?orderBy="\$key"&equalTo="users"'), {
        'users': {
          'alice': {'a': 1, 'b': 2, 'c': 3},
        },
      });
    });

    test('are rejected with shallow, and on writes', () async {
      expect(
        await client.get(
          Uri.parse('/scores.json?orderBy="score"&shallow=true'),
        ),
        isError(400, 'shallow cannot be used with query parameters.'),
      );
      expect(
        await client.put(
          Uri.parse('/scores/x.json?orderBy="score"'),
          body: '1',
        ),
        isError(400, 'Query parameters are only supported on a GET.'),
      );
    });
  });

  group('ETags', () {
    Future<String> etag(String path) async {
      var response = await client.get(
        Uri.parse(path),
        headers: {'X-Firebase-ETag': 'true'},
      );
      expect(response, hasStatus(200));
      return response.headers['etag']!;
    }

    test('are sent when asked for', () async {
      await put('/users/alice.json', {'name': 'Alice'});
      expect(await etag('/users/alice.json'), etagOf({'name': 'Alice'}));
      expect(await etag('/users/bob.json'), 'null_etag');
      var response = await client.get(Uri.parse('/users/alice.json'));
      expect(response.headers['etag'], isNull);
      // With shallow, of the whole value.
      expect(
        await etag('/users.json?shallow=true'),
        etagOf({
          'alice': {'name': 'Alice'},
        }),
      );
    });

    test('a PUT with a matching if-match writes', () async {
      await put('/users/alice.json', {'name': 'Alice'});
      var response = await client.put(
        Uri.parse('/users/alice/name.json'),
        headers: {'if-match': await etag('/users/alice/name.json')},
        body: '"Alicia"',
      );
      expect(response, hasStatus(200));
      expect(response.headers['etag'], etagOf('Alicia'));
      expect(await get('/users/alice/name.json'), 'Alicia');
    });

    test(
      'a PUT with an old if-match is a 412 with the current value',
      () async {
        await put('/users/alice.json', {'name': 'Alice'});
        var old = await etag('/users/alice.json');
        await put('/users/alice/name.json', 'Alicia');
        var response = await client.put(
          Uri.parse('/users/alice.json'),
          headers: {'if-match': old},
          body: '{"name": "Al"}',
        );
        expect(response, hasStatus(412));
        expect(jsonDecode(response.body), {'name': 'Alicia'});
        expect(response.headers['etag'], etagOf({'name': 'Alicia'}));
        expect(await get('/users/alice.json'), {'name': 'Alicia'});
      },
    );

    test('null_etag creates only if there is no value', () async {
      var response = await client.put(
        Uri.parse('/users/alice.json'),
        headers: {'if-match': 'null_etag'},
        body: '1',
      );
      expect(response, hasStatus(200));
      response = await client.put(
        Uri.parse('/users/alice.json'),
        headers: {'if-match': 'null_etag'},
        body: '2',
      );
      expect(response, hasStatus(412));
      expect(response.body, '1');
      expect(await get('/users/alice.json'), 1);
    });

    test('a DELETE with if-match', () async {
      await put('/users/alice.json', 1);
      var response = await client.delete(
        Uri.parse('/users/alice.json'),
        headers: {'if-match': etagOf(2)},
      );
      expect(response, hasStatus(412));
      response = await client.delete(
        Uri.parse('/users/alice.json'),
        headers: {'if-match': etagOf(1)},
      );
      expect(response, hasStatus(200));
      expect(response.headers['etag'], 'null_etag');
      expect(await get('/users/alice.json'), isNull);
      // On a table that does not exist, the current value is null.
      expect(
        await client.delete(
          Uri.parse('/missing/x.json'),
          headers: {'if-match': etagOf(1)},
        ),
        hasStatus(412),
      );
      expect(
        await client.delete(
          Uri.parse('/missing/x.json'),
          headers: {'if-match': 'null_etag'},
        ),
        hasStatus(200),
      );
    });

    test('if-match is only for a PUT or a DELETE', () async {
      expect(
        await client.patch(
          Uri.parse('/users/alice.json'),
          headers: {'if-match': 'null_etag'},
          body: '{"a": 1}',
        ),
        isError(400, 'if-match is only supported on a PUT or a DELETE.'),
      );
    });
  });

  group('server values', () {
    test('a timestamp is the time of the write', () async {
      var before = DateTime.now().millisecondsSinceEpoch;
      var response = await put('/users/alice.json', {
        'created': {'.sv': 'timestamp'},
        'updated': {'.sv': 'timestamp'},
      });
      var after = DateTime.now().millisecondsSinceEpoch;
      var body = jsonDecode(response.body) as Map;
      expect(
        body['created'],
        allOf(greaterThanOrEqualTo(before), lessThanOrEqualTo(after)),
      );
      expect(body['updated'], body['created']);
      expect(await get('/users/alice.json'), body);
    });

    test('an increment adds to the current number', () async {
      var increment = {
        '.sv': {'increment': 5},
      };
      var response = await put('/counters/a.json', increment);
      expect(response.body, '5');
      response = await put('/counters/a.json', increment);
      expect(response.body, '10');

      response = await patch('/counters.json', {
        'a': increment,
        'b/n': increment,
      });
      expect(jsonDecode(response.body), {'a': 15, 'b/n': 5});
      expect(await get('/counters.json'), {
        'a': 15,
        'b': {'n': 5},
      });

      await put('/counters/a.json', 'text');
      expect((await put('/counters/a.json', increment)).body, '5');
    });

    test('an increment in a write of a table', () async {
      await put('/counters.json', {'a': 1});
      var response = await patch('/.json', {
        'counters': {
          'a': {
            '.sv': {'increment': 1},
          },
        },
      });
      expect(jsonDecode(response.body), {
        'counters': {'a': 2},
      });
    });

    test('concurrent increments are all counted', () async {
      await Future.wait([
        for (var i = 0; i < 20; i++)
          put('/counters/a.json', {
            '.sv': {'increment': 1},
          }),
      ]);
      expect(await get('/counters/a.json'), 20);
    });

    test('invalid server values are a 400', () async {
      expect(await put('/counters/a.json', {'.sv': 'now'}), isError(400));
      expect(await put('/counters.json', {'.sv': 'timestamp'}), isError(400));
    });
  });
}
