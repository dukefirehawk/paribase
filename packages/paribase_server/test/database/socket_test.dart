import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:async/async.dart';
import 'package:paribase_server/src/auth/tokens.dart';
import 'package:paribase_server/src/database/database.dart';
import 'package:test/test.dart';

import 'memory_store.dart';

const adminKey = 'an-admin-key-of-at-least-32-bytes!!';
final signingKey = OpenIdSigningKey.generate(keyId: 'socket-test');

IdTokens idTokens({Duration lifetime = const Duration(hours: 1)}) => IdTokens(
  keys: [signingKey],
  issuer: 'https://auth.example.com',
  projectId: 'demo',
  lifetime: lifetime,
);

/// A server of the database API, for its streams over a WebSocket.
class SocketServer {
  final AngelHttp _http;
  final DatabaseApi api;
  final Uri base;

  SocketServer._(this._http, this.api, this.base);

  static Future<SocketServer> start(
    DatabaseStore? store,
    DatabaseSecurity security, {
    Duration reauthenticationTimeout = const Duration(seconds: 60),
    int maxQueuedBytes = 1024 * 1024,
    Duration stallTimeout = const Duration(seconds: 10),
  }) async {
    var api = DatabaseApi(
      store,
      security: security,
      socketReauthenticationTimeout: reauthenticationTimeout,
      socketMaxQueuedBytes: maxQueuedBytes,
      socketStallTimeout: stallTimeout,
    );
    var app = Angel()..fallback(api.handleRequest);
    var http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);
    return SocketServer._(
      http,
      api,
      Uri.parse('http://127.0.0.1:${server.port}'),
    );
  }

  Future<Client> connect() async => Client(
    await WebSocket.connect(
      'ws://${base.authority}$streamsPath',
      protocols: [streamsProtocol],
    ),
  );

  Future<void> close() async {
    await api.sockets.close();
    await _http.close();
  }
}

/// A client of the protocol.
class Client {
  final WebSocket socket;
  late final StreamQueue<Map<String, Object?>> _messages;

  Client(this.socket) {
    _messages = StreamQueue(
      socket.map((m) => jsonDecode(m as String) as Map<String, Object?>),
    );
  }

  void send(Map<String, Object?> message) => socket.add(jsonEncode(message));

  Future<Map<String, Object?>> next() =>
      _messages.next.timeout(const Duration(seconds: 10));

  /// The next message of [type] (and of [id]), skipping others.
  Future<Map<String, Object?>> nextOf(String type, [String? id]) async {
    while (true) {
      var message = await next();
      if (message['type'] == type && (id == null || message['id'] == id)) {
        return message;
      }
    }
  }

  /// Whether the server closes the connection, and with which code.
  Future<int?> closed() async {
    while (await _messages.hasNext.timeout(const Duration(seconds: 10))) {
      await _messages.next;
    }
    return socket.closeCode;
  }

  /// Whether no message comes in [time].
  Future<bool> isQuiet([
    Duration time = const Duration(milliseconds: 400),
  ]) async {
    try {
      await _messages.peek.timeout(time);
      return false;
    } on TimeoutException {
      return true;
    }
  }

  Future<void> close() => socket.close();
}

/// Rules that can be lost, as when the database is.
class WaitingRules extends MemoryRules {
  final gate = Completer<void>();
  final asked = Completer<void>();

  WaitingRules(super.current);

  /// Whether reading them fails, or waits until [gate] completes.
  var failing = false, waits = false;

  @override
  Future<void> get ready async {
    if (failing) throw const DatabaseException(503, 'Not available yet.');
    if (!waits) return;
    asked.complete();
    await gate.future;
  }
}

void main() {
  late MemoryStore store;
  late MemoryRules rules;
  late MemoryUserStatuses users;
  late DatabaseSecurity security;
  late SocketServer server;

  String token(String uid, {Duration lifetime = const Duration(hours: 1)}) {
    users.statuses.putIfAbsent(
      uid,
      () => UserStatus(validSince: epochSeconds() - 60),
    );
    return idTokens(lifetime: lifetime)
        .sign(uid: uid, authTime: epochSeconds(), signInProvider: 'password');
  }

  Future<void> write(List<String> keys, Object? value) =>
      store.write([PathWrite(keys, value)]);

  setUp(() async {
    store = MemoryStore();
    rules = MemoryRules(RuleSet.public);
    users = MemoryUserStatuses();
    security = DatabaseSecurity(
      idTokens: idTokens(),
      adminKeys: {adminKey},
      rules: rules,
      users: users,
    );
    server = await SocketServer.start(store, security);
  });

  tearDown(() => server.close());

  group('while the rules cannot be read', () {
    late WaitingRules waiting;
    late SocketServer server;

    setUp(() async {
      waiting = WaitingRules(RuleSet.public);
      server = await SocketServer.start(
        store,
        DatabaseSecurity(idTokens: idTokens(), rules: waiting, users: users),
      );
    });

    tearDown(() => server.close());

    test('a token is not refused, but the connection closed', () async {
      var client = await server.connect();
      waiting.failing = true;
      client.send({'type': 'auth', 'token': token('alice')});
      expect(await client.closed(), WebSocketStatus.internalServerError);
    });

    test('a subscription gets a 503', () async {
      var client = await server.connect();
      waiting.failing = true;
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      var error = await client.next();
      expect(error['type'], 'error');
      expect(error['id'], 's1');
      expect(error['status'], 503);
      await client.close();
    });

    test('one that waits when the connection ends is not started', () async {
      var client = await server.connect();
      waiting.waits = true;
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      await waiting.asked.future;
      await server.api.sockets.close();
      waiting.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(store.watchers, 0);
      await client.close();
    });
  });

  group('the connection', () {
    test('needs the subprotocol, and a database', () async {
      await expectLater(
        WebSocket.connect('ws://${server.base.authority}$streamsPath'),
        throwsA(isA<WebSocketException>()),
      );
      var http = HttpClient();
      var request = await http.getUrl(server.base.resolve(streamsPath));
      var response = await request.close();
      expect(response.statusCode, 400);
      http.close();

      var unavailable = await SocketServer.start(null, security);
      await expectLater(
        WebSocket.connect(
          'ws://${unavailable.base.authority}$streamsPath',
          protocols: [streamsProtocol],
        ),
        throwsA(isA<WebSocketException>()),
      );
      await unavailable.close();
    });

    test('answers pings', () async {
      var client = await server.connect();
      expect(client.socket.protocol, streamsProtocol);
      client.send({'type': 'ping'});
      expect(await client.next(), {'type': 'pong'});
      await client.close();
    });

    test('closes with 1002 for invalid messages', () async {
      for (var message in <Object>[
        'not json',
        '[1]',
        '{"type": "dance"}',
        [1, 2, 3],
      ]) {
        var client = await server.connect();
        client.socket.add(message);
        expect(
          await client.closed(),
          WebSocketStatus.protocolError,
          reason: '$message',
        );
      }
    });

    test('closes with 1009 for messages larger than 64 KB', () async {
      var client = await server.connect();
      client.send({'type': 'ping', 'padding': 'x' * (65 * 1024)});
      expect(await client.closed(), WebSocketStatus.messageTooBig);
    });

    test('closes with 1001 when the server stops', () async {
      var client = await server.connect();
      client.send({'type': 'ping'});
      await client.next();
      await server.api.sockets.close();
      expect(await client.closed(), WebSocketStatus.goingAway);
    });
  });

  group('subscriptions', () {
    test('carry many paths over one connection', () async {
      await write(['rooms', 'r1'], {'title': 'Lobby'});
      var client = await server.connect();
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      client.send({'type': 'subscribe', 'id': 's2', 'path': '/notes/n1'});
      var first = [await client.next(), await client.next()];
      expect(
        first,
        containsAll([
          {
            'type': 'put',
            'id': 's1',
            'path': '/',
            'data': {
              'r1': {'title': 'Lobby'},
            },
          },
          {'type': 'put', 'id': 's2', 'path': '/', 'data': null},
        ]),
      );

      await write(['notes', 'n1'], 'Hello');
      expect(await client.nextOf('put', 's2'), {
        'type': 'put',
        'id': 's2',
        'path': '/',
        'data': 'Hello',
      });

      client.send({'type': 'unsubscribe', 'id': 's2'});
      client.send({'type': 'ping'});
      await client.nextOf('pong');
      await write(['notes', 'n1'], 'Bye');
      await write(['rooms', 'r2'], {'title': 'Garden'});
      var next = await client.nextOf('put');
      expect(next['id'], 's1');
      await client.close();
    });

    test('refuse taken ids, invalid paths and too many', () async {
      var client = await server.connect();
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/a'});
      await client.nextOf('put', 's1');
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/b'});
      expect(await client.nextOf('error'), {
        'type': 'error',
        'id': 's1',
        'status': 400,
        'message': 'The id is already used.',
      });
      client.send({'type': 'subscribe', 'id': 's2', 'path': '/user-profiles'});
      expect((await client.nextOf('error'))['id'], 's2');
      client.send({'type': 'subscribe', 'path': '/a'});
      expect((await client.nextOf('error')).containsKey('id'), isFalse);

      for (var i = 0; i < 99; i++) {
        client.send({'type': 'subscribe', 'id': 'n$i', 'path': '/a'});
      }
      client.send({'type': 'subscribe', 'id': 'one-too-many', 'path': '/a'});
      var error = await client.nextOf('error', 'one-too-many');
      expect(error['message'], contains('at most 100'));
      await client.close();
    });
  });

  group('authentication and rules', () {
    setUp(() => rules.save(RuleSet.authenticated));

    test('a subscription the rules do not allow is cancelled', () async {
      var client = await server.connect();
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      expect(await client.next(), {'type': 'cancel', 'id': 's1'});
      await client.close();
    });

    test('auth makes the connection the token\'s user', () async {
      var client = await server.connect();
      client.send({'type': 'auth', 'token': 'nonsense'});
      expect(await client.next(), {
        'type': 'auth',
        'ok': false,
        'message': 'Invalid token.',
      });
      client.send({'type': 'auth', 'token': token('alice')});
      expect(await client.next(), {'type': 'auth', 'ok': true});
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      expect((await client.next())['type'], 'put');

      // Signed out, the subscription is no longer allowed.
      client.send({'type': 'auth', 'token': null});
      expect(await client.next(), {'type': 'auth', 'ok': true});
      expect(await client.next(), {'type': 'cancel', 'id': 's1'});
      await client.close();
    });

    test('a change of the rules cancels what they stop allowing', () async {
      var client = await server.connect();
      client.send({'type': 'auth', 'token': adminKey});
      await client.next();
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      await client.next();

      var user = await server.connect();
      user.send({'type': 'auth', 'token': token('bob')});
      await user.next();
      user.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      await user.next();
      await rules.save(RuleSet.parse('{"rules": {}}'));
      expect(await user.next(), {'type': 'cancel', 'id': 's1'});
      // An admin is not limited by the rules.
      expect(await client.isQuiet(), isTrue);
      await client.close();
      await user.close();
    });

    test('auth_revoked pauses, and a new token resumes', () async {
      var client = await server.connect();
      client.send({
        'type': 'auth',
        'token': token('alice', lifetime: const Duration(seconds: 2)),
      });
      await client.next();
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      expect(await client.next(), {
        'type': 'put',
        'id': 's1',
        'path': '/',
        'data': null,
      });
      expect(await client.nextOf('auth_revoked'), {
        'type': 'auth_revoked',
        'message': 'The credential has expired.',
      });
      // Paused: changes are not sent.
      await write(['rooms', 'r1'], 'Lobby');
      expect(await client.isQuiet(), isTrue);

      client.send({'type': 'auth', 'token': token('alice')});
      expect(await client.next(), {'type': 'auth', 'ok': true});
      expect(await client.next(), {
        'type': 'put',
        'id': 's1',
        'path': '/',
        'data': {'r1': 'Lobby'},
      });
      await client.close();
    });

    test('a revoked user is paused too', () async {
      var client = await server.connect();
      client.send({'type': 'auth', 'token': token('alice')});
      await client.next();
      users.set('alice', UserStatus(validSince: epochSeconds() + 10));
      expect((await client.next())['type'], 'auth_revoked');
      await client.close();
    });

    test('a user revoked unnoticed cannot subscribe', () async {
      var client = await server.connect();
      client.send({'type': 'auth', 'token': token('alice')});
      await client.next();
      // As while the database was away: no change is told of.
      users.statuses['alice'] = UserStatus(validSince: 0, revocations: 1);
      client.send({'type': 'subscribe', 'id': 's1', 'path': '/rooms'});
      expect((await client.next())['type'], 'auth_revoked');
      expect(store.watchers, 0);
      await client.close();
    });

    test('users are checked again once changes may have been missed', () async {
      var client = await server.connect();
      client.send({'type': 'auth', 'token': token('alice')});
      await client.next();
      users.statuses['alice'] = UserStatus(validSince: 0, revocations: 1);
      users.set(UserStatuses.everyone, null);
      expect((await client.next())['type'], 'auth_revoked');
      await client.close();
    });

    test('a user who cannot be checked again is disconnected', () async {
      var failing = FailingUsers()
        ..statuses['alice'] = UserStatus(validSince: 0);
      var server = await SocketServer.start(
        store,
        DatabaseSecurity(idTokens: idTokens(), rules: rules, users: failing),
      );
      var client = await server.connect();
      client.send({'type': 'auth', 'token': token('alice')});
      await client.next();
      failing.failing = true;
      failing.set(UserStatuses.everyone, null);
      expect(await client.closed(), WebSocketStatus.internalServerError);
      await server.close();
    });

    test('without a new token, the connection closes with 1008', () async {
      var quick = await SocketServer.start(
        store,
        security,
        reauthenticationTimeout: const Duration(milliseconds: 500),
      );
      var client = await quick.connect();
      client.send({
        'type': 'auth',
        'token': token('alice', lifetime: const Duration(seconds: 1)),
      });
      await client.next();
      expect(await client.closed(), WebSocketStatus.policyViolation);
      await quick.close();
    });
  });

  group('a client that reads slowly', () {
    /// A client of `/big` and `/small`, whose socket the test reads.
    Future<(SocketServer, StreamIterator<List<int>>)> connect({
      required int maxQueuedBytes,
      required Duration stallTimeout,
    }) async {
      var server = await SocketServer.start(
        store,
        security,
        maxQueuedBytes: maxQueuedBytes,
        stallTimeout: stallTimeout,
      );
      var socket = await Socket.connect('127.0.0.1', server.base.port);
      socket.write(
        'GET $streamsPath HTTP/1.1\r\nHost: localhost\r\n'
        'Connection: Upgrade\r\nUpgrade: websocket\r\n'
        'Sec-WebSocket-Version: 13\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        'Sec-WebSocket-Protocol: $streamsProtocol\r\n\r\n',
      );
      var reading = StreamIterator<List<int>>(socket);
      await reading.moveNext();
      for (var path in ['big', 'small']) {
        var message = utf8.encode(
          jsonEncode({'type': 'subscribe', 'id': path, 'path': '/$path'}),
        );
        // Masked with zeros.
        socket.add([0x81, 0x80 | message.length, 0, 0, 0, 0, ...message]);
      }
      while (store.watchers < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      addTearDown(() async {
        socket.destroy();
        await server.close();
      });
      return (server, reading);
    }

    test('has longer for a large event that a small one follows', () async {
      var (server, reading) = await connect(
        maxQueuedBytes: 1024,
        stallTimeout: const Duration(milliseconds: 300),
      );
      // Both in one turn of the event loop.
      await store.write([
        PathWrite(['big'], {'v': 'x' * (24 * 1024 * 1024)}),
        PathWrite(['small'], {'v': 1}),
      ]);
      await write(['small'], {'v': 'x' * 2000});
      // It reads nothing for longer than the timeout, then all.
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(server.api.sockets.connections, 1);
      var read = 0;
      while (read < 24 * 1024 * 1024 + 2000 && await reading.moveNext()) {
        read += reading.current.length;
      }
      expect(read, greaterThan(24 * 1024 * 1024 + 2000));
    });

    test('is cut off once 32 times the limit waits', () async {
      const size = 512 * 1024;
      var (server, reading) = await connect(
        maxQueuedBytes: size,
        stallTimeout: const Duration(minutes: 1),
      );
      // It goes on reading, but less than what comes.
      var written = 0;
      while (server.api.sockets.connections > 0 && written < 400) {
        await write(['big'], {'v': '${written++}${'x' * size}'});
        // All that arrived: some megabytes of the 15 written since.
        if (written % 30 == 0) await reading.moveNext();
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(server.api.sockets.connections, 0);
    });
  });

  test('a client that reads too slowly is cut off', () async {
    var slow = await SocketServer.start(
      store,
      security,
      maxQueuedBytes: 64 * 1024,
    );
    var socket = await WebSocket.connect(
      'ws://${slow.base.authority}$streamsPath',
      protocols: [streamsProtocol],
    );
    var reading = socket.listen((_) {});
    socket.add(jsonEncode({'type': 'subscribe', 'id': 's1', 'path': '/big'}));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // The client stops reading, and values keep coming.
    reading.pause();
    for (var i = 0; i < 40 && slow.api.sockets.connections > 0; i++) {
      await write(['big', 'v'], '$i${'x' * 500000}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    for (var i = 0; i < 50 && slow.api.sockets.connections > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(slow.api.sockets.connections, 0);
    await reading.cancel();
    await slow.close();
  });
}
