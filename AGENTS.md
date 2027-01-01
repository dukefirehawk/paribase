# AI Context for PariBase

## Project Overview

**PariBase** is a self-hosted, real-time storage server powered by RethinkDB. It has two Firebase-compatible APIs, built on the [Angel3](https://github.com/dukefirehawk/angel) framework:

- a Realtime Database–compatible JSON database API;
- an Auth-compatible sign-in API, whose ID tokens the database's rules check.

## Repository Structure

This repository is a **monorepo** organised as a [Dart pub workspace](https://dart.dev/tools/pub/workspaces) and managed with [Melos](https://pub.dev/packages/melos).

- **Workspace**: the root `pubspec.yaml` lists every package under `workspace:`, and each package declares `resolution: workspace`.
  - **Resolving:** a single `dart pub get` at the root resolves all packages together into one `pubspec.lock`.
  - **New packages** must be added to `workspace:`.
  - **Melos** is configured under the `melos:` key of the same file; there is no `melos.yaml`.
- **Specifications** (`docs/`): the reference for both APIs. Keep them in step with the implementation, and say there where PariBase differs from Firebase.
  - `api-spec.md` specifies the database API. All its phases (1–7) are implemented.
  - `auth-spec.md` specifies the Auth API. All its phases (A–E) are implemented.
- **Packages** (`packages/`): `paribase` is published on [pub.dev](https://pub.dev/packages/paribase). `paribase_server` and `paribase_integration_test` are not (`publish_to: none`).

### `paribase_server`

The Angel3 server.

- **Entry points** (`bin/`):
  - `dev.dart` (hot reload) and `prod.dart`;
  - `migrate.dart up`: creates the database and its tables, those of the services, `_rules`, and the `_auth_*` tables with their indexes;
  - `keys.dart`: generates an Auth signing key into `config/keys/` (git-ignored), and prints an API key and an admin key;
  - `token.dart`: mints a custom token, for development.
- **Configuration** (`config/`): `default.yaml`, `development.yaml`, `production.yaml`, selected by `ANGEL_ENV`, of the process or `config/.env` (`environmentName` in `lib/src/config/config.dart`, which every program of `bin/` uses). Unset, it is `development` in `bin/dev.dart` and `bin/token.dart`, and `production` in the others.
- `lib/paribase_server.dart` configures, in order: configuration and plugins, the starter services, **auth**, **database**, then the routes and static files. Auth and database must come before the static files, which would otherwise answer their paths.
- **`lib/src/database/`**: the database API, at every path ending in `.json`.
  - **Requests** (`handler.dart`): `DatabaseApi` handles them, streams included.
  - **Storage** (`store.dart`): `RethinkStore` maps the JSON tree onto RethinkDB. A table per top-level key, and a document `{id, value}` per child.
  - **Writes of a document** go through `_updateDocument`'s loop:
    1. read the document;
    2. transform it in Dart;
    3. write it with a conditional `replace` (`row.eq(old)`);
    4. if another write changed it in between, start again.

    `if-match`, increments and the rules' document checks are all done in step 2, which is what makes them atomic.
  - **Streams** (`watch.dart`): `RethinkWatch` follows the changefeeds of a stream, and `rethinkdb.table_config` for tables that come and go.
  - **Streams over a WebSocket** (`socket.dart`): `StreamSockets` serves `/.streams`. It does the handshake itself to keep the socket, and puts outgoing messages through an outbox. When `dart:io`'s backpressure has held more than 1 MB there, the client is cut off.
  - **Rules** (`rules.dart`): the parser and evaluator. `.read`, `.write` and `.validate`, with `data`, `newData`, `root`, methods and operators.
  - **Regular expressions** (`regex.dart`): a matcher for the rules' `.matches()`, as a non-backtracking automaton.
  - **Security** (`security.dart`): `DatabaseSecurity` authenticates requests (ID tokens and admin keys), checks them against the rules, and follows `_rules` and `_auth_users` by changefeeds.
  - **Values** (`values.dart`, `query.dart`, `paths.dart`, `push_ids.dart`): values, queries, keys and push IDs, as Firebase has them.
- **`lib/src/auth/`**: the Auth API, under `/identitytoolkit.googleapis.com/v1/` and `/securetoken.googleapis.com/v1/token`, with `/.well-known/jwks.json` and the action page `/auth/action`.
  - **Requests** (`handler.dart`): `AuthApi`, with its parts `actions.dart` (email actions), `admin.dart` (admin endpoints) and `idp.dart` (identity providers).
  - **Storage** (`store.dart`): `AuthStore` keeps users in the `_auth_*` tables. Unique emails and identities come from tables keyed by them, as RethinkDB has no unique secondary indexes.
  - **Tokens** (`tokens.dart`): ID tokens are RS256, signed by `angel3_oidc_server`'s `OpenIdSigningKey`; custom tokens are verified there too.
  - **Passwords** (`passwords.dart`): Argon2id, hashed in another isolate.
  - **Other files:** `email.dart` (SMTP or log), `providers.dart` (OpenID Connect and GitHub) and `config.dart`.
- **`lib/testing.dart`**: `ParibaseTestServer`, a server of both APIs on a local port for the tests of clients, with keys made for it, cheap password hashing and no rate limits.
- **Services:** `lib/src/services/services.dart` mounts the application's own Angel3 services, served at their path and over `/ws`. There are none: the `sample` service of the template was removed, as services are not covered by the rules or authentication.
- **Views:** `views/` holds the Jael templates, including `auth/email.jael` and `auth/action.jael`.
- **Container image:** `Containerfile` builds from the workspace's root (`podman build -f packages/paribase_server/Containerfile .`), as pub resolves the server's dependencies there. It copies the pubspec of every package of the workspace, so add new packages to it. `.containerignore` is at the root. `contrib/deployment/compose.yaml` runs the image with RethinkDB.

### `paribase`

The Dart client of both APIs, built on `angel3_client`.

- **API:** `Paribase` gives `auth` (`ParibaseAuth`) and `database` (`ParibaseDatabase`, `DatabaseReference`, `Query`).
- **Streams** use server-sent events, or one shared WebSocket (`socket.dart`, the default in browsers), as `database.transport` says.
- **Tests:** `test/` holds unit tests, which need no server. The client does not depend on `paribase_server`: its tests against a server are in `paribase_integration_test`.

### `paribase_integration_test`

The tests of the `paribase` client against a server, in a package of their own so that the client does not depend on `paribase_server`. It has no `lib/`.

- **Server:** `test/client_test.dart` starts one in the test process with `ParibaseTestServer`, of `paribase_server`'s public `lib/testing.dart`. It does not import `paribase_server`'s `src/`.
- **Faults:** `HttpProbe`, an HTTP client the tests give `Paribase`, counts token refreshes and makes requests fail as the network or a failing server does.

## Technology Stack & Requirements

- **Language**: Dart, SDK `>=3.14.0 <4.0.0`
- **Framework**: Angel3 `^10.0.0` (`angel3_framework`, `angel3_rethinkdb`, `angel3_websocket`, `angel3_jael`, `angel3_oidc_server`, `angel3_client`)
- **Database**: RethinkDB 2.4+, through `belatuk_rethinkdb`
- **Other packages**: `hashlib` (Argon2id), `jose_plus` (JWT verification), `crypto`, `mailer` (SMTP), `http`
- **Monorepo Management**: Dart pub workspace + `melos` (`^8.11.1`)
- **Shared dependencies**: the workspace resolves one version of each dependency for every package, so bump a shared dependency in all the packages that use it at once.

## Development Workflow

- **Setup**: Run `dart pub get` at the repository root.
- **Melos scripts**: `melos run analyze` runs `dart analyze` in every package. `melos run test` runs `dart test` in every package that has a `test/` directory. Use `melos exec -- <command>` for anything else.
- **Running the server**: from `packages/paribase_server`, run `dart bin/migrate.dart up`, then `dart --observe bin/dev.dart`.
  - **Working directory:** the server reads `config/`, `views/` and `web/` relative to the current directory.
  - **Environment variables:**
    - `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD` override the `rethinkdb` section.
    - `PARIBASE_AUTH_SIGNING_KEYS`, `PARIBASE_AUTH_ADMIN_KEYS`, `PARIBASE_AUTH_SMTP_PASSWORD` and `PARIBASE_AUTH_<PROVIDER>_CLIENT_SECRET` hold the Auth API's secrets.
    - `PARIBASE__<key>__<key>…` override any value of `config/`, with two underscores between the keys (`PARIBASE__AUTH__ENABLED=true` for `auth.enabled`), through `angel3_configuration`'s `envPrefix`. Values are converted to the type of the one they override. Every entry point passes `configurationEnvPrefix` (`lib/src/config/config.dart`) to the loader.
  - **The database API** is on only in `development.yaml` (`database.enabled`), where `default_rules: public` lets requests without tokens through until rules are set.
  - **The Auth API** is off by default (`auth.enabled`): `bin/keys.dart` prints what to configure.
- **Configuration sections**:
  - `rethinkdb`;
  - `database` (`enabled`, `default_rules`, `auto_create_tables`, `max_body_bytes`);
  - `auth`: API keys, signing keys, issuer, sign-in methods, custom-token keys, admin keys, rate limits, `email` and `providers`.

  The database API verifies ID tokens with `auth.signing_keys`, and admin keys with `auth.admin_keys`, whether or not the Auth API's routes are enabled.

### Tests

- **Where to run them:** run `dart test` from the package's directory.
- **Without anything running**, the unit tests and the in-memory API tests run:
  - `MemoryStore`, in `test/database/memory_store.dart`;
  - `DatabaseSecurity.allowAll()`, for the tests of the database API outside security.
- **With RethinkDB** on `RETHINKDB_HOST` (default `localhost`, port 28015), the RethinkDB groups run too. Each creates and drops its own database, and they are skipped when RethinkDB is not reachable. Start it with `podman run --rm -p 28015:28015 docker.io/library/rethinkdb:2.4`.
- **Streams** are tested against a real HTTP server on a local port (`test/database/stream_helpers.dart`), as `angel3_test`'s client reads a response only once it is complete.
- **Firebase JS SDK tests:** `test/auth/sdk_test.dart` runs the SDK against the Auth API:
  - **scripts:** `test/sdk/auth.mjs`, `auth_email.mjs` and `auth_idp.mjs`;
  - **the SDK** is pinned to `firebase` 13.5.1 in `test/sdk/package.json`;
  - **skipped** unless Node is installed and `npm install` was run in `test/sdk`.
- **SMTP:** `test/auth/smtp_test.dart` sends an email through a local Mailpit server (`podman run --rm -p 1025:1025 -p 8025:8025 docker.io/axllent/mailpit:v1.27`), and is skipped without one.
- **Streams over a WebSocket** are tested over real connections (`test/database/socket_test.dart`). A client that reads too slowly is made by pausing the subscription of a `dart:io` WebSocket: its socket stops reading.
- **Identity providers** are tested against `test/auth/fake_provider.dart`, an OpenID Connect provider and a GitHub served on a local port.

### Pitfalls

These cost time once; keep to them.

- **`belatuk_rethinkdb` drops `null` arguments.** `r.branch(test, null, x)` and `row.eq(null)` fail with a `RqlCompileError`. Write `r.expr(null)`, or compare with `r.branch(row, …)`.
- **Concurrent `tableCreate`s of one name make several tables.** `RethinkStore` makes one process's writes share one creation, through `_creating`. Several processes can still race, so production creates tables with `migrate`.
- **`rethinkdb.table_config`'s changefeed lags.** Its initial results can miss a table just created, and it can tell of the drop of an earlier table of the same name after a new one exists. `RethinkWatch` lists tables with `tableList()`, tells them apart by id, and waits for a new table to be ready (`table.wait()`).
- **`dart:io` does not tell a streamed response that its client disconnected**: writes keep succeeding. Streams write to `HttpResponse.detachSocket()`, whose stream ends when the client closes.
- **`future.whenComplete(() => map.remove(key))`** waits for the removed future, if it is the one completing, and so never completes. Give the callback a block body.
- **Jael:**
  - `<extend src=…>` is relative to the template's directory (`views/auth/` extends `../layout.jael`);
  - valueless attributes such as `required` are dropped, as Jael leaves out attributes whose value is `null` or `false` (write `required=true`, which renders the attribute bare, or an expression, as `disabled=locked`);
  - a template that fails to parse is reported as "does not exists".
- **Rules are evaluated synchronously.** `root` reads documents by throwing `_NeedsRoot`: `RuleSet._resolve` reads the document, and evaluates again.
- **The Firebase SDKs:** what they send is the reference, so test changes to the Auth API with the SDK tests. Two examples of what they do:
  - they link with `signUp`, and with `signInWithIdp` with an `idToken`;
  - they expect tokens from `signInWithEmailLink`, without sending `returnSecureToken`.

### Writing

- **READMEs**: code samples in a README must compile against the current API, and dependency snippets use the current version.
- **Commits**: commit messages use [Conventional Commits](https://www.conventionalcommits.org/) (`type(scope): description`, `!` for breaking changes).
- **Changelog**: every user-facing change gets an entry in the affected package's `CHANGELOG.md`, written as plain-English statements about the package (not commit messages).
  - **Sections:** group a release's entries under `### Breaking changes in X.Y.Z` (each entry prefixed `**Breaking:**`), `### New in X.Y.Z` and `### Fixes in X.Y.Z`, in that order, omitting empty sections.
  - **Labels:** prefix each entry with a bold area label, as `* **Database:** …` or `* **Auth:** …`.
- **Secrets**: never commit signing keys (`config/keys/`), admin keys, client secrets or SMTP passwords. Give them by environment variables or files kept out of the repository.
