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
    api = DatabaseApi(MemoryStore(), security: DatabaseSecurity.allowAll());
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
