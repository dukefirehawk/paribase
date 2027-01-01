import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:paribase_server/src/database/database.dart';
import 'package:test/test.dart';

import 'memory_store.dart';

/// Streams detach their response, whose request the framework then leaves
/// open: the server must close it once the stream ends, or each stream leaks
/// its request, and the request's `shutdownHooks` never run.
void main() {
  late AngelHttp http;
  late DatabaseApi api;
  late Uri base;
  late Completer<void> requestClosed;

  setUp(() async {
    requestClosed = Completer<void>();
    api = DatabaseApi(
      MemoryStore(),
      security: DatabaseSecurity.allowAll(),
      socketStallTimeout: const Duration(milliseconds: 500),
    );
    var app = Angel()
      ..fallback((req, res) {
        req.shutdownHooks.add(requestClosed.complete);
        return true;
      })
      ..fallback(api.handleRequest);
    http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
  });

  tearDown(() async {
    await api.sockets.close();
    await http.close();
  });

  test('a server-sent events stream closes its request', () async {
    var client = HttpClient();
    var request = await client.getUrl(base.resolve('/users.json'));
    request.headers.set('accept', 'text/event-stream');
    var response = await request.close();
    var started = Completer<void>();
    response.listen((_) {
      if (!started.isCompleted) started.complete();
    }, onError: (Object _) {});
    await started.future;
    expect(requestClosed.isCompleted, isFalse);

    client.close(force: true);
    await requestClosed.future.timeout(const Duration(seconds: 5));
  });

  group('a client that reads gets all of a large write', () {
    // Events made at once, of more than the 1 MB that may wait for a client
    // that does not read.
    Future<void> write() => Future.wait([
      for (var i = 0; i < 31; i++)
        api.store!.write([
          PathWrite(['many', 'v'], '$i${'x' * 100000}'),
        ]),
    ]);

    test('over server-sent events', () async {
      var client = HttpClient();
      addTearDown(() => client.close(force: true));
      var request = await client.getUrl(base.resolve('/many.json'));
      request.headers.set('accept', 'text/event-stream');
      var response = await request.close();
      var started = Completer<void>(), done = Completer<void>();
      var received = 0;
      response.listen((bytes) {
        if (!started.isCompleted) started.complete();
        received += bytes.length;
        if (received > 3000000 && !done.isCompleted) done.complete();
      }, onError: (Object _) {});
      await started.future;
      await write();
      await done.future.timeout(const Duration(seconds: 10));
      expect(requestClosed.isCompleted, isFalse);
    });

    test('over a WebSocket', () async {
      var socket = await WebSocket.connect(
        'ws://${base.authority}$streamsPath',
        protocols: [streamsProtocol],
      );
      addTearDown(socket.close);
      var started = Completer<void>(), done = Completer<void>();
      var received = 0;
      socket.listen((message) {
        if (!started.isCompleted) started.complete();
        received += (message as String).length;
        if (received > 3000000 && !done.isCompleted) done.complete();
      });
      socket.add('{"type": "subscribe", "id": "s", "path": "/many"}');
      await started.future;
      await write();
      await done.future.timeout(const Duration(seconds: 10));
      expect(requestClosed.isCompleted, isFalse);
    });
  });

  group('a client that stops reading', () {
    late HttpClient client;
    late StreamSubscription<List<int>> reading;

    /// Opens a stream that the client reads the start of, and no more.
    Future<void> stall() async {
      client = HttpClient();
      var request = await client.getUrl(base.resolve('/big.json'));
      request.headers.set('accept', 'text/event-stream');
      var response = await request.close();
      var started = Completer<void>();
      reading = response.listen((_) {
        if (!started.isCompleted) started.complete();
      }, onError: (Object _) {});
      await started.future;
      reading.pause();
    }

    Future<void> write(String value) => api.store!.write([
      PathWrite(['big', 'v'], value),
    ]);

    tearDown(() async {
      await reading.cancel();
      client.close(force: true);
    });

    test('is cut off once too much waits for it', () async {
      await stall();
      for (var i = 0; i < 60 && !requestClosed.isCompleted; i++) {
        await write('$i${'x' * 500000}');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await requestClosed.future.timeout(const Duration(seconds: 3));
    });

    test('is cut off when the rules stop allowing its stream', () async {
      await stall();
      // More than the socket takes, so that it is being written.
      await write('x' * 30000000);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(requestClosed.isCompleted, isFalse);
      await api.security.rules.save(RuleSet.parse('{"rules": {}}'));
      await requestClosed.future.timeout(const Duration(seconds: 10));
    });
  });

  test('a WebSocket of streams closes its request', () async {
    var socket = await WebSocket.connect(
      'ws://${base.authority}$streamsPath',
      protocols: [streamsProtocol],
    );
    socket.listen((_) {});
    expect(requestClosed.isCompleted, isFalse);

    await socket.close();
    await requestClosed.future.timeout(const Duration(seconds: 5));
  });
}
