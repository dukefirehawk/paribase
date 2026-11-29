# senangin_client

A Dart client of a [Senangin](../../README.md) server: its Firebase Auth–compatible sign-in ([`docs/auth-spec.md`](../../docs/auth-spec.md)) and its Firebase Realtime Database–compatible JSON database ([`docs/api-spec.md`](../../docs/api-spec.md)). It is built on [`angel3_client`](https://pub.dev/packages/angel3_client), and works on the Dart VM, in Flutter and on the web.

## Connecting

```dart
import 'package:senangin_client/senangin_client.dart';

var senangin = Senangin.connect(
  'https://senangin.example.com',
  apiKey: '<an API key of auth.api_keys>',
);
```

Pass an `Angel` client of `angel3_client` to `Senangin(...)` to use another one.

## Signing in

```dart
var user = await senangin.auth.signUp('alice@example.com', 'secret', displayName: 'Alice');
await senangin.auth.signInWithPassword('alice@example.com', 'secret');
await senangin.auth.signInAnonymously();
await senangin.auth.signInWithCustomToken(tokenFromYourBackend);
await senangin.auth.signInWithCredential('google.com', idToken: googleIdToken);

senangin.auth.userChanges.listen((user) => print(user ?? 'signed out'));
await senangin.auth.signOut();
```

- **Errors:** they are `AuthException`s, whose `code` is the server's (`EMAIL_EXISTS`, `INVALID_LOGIN_CREDENTIALS`, `WEAK_PASSWORD`, …).
- **The account:** `updateProfile`, `updatePassword`, `linkWithPassword` (for an anonymous user), `unlink`, `reload` and `delete`.
- **Email actions:** `sendPasswordResetEmail`, `sendEmailVerification`, `verifyBeforeUpdateEmail`, `sendSignInLinkToEmail`, `signInWithEmailLink`, `checkActionCode`, `confirmPasswordReset` and `applyActionCode`.
- **ID tokens** are refreshed before they expire: `getIdToken()` returns a valid one, and requests to the database send it.
- **Sessions** are kept in memory. To keep them across restarts of the app, pass a `SessionStorage`, as one over Flutter's secure storage, and call `auth.restore()` at start. A session holds a refresh token: store it securely.

## The database

```dart
var alice = senangin.database.ref('users/alice');
await alice.set({'name': 'Alice', 'created': ServerValue.timestamp});
await alice.update({'age': 30, 'address/city': 'Ipoh'});
var name = await alice.child('name').get();
var message = await senangin.database.ref('messages').push({'text': 'Hi'});
await alice.remove();

var top = await senangin.database.ref('scores').orderByChild('score').limitToLast(10).get();
await senangin.database.ref('counters/visits').set(ServerValue.increment(1));
```

**Errors:**

- `PermissionDeniedException`: the rules did not allow the request.
- `PreconditionFailedException`: a conditional write found the value changed.
- `DatabaseException`: any other error.

**Transactions** read the value with its ETag, and write it only if it has not changed since, trying again if it has:

```dart
await senangin.database.ref('counters/likes').runTransaction(
  (current) => (current as int? ?? 0) + 1,
);
```

ETags, and so transactions, work below a top-level key (`counters/likes`, not `counters`).

### Streams

```dart
var subscription = senangin.database.ref('rooms').onValue.listen(
  (rooms) => print(rooms),
  onError: (e) => print(e), // as a PermissionDeniedException
);
```

`onValue` sends the value, then the value after each change, whoever made it. `onEvent` sends the server's `put` and `patch` events themselves.

- **Reconnecting:** a stream reconnects when its connection fails, waiting up to `database.maxReconnectDelay`. When its ID token expires, it reconnects with a new one.
- **Ending:** it fails with a `PermissionDeniedException` when the rules do not allow it, or stop allowing it.

**Transports.** Streams follow the server in one of two ways, chosen by `database.transport`:

- **`StreamTransport.serverSentEvents`** (the default on the Dart VM and in Flutter): a server-sent events response per stream.
- **`StreamTransport.webSocket`** (the default in browsers, where HTTP clients buffer responses): one WebSocket to `/.streams` carries every stream.
  - **Fewer connections:** it gets around browsers' limit of about six HTTP/1.1 connections per site.
  - **Tokens:** the client sends refreshed ID tokens over the socket, without reconnecting.
  - **Opening and closing:** the socket opens with the first stream, and closes `database.socketIdleTimeout` after the last one ends.

```dart
senangin.database.transport = StreamTransport.webSocket;
```

## Backends

A backend can make requests as an admin, which the database's rules do not limit:

```dart
var admin = Senangin.connect(url, apiKey: apiKey, adminKey: '<an admin key of auth.admin_keys>');
```

Keep admin keys out of client apps.

## Tests

The tests start a Senangin server in the test process, with `senangin_server`'s `SenanginTestServer` (`package:senangin_server/testing.dart`), over RethinkDB on `RETHINKDB_HOST` (default `localhost`), and are skipped without one:

```bash
podman run --rm -p 28015:28015 docker.io/library/rethinkdb:2.4
dart test
```
