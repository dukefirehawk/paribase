# PariBase

[![PariBase](../../assets/branding/paribase_logo-3.png)](https://github.com/dukefirehawk/paribase)

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/paribase?include_prereleases)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dukefirehawk/paribase)](https://github.com/dukefirehawk/paribase/blob/master/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

A Dart client of a [PariBase](../../README.md) server: its Firebase Auth–compatible sign-in ([`docs/auth-spec.md`](../../docs/auth-spec.md)) and its Firebase Realtime Database–compatible JSON database ([`docs/api-spec.md`](../../docs/api-spec.md)). It is built on [`angel3_client`](https://pub.dev/packages/angel3_client), and works on the Dart VM, in Flutter and on the web.

See [Firebase-compatible APIs](../../docs/list-api.md) for what the server supports.

## Installing

The package is not published to pub.dev. Depend on it from Git:

```yaml
dependencies:
  paribase:
    git:
      url: https://github.com/dukefirehawk/paribase.git
      path: packages/paribase
```

## The server

The server is published as a container image, [`ghcr.io/dukefirehawk/paribase`](https://github.com/dukefirehawk/paribase/pkgs/container/paribase), tagged `main`, each release's version, and `sha-<commit>`:

```bash
podman pull ghcr.io/dukefirehawk/paribase:main
```

The client needs a server with both APIs turned on (see [Running with Podman](../paribase_server/contrib/deployment/README.md) for the environment variables):

- **The Auth API:** `auth.enabled`, a signing key, and an API key of `auth.api_keys` to pass to `Paribase.connect`. `dart bin/keys.dart`, in `paribase_server`, generates them.
- **Sign-in methods:** those the app uses, in `auth.sign_in_methods`: `password`, `anonymous`, `email_link` or `custom_token`. Identity providers are configured in `auth.providers` instead.
- **The database API:** `database.enabled`, and rules that let signed-in users in: `default_rules: authenticated`, or rules of your own.

## Connecting

```dart
import 'package:paribase/paribase.dart';

var paribase = Paribase.connect(
  'https://paribase.example.com',
  apiKey: '<an API key of auth.api_keys>',
);
```

Pass an `Angel` client of `angel3_client` to `Paribase(...)` to use another one.

## Signing in

```dart
var user = await paribase.auth.signUp('alice@example.com', 'secret', displayName: 'Alice');
await paribase.auth.signInWithPassword('alice@example.com', 'secret');
await paribase.auth.signInAnonymously();
await paribase.auth.signInWithCustomToken(tokenFromYourBackend);
await paribase.auth.signInWithCredential('google.com', idToken: googleIdToken);

paribase.auth.userChanges.listen((user) => print(user ?? 'signed out'));
await paribase.auth.signOut();
```

- **Errors:** they are `AuthException`s, whose `code` is the server's (`EMAIL_EXISTS`, `INVALID_LOGIN_CREDENTIALS`, `WEAK_PASSWORD`, …).
- **The account:** `updateProfile`, `updatePassword`, `linkWithPassword` (for an anonymous user), `unlink`, `reload` and `delete`.
- **Email actions:** `sendPasswordResetEmail`, `sendEmailVerification`, `verifyBeforeUpdateEmail`, `sendSignInLinkToEmail`, `signInWithEmailLink`, `checkActionCode`, `confirmPasswordReset` and `applyActionCode`.
- **ID tokens** are refreshed before they expire: `getIdToken()` returns a valid one, and requests to the database send it.
- **Sessions** are kept in memory. To keep them across restarts of the app, pass a `SessionStorage`, as one over Flutter's secure storage, and call `auth.restore()` at start. A session holds a refresh token: store it securely.

## The database

```dart
var alice = paribase.database.ref('users/alice');
await alice.set({'name': 'Alice', 'created': ServerValue.timestamp});
await alice.update({'age': 30, 'address/city': 'Ipoh'});
var name = await alice.child('name').get();
var message = await paribase.database.ref('messages').push({'text': 'Hi'});
await alice.remove();

var top = await paribase.database.ref('scores').orderByChild('score').limitToLast(10).get();
await paribase.database.ref('counters/visits').set(ServerValue.increment(1));
```

**Errors:**

- `PermissionDeniedException`: the rules did not allow the request.
- `PreconditionFailedException`: a conditional write found the value changed.
- `DatabaseException`: any other error.

**Transactions** read the value with its ETag, and write it only if it has not changed since, trying again if it has:

```dart
await paribase.database.ref('counters/likes').runTransaction(
  (current) => (current as int? ?? 0) + 1,
);
```

ETags, and so transactions, work below a top-level key (`counters/likes`, not `counters`).

### Streams

```dart
var subscription = paribase.database.ref('rooms').onValue.listen(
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
paribase.database.transport = StreamTransport.webSocket;
```

## Web apps

The package compiles to JavaScript and to WebAssembly (`dart compile js`, `dart compile wasm`, or a Flutter web build). In a browser:

- **CORS:** add the app's origin to the server's `auth.allowed_origins`, as `PARIBASE__AUTH__ALLOWED_ORIGINS='[http://localhost:8080]'`, unless the app is served from the server's own origin. The browser refuses calls from other origins, to both APIs.
- **HTTPS:** on a page served over HTTPS, connect to an `https://` URL, or the browser blocks the requests, and the WebSocket of the streams, as mixed content.
- **Streams** use the WebSocket transport by default (see [Streams](#streams)).

## Backends

A backend can make requests as an admin, which the database's rules do not limit:

```dart
var admin = Paribase.connect(url, apiKey: apiKey, adminKey: '<an admin key of auth.admin_keys>');
```

Keep admin keys out of client apps.

## Tests

The tests of this package need no server:

```bash
dart test
```

The tests of the client against a server are in `paribase_integration_test`, so that the client does not depend on `paribase_server`.
