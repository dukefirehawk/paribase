import 'dart:async';
import 'dart:io';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:logging/logging.dart';
import 'package:paribase_server/src/config/plugins/rethinkdb.dart';
import 'package:paribase_server/src/database/errors.dart';
import 'package:paribase_server/src/database/rules.dart';
import 'package:paribase_server/src/database/security.dart';
import 'package:test/test.dart';

/// A proxy of RethinkDB, which the test stops and starts, as the database
/// restarting.
class Proxy {
  final String host;
  ServerSocket? _server;
  final _sockets = <Socket>{};
  var port = 0;

  Proxy(this.host);

  Future<void> start() async {
    var server = _server = await ServerSocket.bind('127.0.0.1', port);
    port = server.port;
    server.listen((client) async {
      _sockets.add(client);
      var database = await Socket.connect(host, 28015);
      _sockets.add(database);
      void pipe(Socket from, Socket to) =>
          from.listen(to.add, onError: (Object _) {}, onDone: to.destroy);
      pipe(client, database);
      pipe(database, client);
      client.done.ignore();
      database.done.ignore();
    });
  }

  Future<void> stop() async {
    await _server?.close();
    for (var socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }
}

void main() async {
  var host = Platform.environment['RETHINKDB_HOST'] ?? 'localhost';
  var reachable = true;
  try {
    var socket = await Socket.connect(
      host,
      28015,
      timeout: const Duration(seconds: 2),
    );
    socket.destroy();
  } catch (_) {
    reachable = false;
  }

  group('ConnectionKeeper', () {
    var r = RethinkDb();
    late Proxy proxy;
    late ConnectionKeeper keeper;
    // The one first opened, as the stores keep it.
    late Connection opened;

    Future<Object?> query() async =>
        r.expr(1).add(1).run(ConnectionKeeper.currentOf(opened));

    setUp(() async {
      proxy = Proxy(host);
      await proxy.start();
      Future<Connection> connect() =>
          r.connect(host: '127.0.0.1', port: proxy.port);
      opened = await connect();
      keeper = ConnectionKeeper(
        opened,
        connect: connect,
        logger: Logger.detached('test'),
      );
    });

    tearDown(() async {
      keeper.close();
      await proxy.stop();
    });

    test('opens a lost connection again, each time', () async {
      expect(await query(), 2);
      for (var i = 0; i < 2; i++) {
        await proxy.stop();
        // Long enough for attempts to fail.
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        await expectLater(query(), throwsA(isA<RqlDriverError>()));

        await proxy.start();
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        expect(await query(), 2);
      }
    });

    test('opens it again under requests', () async {
      await proxy.stop();
      await proxy.start();
      // Queries go on all the while, also during the login.
      var succeeded = 0;
      var stopwatch = Stopwatch()..start();
      while (stopwatch.elapsed < const Duration(seconds: 8)) {
        unawaited(query().then((_) => succeeded++, onError: (_) => 0));
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(succeeded, greaterThan(100));
      expect(await query(), 2);
    });

    test('rules and users changed meanwhile are known at once', () async {
      const database = 'paribase_reconnect_test';
      var direct = await r.connect(host: host, port: 28015);
      addTearDown(() async {
        await r.dbDrop(database).run(direct);
        direct.close();
      });
      if ((await r.dbList().run(direct) as List).contains(database)) {
        await r.dbDrop(database).run(direct);
      }
      await r.dbCreate(database).run(direct);
      var userTable = r.db(database).table('_auth_users');
      await r.db(database).tableCreate('_auth_users').run(direct);
      await userTable.wait().run(direct);
      await userTable
          .insert({'id': 'alice', 'validSince': 0, 'disabled': false})
          .run(direct);

      var logger = Logger.detached('test');
      var rules = RethinkRules(
        opened,
        r,
        database: database,
        defaults: RuleSet.public,
        logger: logger,
      );
      addTearDown(rules.close);
      var users = RethinkUserStatuses(
        opened,
        r,
        database: database,
        logger: logger,
      );
      addTearDown(users.close);
      await rules.save(RuleSet.public);
      await rules.ready;
      expect((await users.status('alice'))!.revocations, 0);
      var everyone = users.changes.firstWhere(
        (u) => u == UserStatuses.everyone,
      );

      await proxy.stop();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      const closed = '{"rules": {}}';
      await r
          .db(database)
          .table('_rules')
          .insert({'id': 'rules', 'source': closed}, {'conflict': 'replace'})
          .run(direct);
      await userTable.get('alice').update({'revocations': 1}).run(direct);
      await proxy.start();

      // Requests are refused until the rules are read again: never are the old
      // ones taken for those of now.
      var waited = Stopwatch()..start();
      while (true) {
        try {
          await rules.ready;
          break;
        } on DatabaseException catch (e) {
          expect(e.statusCode, 503);
          expect(waited.elapsed, lessThan(const Duration(seconds: 10)));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(rules.current.source, closed);
      await everyone.timeout(const Duration(seconds: 10));
      expect((await users.status('alice'))!.revocations, 1);
    });

    test('leaves a closed one closed', () async {
      keeper.close();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(keeper.connection.isClosed, isTrue);
      expect(keeper.connection, same(opened));
    });
  }, skip: reachable ? false : 'RethinkDB is not reachable');

  test('an attempt that the server does not answer leaves no socket', () async {
    // On every address, as RETHINKDB_HOST may name another than 127.0.0.1.
    var silent = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(silent.close);
    var closed = Completer<void>();
    silent.listen((socket) {
      socket.listen(
        (_) {},
        onDone: closed.complete,
        onError: (Object _) => closed.complete(),
      );
    });
    await expectLater(
      connectToRethinkDb({
        'rethinkdb': {
          'host': '127.0.0.1',
          'port': silent.port,
          'timeout_in_seconds': 1,
        },
      }),
      throwsA(isA<TimeoutException>()),
    );
    await closed.future.timeout(const Duration(seconds: 3));
  });
}
