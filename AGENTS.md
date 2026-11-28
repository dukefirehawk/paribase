# AI Context for Senangin

## Project Overview

**Senangin** is a self-hosted, real-time storage server powered by RethinkDB, with a Firebase-compatible REST API. It is built on the [Angel3](https://github.com/dukefirehawk/angel) framework.

## Repository Structure

This repository is a **monorepo** organised as a [Dart pub workspace](https://dart.dev/tools/pub/workspaces) and managed with [Melos](https://pub.dev/packages/melos).

- **Packages**: Located in the `packages/` directory. None are published (`publish_to: none`).
  - `senangin_server`: The Angel3 server. It serves RethinkDB tables as REST services through `angel3_rethinkdb`, and tells WebSocket clients (`/ws`) of every change through the tables' changefeeds. Entry points are in `bin/` (`dev.dart` with hot reload, `prod.dart`, and `migrate.dart`, which creates the database and the tables listed in `lib/src/services/services.dart`). Configuration is in `config/` (`default.yaml`, `development.yaml`, `production.yaml`), selected by `ANGEL_ENV`. Container files are `Containerfile` and `contrib/deployment/`. `lib/src/database/` serves the Firebase Realtime Database REST API of `docs/api-spec.md` at paths ending in `.json` (`DatabaseApi` handles the requests, `RethinkStore` maps the JSON tree onto tables and documents, `DatabaseSecurity` authenticates requests and checks them against the rules of `rules.dart`). Tests of the other parts of the API use `DatabaseSecurity.allowAll()`.
  - `senangin_client`: The Dart client of the server's Auth and database APIs, built on `angel3_client`: `Senangin` gives `auth` (`SenanginAuth`) and `database` (`SenanginDatabase`, `DatabaseReference`). Its tests start a server in the test process, so `senangin_server` is one of its dev dependencies.
- **API specification**: `docs/api-spec.md` specifies the Firebase Realtime Database–compatible REST API the server is being built to serve. Keep it in step with the implementation. `docs/auth-spec.md` specifies the Firebase Auth–compatible API (Identity Toolkit and Secure Token) that issues the ID tokens the database API's rules check; its phase A is implemented in `lib/src/auth/` (`AuthApi` handles the requests, `AuthStore` keeps the users in `_auth_*` tables).
- **Workspace**: The root `pubspec.yaml` lists every package under `workspace:`, and each package declares `resolution: workspace`, so a single `dart pub get` at the root resolves all packages together into one `pubspec.lock`. New packages must be added to `workspace:` in the root `pubspec.yaml`. Melos is configured under the `melos:` key of the same file; there is no `melos.yaml`.

## Technology Stack & Requirements

- **Language**: Dart, SDK `>=3.13.0 <4.0.0`
- **Framework**: Angel3 `^10.0.0` (`angel3_framework`, `angel3_rethinkdb`, `angel3_websocket`, `angel3_auth`, `angel3_jael`, ...)
- **Database**: RethinkDB 2.4+, through `belatuk_rethinkdb`
- **Monorepo Management**: Dart pub workspace + `melos` (`^8.9.0`)
- The workspace resolves one version of each dependency for every package, so bump a shared dependency in all the packages that use it at once.

## Development Workflow

- **Setup**: Run `dart pub get` at the repository root.
- **Melos scripts**: `melos run analyze` runs `dart analyze` in every package; `melos run test` runs `dart test` in every package that has a `test/` directory. Use `melos exec -- <command>` for anything else.
- **Running tests**: Run `dart test` from the package's directory. The `senangin_server` tests do not need a running database; they check that the services answer `503 Service Unavailable` without one. `test/database/api_test.dart` runs the database API's tests against an in-memory store, and again against RethinkDB on `RETHINKDB_HOST` (default `localhost`) port 28015, in a `senangin_test` database it creates and drops; without a reachable RethinkDB, those are skipped. Start one with `podman run --rm -p 28015:28015 docker.io/library/rethinkdb:2.4`. `test/database/stream_test.dart` tests streams against a real HTTP server on a local port, as `angel3_test`'s client reads a response only once it is complete. `test/auth/sdk_test.dart` runs the Firebase JS SDK (`test/sdk/auth.mjs`, pinned in `test/sdk/package.json`) against the Auth API; it is skipped unless Node is installed and `npm install` was run in `test/sdk`. `test/auth/smtp_test.dart` sends an email through a local Mailpit server (`podman run --rm -p 1025:1025 -p 8025:8025 docker.io/axllent/mailpit:v1.27`), and is skipped without one.
- **Running the server**: From `packages/senangin_server`, run `dart bin/migrate.dart up`, then `dart --observe bin/dev.dart`. The server reads `config/`, `views/` and `web/` relative to the current directory. `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD` override the `rethinkdb` section of the configuration.
- **Secrets**: `jwt_secret` in `config/` signs the app's tokens. Do not commit real secrets.
- **READMEs**: Code samples in a README must compile against the current API, and dependency snippets use the current version.
- **Commits**: Commit messages use [Conventional Commits](https://www.conventionalcommits.org/) (`type(scope): description`, `!` for breaking changes).
- **Changelog**: Every user-facing change gets an entry in the affected package's `CHANGELOG.md`, written as plain-English statements about the package (not commit messages). Group a release's entries under `### Breaking changes in X.Y.Z` (each entry prefixed `**Breaking:**`), `### New in X.Y.Z` and `### Fixes in X.Y.Z`, in that order, omitting empty sections. Prefix each fix with a bold area label, e.g. `* **Services:** An invalid id is a 400`. Commit messages use [Conventional Commits](https://www.conventionalcommits.org/) (`type(scope): description`, `!` for breaking changes).
