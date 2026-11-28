import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:async/async.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:logging/logging.dart';
import 'package:senangin_server/src/database/database.dart';
import 'package:senangin_server/src/database/paths.dart';
import 'package:senangin_server/src/database/values.dart';
import 'package:test/test.dart';

import 'memory_store.dart';

const testDatabase = 'senangin_stream_test';

/// An event of a stream.
typedef Event = ({String event, Object? data});

/// A client of a stream, which reads its events, and keeps the value they
/// build, as a Firebase client does.
class StreamClient {
  final HttpClient _http;
  final HttpClientResponse response;
  final StreamQueue<Event> _events;

  /// The value at the path of the stream, built from its `put` events.
  Object? value;

  StreamClient._(this._http, this.response, this._events);

  static Future<StreamClient> connect(Uri uri) async {
    var http = HttpClient();
    var request = await http.getUrl(uri);
    request.headers.set('accept', 'text/event-stream');
    var response = await request.close();
    return StreamClient._(http, response, StreamQueue(_parse(response)));
  }

  static Stream<Event> _parse(Stream<List<int>> body) async* {
    String? event;
    Object? data;
    await for (var line
        in body.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith('event: ')) {
        event = line.substring(7);
      } else if (line.startsWith('data: ')) {
        data = jsonDecode(line.substring(6));
      } else if (line.isEmpty && event != null) {
        yield (event: event, data: data);
        event = null;
        data = null;
      }
    }
  }

  /// The next event.
  Future<Event> next() => _events.next.timeout(const Duration(seconds: 10));

  /// The next `put` event, which is applied to [value].
  Future<Map> nextPut() async {
    var event = await next();
    expect(event.event, 'put');
    var data = event.data as Map;
    value = setAt(value, splitPath(data['path'] as String), data['data']);
    return data;
  }

  /// Reads `put` events until [value] is [expected].
  Future<void> until(Object? expected) async {
    while (canonicalJson(value) != canonicalJson(expected)) {
      await nextPut();
    }
  }

  /// Whether the stream has no event in [time].
  Future<bool> isQuiet([
    Duration time = const Duration(milliseconds: 500),
  ]) async {
    try {
      await _events.peek.timeout(time);
      return false;
    } on TimeoutException {
      return true;
    }
  }

  void close() => _http.close(force: true);
}

/// Serves [store], and writes with a plain client.
class Server {
  final AngelHttp _http;
  final Uri base;
  final HttpClient _client = HttpClient();

  Server._(this._http, this.base);

  static Future<Server> start(
    DatabaseStore? store, {
    Duration keepAliveInterval = const Duration(seconds: 30),
  }) async {
    var app = Angel();
    app.fallback(
      DatabaseApi(store, keepAliveInterval: keepAliveInterval).handleRequest,
    );
    var http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);
    return Server._(http, Uri.parse('http://127.0.0.1:${server.port}'));
  }

  Future<StreamClient> watch(String path) =>
      StreamClient.connect(base.resolve(path));

  Future<int> send(String method, String path, [Object? body]) async {
    var request = await _client.openUrl(method, base.resolve(path));
    if (body != null) request.write(jsonEncode(body));
    var response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<void> close() async {
    _client.close(force: true);
    await _http.close();
  }
}

void main() async {
  Logger.root.onRecord.listen((record) {
    if (record.level >= Level.WARNING) {
      print('${record.level} ${record.message} ${record.error ?? ''}');
    }
  });

  group('streams', () {
    late MemoryStore store;
    late Server server;

    setUp(() async {
      store = MemoryStore();
      server = await Server.start(
        store,
        keepAliveInterval: const Duration(milliseconds: 200),
      );
    });

    tearDown(() => server.close());

    test('send the value, then its changes', () async {
      await server.send('PUT', '/users/alice.json', {'name': 'Alice'});
      var stream = await server.watch('/users.json');
      expect(stream.response.statusCode, 200);
      expect(
        stream.response.headers.contentType?.mimeType,
        'text/event-stream',
      );
      expect(stream.response.headers.value('cache-control'), 'no-cache');

      expect(await stream.nextPut(), {
        'path': '/',
        'data': {
          'alice': {'name': 'Alice'},
        },
      });
      await server.send('PUT', '/users/bob.json', ['x', 'y']);
      expect(await stream.nextPut(), {
        'path': '/',
        'data': {
          'alice': {'name': 'Alice'},
          'bob': ['x', 'y'],
        },
      });
      stream.close();
    });

    test('a stream on nothing starts with null', () async {
      var stream = await server.watch('/users/alice.json');
      expect(await stream.nextPut(), {'path': '/', 'data': null});
      stream.close();
    });

    test('send keep-alive events when quiet', () async {
      var stream = await server.watch('/users.json');
      await stream.nextPut();
      expect(await stream.next(), (event: 'keep-alive', data: null));
      stream.close();
    });

    test('stop following the value when the client disconnects', () async {
      var stream = await server.watch('/users.json');
      await stream.nextPut();
      expect(store.watchers, 1);
      stream.close();
      for (var i = 0; i < 50 && store.watchers > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(store.watchers, 0);
    });

    Future<(int, Object?)> openError(Server server, String path) async {
      var http = HttpClient();
      var request = await http.getUrl(server.base.resolve(path));
      request.headers.set('accept', 'text/event-stream');
      var response = await request.close();
      var body = await response.transform(utf8.decoder).join();
      http.close();
      return (response.statusCode, jsonDecode(body));
    }

    test('errors before the stream are ordinary responses', () async {
      Future<void> expectError(
        Server server,
        String path,
        int status,
        Object? body,
      ) async {
        var (actualStatus, actualBody) = await openError(server, path);
        expect(actualStatus, status, reason: path);
        expect(actualBody, body, reason: path);
      }

      await expectError(server, '/users.json?orderBy="\$key"', 400, {
        'error': 'Query parameters are not supported on streams yet.',
      });
      await expectError(server, '/users.json?shallow=true', 400, {
        'error': 'shallow is not supported on streams.',
      });
      await expectError(server, '/user-profiles.json', 400, contains('error'));

      var unavailable = await Server.start(null);
      await expectError(unavailable, '/users.json', 503, {
        'error': 'The database is not available.',
      });
      await unavailable.close();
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

  group('RethinkDB streams', () {
    // Used only when the database is reachable: otherwise the tests are
    // skipped.
    late final db = connection!;
    late Server server;
    late List<StreamClient> streams;

    Future<StreamClient> watch(String path) async {
      var stream = await server.watch(path);
      streams.add(stream);
      return stream;
    }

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

    setUp(() async {
      for (var table in await r.tableList().run(db) as List) {
        await r.tableDrop(table).run(db);
      }
      streams = [];
      server = await Server.start(
        RethinkStore(db, r, database: testDatabase, autoCreateTables: true),
      );
    });

    tearDown(() async {
      for (var stream in streams) {
        stream.close();
      }
      await server.close();
    });

    test('a table: its documents, then each change', () async {
      await server.send('PUT', '/users.json', {
        'alice': {'name': 'Alice'},
        'bob': 2,
      });
      var stream = await watch('/users.json');
      expect(await stream.nextPut(), {
        'path': '/',
        'data': {
          'alice': {'name': 'Alice'},
          'bob': 2,
        },
      });

      await server.send('PUT', '/users/alice/age.json', 30);
      expect(await stream.nextPut(), {
        'path': '/alice',
        'data': {'age': 30, 'name': 'Alice'},
      });
      await server.send('DELETE', '/users/bob.json');
      expect(await stream.nextPut(), {'path': '/bob', 'data': null});

      // A change made directly in the database.
      await r.table('users').insert({'id': 'carol', 'value': 'C'}).run(db);
      expect(await stream.nextPut(), {'path': '/carol', 'data': 'C'});
      // A document without a value is not part of the tree.
      await r.table('users').insert({'id': 'x', 'message': 'Hi'}).run(db);
      expect(await stream.isQuiet(), isTrue);
    });

    test('the root: every table, and tables created and dropped', () async {
      await server.send('PUT', '/users/alice.json', 1);
      var stream = await watch('/.json');
      expect(await stream.nextPut(), {
        'path': '/',
        'data': {
          'users': {'alice': 1},
        },
      });

      await server.send('PUT', '/users/bob.json', 2);
      expect(await stream.nextPut(), {'path': '/users/bob', 'data': 2});

      // A new table, which the stream starts to follow.
      await server.send('PUT', '/posts/p1.json', 'Hello');
      await stream.until({
        'posts': {'p1': 'Hello'},
        'users': {'alice': 1, 'bob': 2},
      });
      await server.send('PUT', '/posts/p2.json', 'Bye');
      expect(await stream.nextPut(), {'path': '/posts/p2', 'data': 'Bye'});

      await r.tableDrop('users').run(db);
      expect(await stream.nextPut(), {'path': '/users', 'data': null});
      expect(stream.value, {
        'posts': {'p1': 'Hello', 'p2': 'Bye'},
      });
    });

    test('a nested path: only its own changes', () async {
      await server.send('PUT', '/users/alice.json', {
        'name': 'Alice',
        'address': {'city': 'Ipoh'},
      });
      var stream = await watch('/users/alice/address.json');
      expect(await stream.nextPut(), {
        'path': '/',
        'data': {'city': 'Ipoh'},
      });

      await server.send('PUT', '/users/alice/name.json', 'Alicia');
      expect(await stream.isQuiet(), isTrue);

      await server.send('PUT', '/users/alice/address/zip.json', '30000');
      expect(await stream.nextPut(), {
        'path': '/',
        'data': {'city': 'Ipoh', 'zip': '30000'},
      });
      await server.send('DELETE', '/users/alice.json');
      expect(await stream.nextPut(), {'path': '/', 'data': null});
    });

    test('a document of a table that does not exist yet', () async {
      var stream = await watch('/users/alice.json');
      expect(await stream.nextPut(), {'path': '/', 'data': null});
      await server.send('PUT', '/users/bob.json', 2);
      await server.send('PUT', '/users/alice.json', {'name': 'Alice'});
      await stream.until({'name': 'Alice'});
      await r.tableDrop('users').run(db);
      expect(await stream.nextPut(), {'path': '/', 'data': null});
    });

    test('a table that does not exist yet, created and dropped', () async {
      var stream = await watch('/users.json');
      expect(await stream.nextPut(), {'path': '/', 'data': null});
      await server.send('PUT', '/users/alice.json', 1);
      await stream.until({'alice': 1});
      await r.tableDrop('users').run(db);
      await stream.until(null);
    });

    test('the root of a database that does not exist yet', () async {
      const missing = 'senangin_stream_test_missing';
      if ((await r.dbList().run(db) as List).contains(missing)) {
        await r.dbDrop(missing).run(db);
      }
      var other = await Server.start(
        RethinkStore(db, r, database: missing, autoCreateTables: true),
      );
      var stream = await other.watch('/.json');
      streams.add(stream);
      expect(await stream.nextPut(), {'path': '/', 'data': null});
      await other.send('PUT', '/users/alice.json', 1);
      await stream.until({
        'users': {'alice': 1},
      });
      stream.close();
      await other.close();
      await r.dbDrop(missing).run(db);
    });

    test('many streams follow the same table', () async {
      var clients = [for (var i = 0; i < 10; i++) await watch('/users.json')];
      for (var client in clients) {
        expect(await client.nextPut(), {'path': '/', 'data': null});
      }
      await server.send('PATCH', '/users.json', {'a': 1, 'b': 2});
      for (var client in clients) {
        await client.until({'a': 1, 'b': 2});
      }
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
