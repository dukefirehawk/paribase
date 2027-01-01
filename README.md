# PariBase

[![PariBase](assets/branding/paribase_logo.png)](https://github.com/dukefirehawk/paribase)

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/paribase?include_prereleases)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dukefirehawk/paribase)](https://github.com/dukefirehawk/paribase/blob/master/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

Self-hosted, real-time storage powered by RethinkDB with a Firebase-compatible REST API.

PariBase serves two Firebase APIs from your own server, built with the [Angel3](https://github.com/dart-backend/angel) framework in Dart:

- **A Realtime Database–compatible JSON database:** `GET`, `PUT`, `POST`, `PATCH` and `DELETE` on any path ending in `.json`, with queries, ETags, server values, live changes as server-sent events or over a WebSocket, and Firebase-style security rules.
- **An Auth-compatible sign-in API:** email and password, anonymous, email links, custom tokens, and Google, GitHub and OpenID Connect sign-in. Its ID tokens are what the database's rules check. Firebase Auth SDKs connect through their emulator hook.

Because RethinkDB's changefeeds drive the live updates, a change is seen by every client, whichever server process or tool made it.

## Documentation

| Document | What it covers |
| --- | --- |
| [Firebase-compatible APIs](docs/list-api.md) | Which Firebase calls PariBase supports, and which it does not |
| [Database API specification](docs/api-spec.md) | The database API in full, including rules and streaming |
| [Auth API specification](docs/auth-spec.md) | The Auth API in full, including tokens, email actions and identity providers |
| [Running with Podman](packages/paribase_server/contrib/deployment/README.md) | Deploying the server and RethinkDB in containers, and configuring them with environment variables |
| [Server](packages/paribase_server/README.md) | Running the server with Dart, its configuration, and examples of each API |
| [Dart client](packages/paribase/README.md) | The `paribase` client, for the Dart VM, Flutter and the web |

## Packages

This repository is a [Dart pub workspace](https://dart.dev/tools/pub/workspaces):

| Package | |
| --- | --- |
| [`paribase_server`](packages/paribase_server) | The server |
| [`paribase`](packages/paribase) | The Dart client of both APIs, published on [pub.dev](https://pub.dev/packages/paribase) |
| [`paribase_integration_test`](packages/paribase_integration_test) | Tests of the client against a running server |

## Quick start

With [Podman](https://podman.io/) and [`podman-compose`](https://github.com/containers/podman-compose), from `packages/paribase_server`:

```bash
# The database's password, which every podman-compose command needs
grep -qs '^PARIBASE__RETHINKDB__PASSWORD=' contrib/deployment/.env ||
  (umask 077; echo "PARIBASE__RETHINKDB__PASSWORD=$(openssl rand -hex 24)" >> contrib/deployment/.env)

PARIBASE__DATABASE__TABLES='[users]' PARIBASE__DATABASE__DEFAULT_RULES=public \
  podman-compose -f contrib/deployment/compose.yaml up --build -d
```

This starts RethinkDB, creates the database and its `users` table, and serves PariBase at <http://localhost:3000>. `PARIBASE__DATABASE__DEFAULT_RULES=public` is for trying it out: anyone who can reach the server can read and write. Before exposing it, leave that out, so that only signed-in users can, and [turn on the Auth API](docs/setup.md). The [deployment guide](packages/paribase_server/contrib/deployment/README.md) lists every setting.

Try the database:

```bash
curl -X PUT -d '{"name":"Alice"}' http://localhost:3000/users/alice.json
curl http://localhost:3000/users/alice.json

# Follow its changes
curl -N -H 'Accept: text/event-stream' http://localhost:3000/users.json
```

To run the server with Dart instead, against your own RethinkDB, see the [server's README](packages/paribase_server/README.md#installation--setup).

## Development

Requires Dart 3.14 or later. From the root of the repository:

```bash
dart pub get              # Resolves every package of the workspace
dart run melos analyze    # dart analyze in every package
dart run melos test       # dart test in every package
```

Tests that need RethinkDB use the one on `RETHINKDB_HOST` (default `localhost`, port 28015), and are skipped when it cannot be reached.
