# PariBase Server

[![PariBase](../../assets/branding/paribase_logo.png)](https://github.com/dukefirehawk/paribase)

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/paribase?include_prereleases)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dukefirehawk/paribase)](https://github.com/dukefirehawk/paribase/blob/master/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

The PariBase server, built on the [Angel3 framework](https://angel3-framework.web.app), a full-stack Web framework in Dart. It serves a [Firebase Realtime Database–compatible API](#the-database-api) and a [Firebase Auth–compatible API](#the-auth-api) over RethinkDB.

## Installation & Setup

1. Download and install [Dart](https://dart.dev/get-dart).
2. Install RethinkDB 2.4 or later.
3. Update the `rethinkdb` section in the `config/default.yaml` file with the server, the database to use and RethinkDB's `admin` user. The `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD` environment variables, if set, override its `host`, `username` and `password`.

    Any value of `config/` can be overridden by an environment variable named `PARIBASE__` and its keys, with two underscores between them, as `PARIBASE__AUTH__ENABLED=true` for `auth.enabled`, or `PARIBASE__AUTH__API_KEYS='[key1, key2]'`. A value is converted to the type of the one it overrides, and lists and maps are in YAML. Variables whose value is empty are ignored.

   ```yaml
   rethinkdb:
     host: localhost
     port: 28015
     database_name: appdb
     username: admin
     password: ""
     timeout_in_seconds: 30
   ```

   A new RethinkDB server's `admin` user has no password. Set one before exposing the server, as with `rethinkdb --initial-password <password>` on its first start.

4. Create the database and its tables. RethinkDB does not create them when they are first written to:

    ```bash
    dart bin/migrate.dart up
    ```

    It only adds what is missing, so run it again after adding a table. It creates the tables of the services, listed in `tables` in `lib/src/services/services.dart`, and those of `database.tables` in `config/`, such as the tables of the [database API](#the-database-api). `database.tables` can be set without changing the code, as `PARIBASE__DATABASE__TABLES='[users, posts]'`:

    ```bash
    PARIBASE__DATABASE__TABLES='[users, posts]' dart bin/migrate.dart up
    ```

### Development

1. Start the server in development mode, which *hot-reloads* the code when a file changes:

    ```bash
    dart --observe bin/dev.dart
    ```

2. Change the code, and the running server picks up the changes.

### Production

Before deploying, generate the secrets of the Auth API with `dart bin/keys.dart`: its signing key signs the ID tokens the database's rules trust, and its admin key bypasses the rules. Give them with `PARIBASE_AUTH_SIGNING_KEYS` and `PARIBASE_AUTH_ADMIN_KEYS`, or files kept out of the repository (`config/keys/` is ignored), as anyone who has one can sign tokens the server accepts, or read and write everything.

1. Run the following command:

    ```bash
    dart bin/prod.dart
    ```

    Or compile it to a native executable, which needs no Dart SDK to run:

    ```bash
    dart compile exe bin/prod.dart -o server
    ./server
    ```

    Run either from the project directory, as the server reads `config/`, `views/` and `web/` from there; to deploy the executable, copy those directories with it. Both use the production configuration, `config/production.yaml`, unless `ANGEL_ENV` names another.

2. Or run the published image, [`ghcr.io/dukefirehawk/paribase`](https://github.com/dukefirehawk/paribase/pkgs/container/paribase), tagged `main`, each release's version (as `1.0.0`), and `sha-<commit>`:

    ```bash
    podman pull ghcr.io/dukefirehawk/paribase:main
    ```

    It is the image that the `Containerfile` builds, so the commands below run it too, with `ghcr.io/dukefirehawk/paribase:main` in place of `paribase`.

3. Or build the image yourself and run it with [Podman](https://podman.io/). The `Containerfile` builds the native executable, and runs it in a minimal image. Build it from the root of the repository, as the server is a package of its pub workspace, whose dependencies pub resolves there:

    ```bash
    # From the root of the repository
    podman build -f packages/paribase_server/Containerfile -t paribase .
    podman run --rm -p 3000:3000 paribase
    ```

    In a container, `localhost` is the container itself, so give the database's host with the `RETHINKDB_HOST` environment variable, or `host` in `config/`. For a database on the host machine, Podman names it `host.containers.internal`:

    ```bash
    podman run --rm -e RETHINKDB_HOST=host.containers.internal paribase /app/bin/migrate up
    podman run --rm -p 3000:3000 -e RETHINKDB_HOST=host.containers.internal paribase
    ```

    The database must accept connections from the container, not only from `localhost` (`rethinkdb --bind all`).

4. Or run it with Podman Compose, together with a RethinkDB database, which creates the tables before starting the server:

    ```bash
    # Set the database's password, once: every command below needs it
    grep -qs '^PARIBASE__RETHINKDB__PASSWORD=' contrib/deployment/.env ||
      (umask 077; echo "PARIBASE__RETHINKDB__PASSWORD=$(openssl rand -hex 24)" >> contrib/deployment/.env)

    # Build the image, and start the database, the migrations and the server
    podman-compose -f contrib/deployment/compose.yaml up --build -d

    # Stop and remove the containers, keeping the database's data
    podman-compose -f contrib/deployment/compose.yaml down

    # ... and also delete the data
    podman-compose -f contrib/deployment/compose.yaml down -v
    ```

    See [contrib/deployment/README.md](contrib/deployment/README.md).

## Adding services

The server has no services of its own: it serves the [database API](#the-database-api) and the [Auth API](#the-auth-api). To add a REST API of your own, mount an Angel3 service in `lib/src/services/services.dart`, as a [`RethinkService`](https://pub.dev/packages/angel3_rethinkdb) over a table, and add its table to `tables` there. Services are served at their path, and over the WebSockets of `ws://localhost:3000/ws` (`lib/src/config/plugins/websocket.dart`).

Neither the rules nor the ID tokens of the database API apply to services: check requests in the service's own hooks, or anyone who can reach the server can use them.

## The database API

The server also serves the [Firebase Realtime Database REST API](../../docs/api-spec.md) at every path ending in `.json`: each child of the root is a table, and each child of a table a document.

```bash
curl -X PUT -d '{"name": "Alice"}' http://localhost:3000/users/alice.json
curl -X POST -d '{"text": "Hi"}' http://localhost:3000/messages.json
curl -X PATCH -d '{"users/alice/age": 30}' http://localhost:3000/.json
curl 'http://localhost:3000/users.json?print=pretty'
curl 'http://localhost:3000/users.json?orderBy="age"&startAt=18&limitToFirst=10'
curl -X PUT -d '{".sv": {"increment": 1}}' http://localhost:3000/counters/visits.json

# Follow the changes to a table, as server-sent events
curl -N -H 'Accept: text/event-stream' http://localhost:3000/users.json
curl -X DELETE http://localhost:3000/users/alice.json
```

Clients can also follow changes over a WebSocket at `/.streams`, where one connection carries many subscriptions and takes a refreshed ID token without reconnecting (see [Streams over a WebSocket](../../docs/api-spec.md#72-streams-over-a-websocket)).

Requests are checked against the [rules](../../docs/api-spec.md#82-rules), with the ID tokens of the Auth API below, sent as `?auth=<ID token>` or `Authorization: Bearer <ID token>`. In development, `default_rules: public` lets everyone read and write until rules are set. Elsewhere, only signed-in users can, until rules are set.

Set the rules with an admin key (`auth.admin_keys`):

```bash
curl -X PUT -H "Authorization: Bearer $ADMIN_KEY" \
  -d '{"rules": {"users": {"$uid": {".read": "auth.uid == $uid", ".write": "auth.uid == $uid"}}}}' \
  http://localhost:3000/.settings/rules.json
```

Rules can also check the data: `.validate` rules check what a write makes, and `.write` rules can read the value there now (`data`) and after the write (`newData`). These checks are atomic with the write:

```json
{"rules": {"posts": {"$id": {
  ".read": true,
  ".write": "auth != null && (!data.exists() || data.child('author').val() == auth.uid)",
  ".validate": "newData.hasChildren(['author', 'text']) && newData.child('author').val() == auth.uid",
  "text": {".validate": "newData.isString() && newData.val().length <= 500"}
}}}}
```

The `database` section of `config/` configures the API:

| Key | Default | |
| --- | --- | --- |
| `enabled` | `true` | Serves the API |
| `default_rules` | `authenticated`, and `public` in `development.yaml` | The rules until some are set |
| `auto_create_tables` | `true` | Creates a table on the first write under it |
| `tables` | `[]` | The tables for `bin/migrate.dart up` to create |
| `max_body_bytes` | `16777216` (16 MiB) | The largest request body, in bytes |

In production, turn `auto_create_tables` off and list the tables in `tables` instead: several server processes writing to a new table at once can create duplicate tables.

Web apps of other origins can call the API from a browser when their origin is in `auth.allowed_origins`, which the Auth API answers too (see [CORS](../../docs/api-spec.md#12-browsers-cors)).

## The Auth API

The server can also serve a [Firebase Auth-compatible API](../../docs/auth-spec.md): sign-up and sign-in with an email and password, anonymous users, and custom tokens of your own backend, with ID and refresh tokens. Firebase Auth SDKs connect to it with their emulator hook:

```javascript
connectAuthEmulator(auth, 'https://auth.example.com', { disableWarnings: true });
```

To turn it on:

1. Generate a signing key, an API key and an admin key, and set them in `config/<environment>.yaml` as the command prints, with `auth.enabled: true`. The Auth API is off until then:

    ```bash
    dart bin/keys.dart
    ```

2. Create its tables:

    ```bash
    dart bin/migrate.dart up
    ```

3. For custom tokens, add `custom_token` to `auth.sign_in_methods` and a key to `auth.custom_token_keys`. `dart bin/token.dart --uid alice` then mints a token to try. It reads the development configuration unless `ANGEL_ENV` names another: for a production server, run it with `ANGEL_ENV=production`.

4. For password resets, email verification and sign-in by email link, set `auth.email`: an SMTP server, or `transport: log` in development, which writes the emails, with their links, to the log. Add `email_link` to `auth.sign_in_methods` for email links. The links lead to `/auth/action`, a page the server serves, unless `auth.email.action_url` names your app's own.

5. For sign-in with Google, GitHub or any OpenID Connect provider, add them to `auth.providers`. Apps sign in with the provider's credential, as `signInWithCredential(auth, GoogleAuthProvider.credential(idToken))`; the server can also run the redirect for clients without the provider's SDK (`createAuthUri`).

Your backend manages users with the admin key, sent as `Authorization: Bearer <admin key>`:

```bash
# Set custom claims, which rules read as auth.token.role
curl -X POST -H "Authorization: Bearer $ADMIN_KEY" \
  -d '{"localId": "<uid>", "customAttributes": "{\"role\": \"editor\"}"}' \
  http://localhost:3000/identitytoolkit.googleapis.com/v1/accounts:update

# List users, and make a password reset link without sending it
curl -H "Authorization: Bearer $ADMIN_KEY" \
  'http://localhost:3000/identitytoolkit.googleapis.com/v1/accounts:batchGet?maxResults=100'
curl -X POST -H "Authorization: Bearer $ADMIN_KEY" \
  -d '{"requestType": "PASSWORD_RESET", "email": "alice@example.com", "returnOobLink": true}' \
  http://localhost:3000/identitytoolkit.googleapis.com/v1/accounts:sendOobCode
```

The keys in `config/keys/` are kept out of the repository. Serve the API over HTTPS: in production, it refuses requests that did not come over HTTPS.

## Clients

[`paribase`](../paribase/README.md) is the Dart client of both APIs, for the Dart VM, Flutter and the web. [`example/paribase_example.dart`](../paribase/example/paribase_example.dart) runs through it against a server: its header lists the settings the server needs. Firebase Auth SDKs can also sign in to the Auth API, as above.

## Testing clients

`package:paribase_server/testing.dart` starts a server for the tests of a client, with the Auth and database APIs over RethinkDB on a local port:

```dart
import 'package:paribase_server/testing.dart';

var server = await ParibaseTestServer.start(database: 'my_tests', fresh: true);
// server.baseUrl, server.apiKey and server.adminKey, for the client.
await server.setRules('{"rules": {".read": true, ".write": "auth != null"}}');
var token = server.customToken('alice'); // for signInWithCustomToken
await server.reset(); // between tests: deletes the data and users
await server.close(dropDatabase: true);
```

`ParibaseTestServer.isAvailable()` tells whether RethinkDB can be reached (on `RETHINKDB_HOST`, or `localhost`), to skip tests without it. The server makes its keys when it starts, and hashes passwords with cheap parameters and without rate limits, so it is for tests only.

## Resources

Visit the [Developer Guide](https://angel3-docs.dukefirehawk.com/guides) for dozens of guides and resources, including video tutorials, to get up and running as quickly as possible with Angel3.

Examples and complete projects can be found on the [website](https://angel3-framework.web.app/#/examples).

You can also view the [API Documentation](https://pub.dev/documentation/angel3_framework/latest/) and the [`angel3_rethinkdb` documentation](https://pub.dev/packages/angel3_rethinkdb).
