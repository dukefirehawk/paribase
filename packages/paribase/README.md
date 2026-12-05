# PariBase

[![PariBase](../../assets/branding/paribase_logo.png)](https://github.com/dukefirehawk/paribase)

[![Pub Version (including pre-releases)](https://img.shields.io/pub/v/paribase?include_prereleases)](https://pub.dev/packages/paribase)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dukefirehawk/paribase)](https://github.com/dukefirehawk/paribase/blob/master/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

A Dart client of a [PariBase](../../README.md) server: its Firebase Auth–compatible sign-in ([`docs/auth-spec.md`](../../docs/auth-spec.md)) and its Firebase Realtime Database–compatible JSON database ([`docs/api-spec.md`](../../docs/api-spec.md)). It is built on [`angel3_client`](https://pub.dev/packages/angel3_client), and works on the Dart VM, in Flutter and on the web.

See [Firebase-compatible APIs](../../docs/list-api.md) for what the server supports.

## Installing

The package is published on [pub.dev](https://pub.dev/packages/paribase). Add it to your app:

```bash
dart pub add paribase
```

or, in `pubspec.yaml`:

```yaml
dependencies:
  paribase: ^1.0.3
```

Its [API reference](https://pub.dev/documentation/paribase/latest/) documents every class and method.

## The server

The server is published as a container image, [`ghcr.io/dukefirehawk/paribase`](https://github.com/dukefirehawk/paribase/pkgs/container/paribase), tagged `main`, each release's version, and `sha-<commit>`:

```bash
podman pull ghcr.io/dukefirehawk/paribase:main
```

The client needs a server with both APIs turned on (see [Running with Podman](../paribase_server/contrib/deployment/README.md) for the environment variables):

- **The Auth API:** `auth.enabled`, a signing key, and an API key of `auth.api_keys` to pass to `Paribase.connect`. `dart bin/keys.dart`, in `paribase_server`, generates them.
- **Sign-in methods:** those the app uses, in `auth.sign_in_methods`: `password`, `anonymous`, `email_link` or `custom_token`. Identity providers are configured in `auth.providers` instead.
- **The database API:** `database.enabled`, and rules that let signed-in users in: `default_rules: authenticated`, or rules of your own.

### Running a server with Podman Compose

This runs the published image with RethinkDB, with both APIs on, for trying the client on your own machine. In an empty folder:

1. Generate the Auth API's keys with the image. It writes a signing key to `keys/`, and prints its path, an API key and an admin key:

    ```bash
    mkdir keys
    podman run --rm --umask 0077 -v ./keys:/app/config/keys:z \
      ghcr.io/dukefirehawk/paribase:main /app/bin/keys
    ```

2. Put them in a `.env` file, which `podman-compose` reads. Keep it, and `keys/`, out of version control:

    ```bash
    DB_PASSWORD=<a password for RethinkDB's admin user>
    API_KEY=<the API key it printed>
    ADMIN_KEY=<the admin key it printed>
    SIGNING_KEY=config/keys/<the file it wrote>.json
    ```

3. Save this as `compose.yaml`:

    ```yaml
    name: paribase

    # The settings of both the migrations and the server.
    x-config: &config
      PARIBASE__RETHINKDB__HOST: rethinkdb
      PARIBASE__RETHINKDB__PASSWORD: ${DB_PASSWORD}
      PARIBASE__DATABASE__ENABLED: "true"
      PARIBASE__DATABASE__DEFAULT_RULES: authenticated
      PARIBASE__DATABASE__AUTO_CREATE_TABLES: "false"
      PARIBASE__DATABASE__TABLES: "[users]"   # The app's tables
      PARIBASE__AUTH__ENABLED: "true"
      PARIBASE__AUTH__ISSUER: http://localhost:3000
      PARIBASE__AUTH__API_KEYS: '["${API_KEY}"]'
      PARIBASE__AUTH__SIGN_IN_METHODS: "[password, anonymous]"
      # Plain HTTP on localhost: remove behind an HTTPS proxy.
      PARIBASE__AUTH__REQUIRE_HTTPS: "false"

    services:
      rethinkdb:
        image: docker.io/library/rethinkdb:2.4
        command: [rethinkdb, --bind, all, --initial-password, "${DB_PASSWORD}"]
        volumes:
          - rethinkdb-data:/data
        ports:
          - "127.0.0.1:8080:8080"   # The web UI; remove in production
        healthcheck:
          test: ["CMD", "curl", "-fs", "-o", "/dev/null", "http://localhost:8080/"]
          interval: 5s
          retries: 12

      # Creates the database and its tables, then exits.
      migrate:
        image: ghcr.io/dukefirehawk/paribase:main
        command: ["/app/bin/migrate", "up"]
        environment: *config
        depends_on:
          rethinkdb:
            condition: service_healthy

      server:
        image: ghcr.io/dukefirehawk/paribase:main
        environment:
          <<: *config
          PARIBASE_AUTH_SIGNING_KEYS: ${SIGNING_KEY}
          PARIBASE_AUTH_ADMIN_KEYS: ${ADMIN_KEY}
        volumes:
          - ./keys:/app/config/keys:ro,z
        ports:
          - "127.0.0.1:3000:3000"
        depends_on:
          migrate:
            condition: service_completed_successfully

    volumes:
      rethinkdb-data:
    ```

4. Start it, and connect the client to `http://localhost:3000` with the API key of `.env`:

    ```bash
    podman-compose up -d            # podman-compose logs -f server, to follow it
    podman-compose down             # Stops it, keeping the data
    podman-compose down -v          # ... and deletes the data
    ```

**RethinkDB's web UI** is at <http://localhost:8080>. It shows the tables and their documents, runs queries in its *Data Explorer*, and shows the server's load. The client's data is in the `appdb` database: a table per top-level key, as `users`, with a document `{id, value}` per child. The `_auth_*` tables hold the users of the Auth API, and `_rules` the database's rules.

- **No sign-in:** the web UI asks for no password, and anyone who can open it can read, change and delete everything. It is published on `127.0.0.1` only, so only your machine can open it. Never publish it on other interfaces, and remove its `ports` in production.
- **On a remote server:** keep the port on `127.0.0.1` there, and reach it through an SSH tunnel from your own machine, so that only those who can sign in to the server over SSH can open it:

    ```bash
    ssh -N -L 8080:localhost:8080 <user>@<server>
    ```

    Then open <http://localhost:8080> on your machine; stop the tunnel with Ctrl+C. Nothing more is exposed on the server than SSH itself.
- **Another port:** if a web app's development server already uses port 8080, publish the UI on another, as `"127.0.0.1:8081:8080"`, and open <http://localhost:8081>.
- **Writes there bypass the server:** the rules and validation do not check them. Streams still see them, as they follow RethinkDB's changefeeds.

To add a table, add it to `PARIBASE__DATABASE__TABLES` and run `podman-compose up -d` again. In production, serve the server over HTTPS, behind a reverse proxy that sets `X-Forwarded-Proto`, set `PARIBASE__AUTH__ISSUER` to its public URL, and remove `PARIBASE__AUTH__REQUIRE_HTTPS`. [Running with Podman](../paribase_server/contrib/deployment/README.md) lists every setting.

## Connecting

```dart
import 'package:paribase/paribase.dart';

var paribase = Paribase.connect(
  'https://paribase.example.com',
  apiKey: '<an API key of auth.api_keys>',
);
```

Pass an `Angel` client of `angel3_client` to `Paribase(...)` to use another one. Call `paribase.close()` when done: it ends the database streams and `auth.userChanges`, and closes the HTTP client. The client cannot be used afterwards.

## Example

[`example/paribase_example.dart`](example/paribase_example.dart) runs through the client against a server: anonymous sign-in, `set`, `update`, `push`, a query, a transaction and an `onValue` stream. It needs the Auth API with anonymous sign-in and an API key, and the database API, as its header lists. With the server of [`contrib/deployment`](../paribase_server/contrib/deployment/README.md) running with those settings:

```bash
dart run example/paribase_example.dart
```

`PARIBASE_URL` (default `http://localhost:3000`) and `PARIBASE_API_KEY` (default `example-key`) give another server and API key.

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
