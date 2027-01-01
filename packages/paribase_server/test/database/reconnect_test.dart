import 'dart:async';
import 'dart:io';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:logging/logging.dart';
import 'package:paribase_server/src/config/plugins/rethinkdb.dart';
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
