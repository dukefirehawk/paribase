# Senangin Server

The Senangin server, built on the [Angel3 framework](https://angel3-framework.web.app), a full-stack Web framework in Dart. It serves a [Firebase Realtime Database–compatible API](#the-database-api) and a [Firebase Auth–compatible API](#the-auth-api) over RethinkDB. It also serves the REST and WebSocket API of a `sample` service, from the template it started from, stored in RethinkDB with [`angel3_rethinkdb`](https://pub.dev/packages/angel3_rethinkdb), which follows the table's changefeed, so WebSocket clients are told of every change to it, whoever made it.

## Installation & Setup

1. Download and install [Dart](https://dart.dev/get-dart).
2. Install RethinkDB 2.4 or later.
3. Update the `rethinkdb` section in the `config/default.yaml` file with the server, the database to use and RethinkDB's `admin` user. The `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD` environment variables, if set, override its `host`, `username` and `password`.

    Any value of `config/` can be overridden by an environment variable named `SENANGIN__` and its keys, with two underscores between them, as `SENANGIN__AUTH__ENABLED=true` for `auth.enabled`, or `SENANGIN__AUTH__API_KEYS='[key1, key2]'`. A value is converted to the type of the one it overrides, and lists and maps are in YAML. Variables whose value is empty are ignored.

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

4. Create the database and its `sample` table. RethinkDB does not create them when they are first written to:

    ```bash
    dart bin/migrate.dart up
    ```

    It only adds what is missing, so run it again after adding a table. It creates the tables of the services, listed in `tables` in `lib/src/services/services.dart`, and those of `database.tables` in `config/`, such as the tables of the [database API](#the-database-api). `database.tables` can be set without changing the code, as `SENANGIN__DATABASE__TABLES='[users, posts]'`:

    ```bash
    SENANGIN__DATABASE__TABLES='[users, posts]' dart bin/migrate.dart up
    ```

### Development

1. Run the following command to start Angel3 server in dev mode to *hot-reloaded* on file changes:

    ```bash
    dart --observe bin/dev.dart
    ```

2. Modify the code and watch the changes applied to the application

### Production

Before deploying, generate the secrets of the Auth API with `dart bin/keys.dart`: its signing key signs the ID tokens the database's rules trust, and its admin key bypasses the rules. Give them with `SENANGIN_AUTH_SIGNING_KEYS` and `SENANGIN_AUTH_ADMIN_KEYS`, or files kept out of the repository (`config/keys/` is ignored), as anyone who has one can sign tokens the server accepts, or read and write everything.

1. Run the following command:

    ```bash
    dart bin/prod.dart
    ```

    Or compile it to a native executable, which needs no Dart SDK to run:

    ```bash
    dart compile exe bin/prod.dart -o server
    ANGEL_ENV=production ./server
    ```

    Run either from the project directory, as the server reads `config/`, `views/` and `web/` from there; to deploy the executable, copy those directories with it. Set `ANGEL_ENV=production` to use the production configuration.

2. Or run it with [Podman](https://podman.io/). The `Containerfile` builds the native executable, and runs it in a minimal image. Build it from the root of the repository, as the server is a package of its pub workspace, whose dependencies pub resolves there:

    ```bash
    # From the root of the repository
    podman build -f packages/senangin_server/Containerfile -t senangin .
    podman run --rm -p 3000:3000 senangin
    ```

    In a container, `localhost` is the container itself, so give the database's host with the `RETHINKDB_HOST` environment variable, or `host` in `config/`. For a database on the host machine, Podman names it `host.containers.internal`:

    ```bash
    podman run --rm -e RETHINKDB_HOST=host.containers.internal senangin /app/bin/migrate up
    podman run --rm -p 3000:3000 -e RETHINKDB_HOST=host.containers.internal senangin
    ```

    The database must accept connections from the container, not only from `localhost` (`rethinkdb --bind all`).

3. Or run it with Podman Compose, together with a RethinkDB database, which creates the tables before starting the server:

    ```bash
    # Build the image, and start the database, the migrations and the server
    podman-compose -f contrib/deployment/compose.yaml up --build -d

    # Stop and remove the containers, keeping the database's data
    podman-compose -f contrib/deployment/compose.yaml down

    # ... and also delete the data
    podman-compose -f contrib/deployment/compose.yaml down -v
    ```

    See [contrib/deployment/README.md](contrib/deployment/README.md).

## Using the API

`RethinkService` serves the `sample` table as a REST API, in `lib/src/services/services.dart`:

```bash
# Add a record
curl -X POST -H 'Content-Type: application/json' \
  -d '{"message": "Hello"}' http://localhost:3000/api/sample

# List them, or find them by a field
curl http://localhost:3000/api/sample
curl 'http://localhost:3000/api/sample?message=Hello'

# Read, change or delete one, by the `id` it was given
curl http://localhost:3000/api/sample/<id>
curl -X PATCH -H 'Content-Type: application/json' \
  -d '{"message": "Hi"}' http://localhost:3000/api/sample/<id>
curl -X DELETE http://localhost:3000/api/sample/<id>
```

If the server could not connect to the database when it started, the API answers `503 Service Unavailable`.

### WebSockets

Clients connected to `ws://localhost:3000/ws` are told of every change to the `sample` table, made through any instance of the server or directly in the database, as JSON events:

```json
{"eventName": "api/sample::created", "data": {"id": "<id>", "message": "Hello"}}
```

The event names are `api/sample::created`, `::modified`, `::updated` and `::removed`. A change made through the API is told with the name of its method (`::modified` for a `PATCH`), and one made outside it, as directly in the database, as `::created`, `::updated` or `::removed`, as the changefeed does not tell a modify from an update. Each change is told once. Try it in a browser's console:

```javascript
const ws = new WebSocket('ws://localhost:3000/ws');
ws.onmessage = (m) => console.log(JSON.parse(m.data));
```

Clients can call the service over the socket too, by sending `api/sample::index`, `::read`, `::create`, `::modify`, `::update` or `::remove`:

```javascript
ws.send(JSON.stringify({eventName: 'api/sample::create', data: {message: 'Hi'}}));
ws.send(JSON.stringify({eventName: 'api/sample::index'}));
```

Dart clients can use the `browser` or `io` client of [`angel3_websocket`](https://pub.dev/packages/angel3_websocket), which reconnect by themselves. `lib/src/config/plugins/websocket.dart` serves the WebSockets; every service mounted with `app.use` is served over them too.

On the server, listen to the service's events, which fire for the same changes:

```dart
app.findHookedService('api/sample')!.afterCreated.listen((event) {
  print('New record: ${event.result}');
});
```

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

In production, turn `auto_create_tables` off and list the tables in `tables` instead: several server processes writing to a new table at once can create duplicate tables.

Web apps of other origins can call the API from a browser when their origin is in `auth.allowed_origins`, which the Auth API answers too (see [CORS](../../docs/api-spec.md#12-browsers-cors)).

## The Auth API

The server can also serve a [Firebase Auth-compatible API](../../docs/auth-spec.md): sign-up and sign-in with an email and password, anonymous users, and custom tokens of your own backend, with ID and refresh tokens. Firebase Auth SDKs connect to it with their emulator hook:

```javascript
connectAuthEmulator(auth, 'https://auth.example.com', { disableWarnings: true });
```

To turn it on:

1. Generate a signing key, an API key and an admin key, and set them in `config/<environment>.yaml` as the command prints:

    ```bash
    dart bin/keys.dart
    ```

2. Create its tables:

    ```bash
    dart bin/migrate.dart up
    ```

3. For custom tokens, add `custom_token` to `auth.sign_in_methods` and a key to `auth.custom_token_keys`. `dart bin/token.dart --uid alice` then mints a token to try.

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

## Testing clients

`package:senangin_server/testing.dart` starts a server for the tests of a client, with the Auth and database APIs over RethinkDB on a local port:

```dart
import 'package:senangin_server/testing.dart';

var server = await SenanginTestServer.start(database: 'my_tests', fresh: true);
// server.baseUrl, server.apiKey and server.adminKey, for the client.
await server.setRules('{"rules": {".read": true, ".write": "auth != null"}}');
var token = server.customToken('alice'); // for signInWithCustomToken
await server.reset(); // between tests: deletes the data and users
await server.close(dropDatabase: true);
```

`SenanginTestServer.isAvailable()` tells whether RethinkDB can be reached (on `RETHINKDB_HOST`, or `localhost`), to skip tests without it. The server makes its keys when it starts, and hashes passwords with cheap parameters and without rate limits, so it is for tests only.

## Resources

Visit the [Developer Guide](https://angel3-docs.dukefirehawk.com/guides) for dozens of guides and resources, including video tutorials, to get up and running as quickly as possible with Angel3.

Examples and complete projects can be found on the [website](https://angel3-framework.web.app/#/examples).

You can also view the [API Documentation](https://pub.dev/documentation/angel3_framework/latest/) and the [`angel3_rethinkdb` documentation](https://pub.dev/packages/angel3_rethinkdb).
