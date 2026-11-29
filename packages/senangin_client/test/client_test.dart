import 'dart:async';

import 'package:async/async.dart';
import 'package:senangin_client/senangin_client.dart';
import 'package:senangin_server/src/auth/tokens.dart' show signCustomToken;
import 'package:senangin_server/src/database/rules.dart';
import 'package:test/test.dart';

import 'server.dart';

const testDatabase = 'senangin_client_test';

void main() async {
  var (connection, r) = await connectToRethinkDb();

  group('senangin_client', () {
    late final db = connection!;
    late TestServer server;
    late List<Senangin> clients;

    Senangin client({
      String? adminKey,
      SessionStorage? storage,
      Duration refreshMargin = const Duration(minutes: 5),
    }) {
      var senangin = Senangin.connect(
        '${server.base}',
        apiKey: apiKey,
        adminKey: adminKey,
        sessionStorage: storage,
        refreshMargin: refreshMargin,
      );
      senangin.database.maxReconnectDelay = const Duration(milliseconds: 500);
      clients.add(senangin);
      return senangin;
    }

    setUpAll(() async {
      if ((await r.dbList().run(db) as List).contains(testDatabase)) {
        await r.dbDrop(testDatabase).run(db);
      }
      await r.dbCreate(testDatabase).run(db);
      server = await TestServer.start(db, r, testDatabase);
    });

    tearDownAll(() async {
      await server.close();
      await r.dbDrop(testDatabase).run(db);
      db.close();
    });

    setUp(() async {
      clients = [];
      await server.rules.save(RuleSet.authenticated);
      for (var table in await r.db(testDatabase).tableList().run(db) as List) {
        if (!(table as String).startsWith('_') || table.startsWith('_auth_')) {
          await r.db(testDatabase).table(table).delete().run(db);
        }
      }
    });

    tearDown(() async {
      for (var senangin in clients) {
        await senangin.close();
      }
    });

    group('auth', () {
      test('signs up, in and out', () async {
        var senangin = client();
        var changes = <SenanginUser?>[];
        senangin.auth.userChanges.listen(changes.add);

        var user = await senangin.auth.signUp(
          'alice@example.com',
          'secret1',
          displayName: 'Alice',
        );
        expect(user.email, 'alice@example.com');
        expect(user.displayName, 'Alice');
        expect(user.isAnonymous, isFalse);
        expect(user.providerIds, ['password']);
        expect(senangin.auth.currentUser?.uid, user.uid);
        expect(await senangin.auth.getIdToken(), isNotNull);

        await senangin.auth.signOut();
        expect(senangin.auth.currentUser, isNull);
        expect(await senangin.auth.getIdToken(), isNull);

        var again = await senangin.auth.signInWithPassword(
          'alice@example.com',
          'secret1',
        );
        expect(again.uid, user.uid);
        await Future<void>.delayed(Duration.zero);
        expect(changes.map((u) => u?.uid), [user.uid, null, user.uid]);
      });

      test('throws the errors of the server, by their codes', () async {
        var senangin = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
        await expectLater(
          senangin.auth.signUp('alice@example.com', 'secret1'),
          throwsA(
            isA<AuthException>().having((e) => e.code, 'code', 'EMAIL_EXISTS'),
          ),
        );
        await expectLater(
          senangin.auth.signUp('bob@example.com', '123'),
          throwsA(
            isA<AuthException>()
                .having((e) => e.code, 'code', 'WEAK_PASSWORD')
                .having((e) => e.message, 'message', contains('6 characters')),
          ),
        );
        await expectLater(
          senangin.auth.signInWithPassword('alice@example.com', 'wrong1'),
          throwsA(
            isA<AuthException>().having(
              (e) => e.code,
              'code',
              'INVALID_LOGIN_CREDENTIALS',
            ),
          ),
        );
      });

      test('an anonymous user, given an email and a password', () async {
        var senangin = client();
        var anonymous = await senangin.auth.signInAnonymously();
        expect(anonymous.isAnonymous, isTrue);
        var linked = await senangin.auth.linkWithPassword(
          'carol@example.com',
          'secret1',
        );
        expect(linked.uid, anonymous.uid);
        expect(linked.isAnonymous, isFalse);
      });

      test('updates the profile and the password', () async {
        var senangin = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
        var user = await senangin.auth.updateProfile(
          displayName: 'Alice',
          photoUrl: 'https://example.com/a.png',
        );
        expect(user.displayName, 'Alice');
        user = await senangin.auth.updateProfile(deletePhotoUrl: true);
        expect(user.photoUrl, isNull);

        await senangin.auth.updatePassword('secret2');
        expect(await senangin.auth.getIdToken(), isNotNull);
        await senangin.auth.signOut();
        await senangin.auth.signInWithPassword('alice@example.com', 'secret2');
      });

      test('restores a session from its storage', () async {
        var storage = MemorySessionStorage();
        var first = client(storage: storage);
        var user = await first.auth.signUp('alice@example.com', 'secret1');
        expect(storage.session, isNotNull);

        var second = client(storage: storage);
        var restored = await second.auth.restore();
        expect(restored?.uid, user.uid);
        await second.auth.signOut();
        expect(storage.session, isNull);
      });

      test('refreshes ID tokens', () async {
        var senangin = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
        var first = await senangin.auth.getIdToken();
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        expect(await senangin.auth.getIdToken(), first);
        var refreshed = await senangin.auth.getIdToken(forceRefresh: true);
        expect(refreshed, isNot(first));
        expect(senangin.auth.session?.idToken, refreshed);
      });

      test('signs in with a custom token', () async {
        var senangin = client();
        var user = await senangin.auth.signInWithCustomToken(
          signCustomToken(iss: 'backend', secret: customSecret, uid: 'dave'),
        );
        expect(user.uid, 'dave');
        await senangin.auth.delete();
        expect(senangin.auth.currentUser, isNull);
      });
    });

    group('database', () {
      late Senangin senangin;

      setUp(() async {
        senangin = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
      });

      test('writes and reads values', () async {
        var users = senangin.database.ref('users');
        var alice = users.child('alice');
        expect(alice.key, 'alice');
        expect(alice.path, '/users/alice');
        expect(alice.parent?.path, '/users');

        expect(
          await alice.set({
            'name': 'Alice',
            'tags': ['a', 'b'],
          }),
          {
            'name': 'Alice',
            'tags': ['a', 'b'],
          },
        );
        expect(await alice.child('tags/1').get(), 'b');
        await alice.update({'age': 30, 'tags/2': 'c'});
        expect(await alice.get(), {
          'age': 30,
          'name': 'Alice',
          'tags': ['a', 'b', 'c'],
        });
        expect(await users.get(shallow: true), {'alice': true});

        var message = await senangin.database.ref('messages').push({
          'text': 'Hi',
        });
        expect(message.key, hasLength(20));
        expect(await message.get(), {'text': 'Hi'});

        await alice.remove();
        expect(await alice.get(), isNull);
      });

      test('queries', () async {
        var scores = senangin.database.ref('scores');
        await scores.set({
          'a': {'score': 30},
          'b': {'score': 10},
          'c': {'score': 20},
        });
        expect(await scores.orderByChild('score').startAt(15).get(), {
          'a': {'score': 30},
          'c': {'score': 20},
        });
        expect(await scores.orderByChild('score').limitToFirst(1).get(), {
          'b': {'score': 10},
        });
        expect(await scores.orderByKey().equalTo('c').get(), {
          'c': {'score': 20},
        });
      });

      test('server values', () async {
        var before = DateTime.now().millisecondsSinceEpoch;
        var counter = senangin.database.ref('counters/visits');
        expect(await counter.set(ServerValue.increment(2)), 2);
        expect(await counter.set(ServerValue.increment(3)), 5);
        var at = await senangin.database
            .ref('times/a')
            .set(ServerValue.timestamp);
        expect(at, greaterThanOrEqualTo(before));
      });

      test('conditional writes and transactions', () async {
        var ref = senangin.database.ref('counters/a');
        await ref.set(1);
        var (:value, :etag) = await ref.getWithETag();
        expect(value, 1);
        await ref.set(2);
        await expectLater(
          ref.set(3, ifMatch: etag),
          throwsA(
            isA<PreconditionFailedException>().having(
              (e) => e.current,
              'current',
              2,
            ),
          ),
        );

        // Concurrent transactions of several clients are all counted.
        var others = [for (var i = 0; i < 3; i++) client()];
        for (var other in others) {
          await other.auth.signInAnonymously();
        }
        await Future.wait([
          for (var other in [senangin, ...others])
            for (var i = 0; i < 5; i++)
              other.database
                  .ref('counters/a')
                  .runTransaction((current) => (current as int? ?? 0) + 1),
        ]);
        expect(await ref.get(), 22);
        expect(await ref.runTransaction((_) => Transaction.abort), 22);
      });

      test('the rules decide, and an admin is not limited by them', () async {
        await senangin.auth.signOut();
        await expectLater(
          senangin.database.ref('x').get(),
          throwsA(isA<PermissionDeniedException>()),
        );
        await server.rules.save(RuleSet.parse('{"rules": {}}'));
        var admin = client(adminKey: adminKey);
        await admin.database.ref('x/y').set(1);
        expect(await admin.database.ref('x/y').get(), 1);
      });
    });

    group('streams', () {
      late Senangin senangin;
      late Senangin other;

      setUp(() async {
        senangin = client();
        other = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
        await other.auth.signUp('bob@example.com', 'secret1');
      });

      test('onValue follows the changes of other clients', () async {
        await senangin.database.ref('rooms/r1').set({'title': 'Lobby'});
        var values = StreamQueue<Object?>(
          senangin.database.ref('rooms').onValue,
        );
        expect(await values.next, {
          'r1': {'title': 'Lobby'},
        });

        await other.database.ref('rooms/r2').set({'title': 'Garden'});
        expect(await values.next, {
          'r1': {'title': 'Lobby'},
          'r2': {'title': 'Garden'},
        });
        await other.database.ref('rooms/r1').remove();
        expect(await values.next, {
          'r2': {'title': 'Garden'},
        });
        await values.cancel();
      });

      test('a stream the rules do not allow fails', () async {
        await server.rules.save(RuleSet.parse('{"rules": {}}'));
        await expectLater(
          senangin.database.ref('secret').onValue.first,
          throwsA(isA<PermissionDeniedException>()),
        );
      });

      test('a stream the rules stop allowing fails', () async {
        var values = StreamQueue<Object?>(
          senangin.database.ref('rooms').onValue,
        );
        expect(await values.next, isNull);
        await server.rules.save(RuleSet.parse('{"rules": {}}'));
        await expectLater(
          values.next,
          throwsA(isA<PermissionDeniedException>()),
        );
      });
    });

    group('streams over a WebSocket', () {
      late Senangin senangin;
      late Senangin other;

      setUp(() async {
        senangin = client()..database.transport = StreamTransport.webSocket;
        other = client();
        await senangin.auth.signUp('alice@example.com', 'secret1');
        await other.auth.signUp('bob@example.com', 'secret1');
      });

      test('follow many paths over one connection', () async {
        await senangin.database.ref('rooms/r1').set({'title': 'Lobby'});
        var rooms = StreamQueue<Object?>(
          senangin.database.ref('rooms').onValue,
        );
        var notes = StreamQueue<Object?>(
          senangin.database.ref('notes/n1').onValue,
        );
        expect(await rooms.next, {
          'r1': {'title': 'Lobby'},
        });
        expect(await notes.next, isNull);

        await other.database.ref('rooms/r2').set({'title': 'Garden'});
        expect(await rooms.next, {
          'r1': {'title': 'Lobby'},
          'r2': {'title': 'Garden'},
        });
        await other.database.ref('notes/n1').set('Hello');
        expect(await notes.next, 'Hello');
        expect(senangin.database.socketConnectionsOpened, 1);
        await rooms.cancel();
        await notes.cancel();
      });

      test(
        'fail when the rules do not allow them, or stop allowing them',
        () async {
          var values = StreamQueue<Object?>(
            senangin.database.ref('rooms').onValue,
          );
          expect(await values.next, isNull);
          await server.rules.save(RuleSet.parse('{"rules": {}}'));
          await expectLater(
            values.next,
            throwsA(isA<PermissionDeniedException>()),
          );
          await expectLater(
            senangin.database.ref('secret').onValue.first,
            throwsA(isA<PermissionDeniedException>()),
          );
        },
      );

      test('reconnect when the connection is lost', () async {
        var values = StreamQueue<Object?>(
          senangin.database.ref('rooms').onValue,
        );
        expect(await values.next, isNull);
        await server.dropSockets();
        // After the reconnection, the whole value comes again.
        expect(await values.next.timeout(const Duration(seconds: 10)), isNull);
        await other.database.ref('rooms/r1').set('Back');
        expect(await values.next, {'r1': 'Back'});
        expect(senangin.database.socketConnectionsOpened, 2);
        await values.cancel();
      });
    });

    test('streams over a WebSocket go on after their token expires, on one connection', () async {
      var shortServer = await TestServer.start(
        db,
        r,
        testDatabase,
        idTokenLifetime: const Duration(seconds: 3),
      );
      var senangin = Senangin.connect(
        '${shortServer.base}',
        apiKey: apiKey,
        refreshMargin: const Duration(seconds: 1),
      )..database.transport = StreamTransport.webSocket;
      try {
        await senangin.auth.signUp('frank@example.com', 'secret1');
        var values = StreamQueue<Object?>(
          senangin.database.ref('notes').onValue,
        );
        expect(await values.next, isNull);
        await Future<void>.delayed(const Duration(seconds: 5));
        var admin = client(adminKey: adminKey);
        await admin.database.ref('notes/n1').set('Hello');
        expect(await values.next.timeout(const Duration(seconds: 10)), {
          'n1': 'Hello',
        });
        // The new tokens were sent over the same connection.
        expect(senangin.database.socketConnectionsOpened, 1);
        await values.cancel();
      } finally {
        await senangin.close();
        await shortServer.close();
      }
    });

    test('streams go on after their token expires', () async {
      var shortServer = await TestServer.start(
        db,
        r,
        testDatabase,
        idTokenLifetime: const Duration(seconds: 3),
      );
      var senangin = Senangin.connect(
        '${shortServer.base}',
        apiKey: apiKey,
        refreshMargin: const Duration(milliseconds: 500),
      );
      try {
        await senangin.auth.signUp('erin@example.com', 'secret1');
        var values = StreamQueue<Object?>(
          senangin.database.ref('notes').onValue,
        );
        expect(await values.next, isNull);
        // After the token expired, the server sent auth_revoked, and the
        // client reconnected with a new token.
        await Future<void>.delayed(const Duration(seconds: 4));
        var admin = client(adminKey: adminKey);
        await admin.database.ref('notes/n1').set('Hello');
        // The reconnection sends the whole value again; the change may be in
        // it or come after it.
        Object? value;
        do {
          value = await values.next.timeout(const Duration(seconds: 10));
        } while (value == null);
        expect(value, {'n1': 'Hello'});
        await values.cancel();
      } finally {
        await senangin.close();
        await shortServer.close();
      }
    });
  }, skip: connection == null ? 'RethinkDB is not reachable' : false);
}
