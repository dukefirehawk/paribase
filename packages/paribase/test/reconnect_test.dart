import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:paribase/paribase.dart';
import 'package:paribase/src/database.dart' show reconnectDelay;
import 'package:test/test.dart';

void main() {
  test('the delay doubles up to the longest, however many failures', () {
    const max = Duration(seconds: 30);
    expect(
      [for (var i = 0; i < 6; i++) reconnectDelay(i, max).inSeconds],
      [1, 2, 4, 8, 16, 30],
    );
    for (var failures in [53, 62, 63, 64, 1000]) {
      expect(reconnectDelay(failures, max), max, reason: '$failures');
    }
  });

  group('a stream', () {
    late HttpServer server;
    late Paribase paribase;

    /// The statuses the server answers, before it streams.
    late List<int> statuses;
    late int requests;

    setUp(() async {
      requests = 0;
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        requests++;
        var response = request.response;
        if (statuses.isNotEmpty) {
          response
            ..statusCode = statuses.removeAt(0)
            ..write('<html>Not PariBase</html>');
          await response.close();
          return;
        }
        response
          ..headers.contentType = ContentType('text', 'event-stream')
          ..write('event: put\ndata: {"path": "/", "data": "Hello"}\n\n');
        // And the connection is lost.
        await response.close();
      });
      paribase = Paribase.connect(
        'http://127.0.0.1:${server.port}',
        apiKey: 'api',
        adminKey: 'admin',
      );
      paribase.database
        ..transport = StreamTransport.serverSentEvents
        ..maxReconnectDelay = const Duration(milliseconds: 20);
    });

    tearDown(() async {
      await paribase.close();
      await server.close(force: true);
    });

    test('goes on after a proxy answers for the server', () async {
      statuses = [502, 503, 429];
      var values = StreamIterator(paribase.database.ref('notes').onValue);
      expect(await values.moveNext(), isTrue);
      expect(values.current, 'Hello');
      expect(requests, 4);

      // While it is followed, too.
      statuses = [502, 504];
      expect(await values.moveNext(), isTrue);
      await values.cancel();
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('over a WebSocket goes on after a 503 of its own', () async {
      var errors = 2, subscribes = 0, connections = 0;
      var server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => server.close(force: true));
      server
          .transform(
            WebSocketTransformer(protocolSelector: (_) => 'paribase.v1'),
          )
          .listen((socket) {
            connections++;
            socket.listen((message) {
              var json = jsonDecode(message as String) as Map;
              if (json['type'] == 'auth') {
                socket.add(jsonEncode({'type': 'auth', 'ok': true}));
              } else if (json['type'] == 'subscribe') {
                subscribes++;
                socket.add(
                  jsonEncode(
                    errors-- > 0
                        ? {
                            'type': 'error',
                            'id': json['id'],
                            'status': 503,
                            'message': 'The stream failed.',
                          }
                        : {
                            'type': 'put',
                            'id': json['id'],
                            'path': '/',
                            'data': 'Hello',
                          },
                  ),
                );
              }
            });
          });
      var paribase = Paribase.connect(
        'http://127.0.0.1:${server.port}',
        apiKey: 'api',
        adminKey: 'admin',
      );
      addTearDown(paribase.close);
      paribase.database
        ..transport = StreamTransport.webSocket
        ..maxReconnectDelay = const Duration(milliseconds: 20);
      expect(await paribase.database.ref('notes').onValue.first, 'Hello');
      expect(subscribes, 3);
      expect(connections, 1);
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('fails on an error that stays', () async {
      statuses = [400];
      await expectLater(
        paribase.database.ref('notes').onValue.first,
        throwsA(
          isA<DatabaseException>().having((e) => e.statusCode, 'status', 400),
        ),
      );
      expect(requests, 1);
    });
  });
}
