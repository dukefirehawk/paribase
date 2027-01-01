# PariBase REST API Specification

Status: **Draft**. Phases 1 to 7 of the [implementation phases](#12-implementation-phases) are implemented in `paribase_server` (`lib/src/database/`). Rules that use what later phases add are refused with a `400` until those phases are implemented.

PariBase serves the [Firebase Realtime Database REST API](https://firebase.google.com/docs/reference/rest/database) on top of RethinkDB. A client written against that API should work against PariBase once its base URL is changed. Where PariBase cannot behave like Firebase, this document says so under **Differences from Firebase**.

## 1. Overview

- The database is one JSON tree. Every path in the tree is a URL: the path followed by `.json`.
- Base URL: `http://<host>:<port>`, e.g. `http://localhost:3000/users/alice.json`.
- Requests and responses are JSON (`Content-Type: application/json; charset=utf-8`).
- Errors are `{"error": "<message>"}` (see [Errors](#9-errors)).

### 1.1 Routing

The server handles every request whose path ends in `.json` as a database request, before the static files in `web/` are served. A static file whose name ends in `.json` cannot be served.

The existing `/api/<table>` services and `/ws` remain available.

### 1.2 Browsers (CORS)

Pages of other origins can call the API from a browser when their origin is one of `auth.allowed_origins` in `config/`, the origins that the [Auth API](auth-spec.md#12-requests) answers too:

- **Responses** to a request with an allowed `Origin`, including errors and [streams](#7-streaming), have `Access-Control-Allow-Origin: <origin>` and `Access-Control-Expose-Headers: ETag`, so that pages can read the [ETags](#5-conditional-requests).
- **Preflights** (`OPTIONS` of a path ending in `.json`) are answered `204`. For an allowed origin, they allow `GET`, `PUT`, `POST`, `PATCH`, `DELETE` and `OPTIONS`, and the headers the preflight asks for, such as `Authorization` and `if-match`, for an hour (`Access-Control-Max-Age: 3600`).
- **Other origins** get no CORS headers, so browsers refuse them. Every response to a request with an `Origin` has `Vary: Origin`.
- **Credentials** are not allowed: tokens are sent in the `Authorization` header or the `auth` parameter, not in cookies.

WebSockets are not subject to CORS, so `/.streams` ([7.2](#72-streams-over-a-websocket)) does not check the origin.

## 2. Data model

### 2.1 Paths

A path is made of `/`-separated keys, e.g. `/users/alice/name`. PariBase maps it onto RethinkDB as follows:

| Path depth | Example | RethinkDB |
|---|---|---|
| 0 (root) | `/.json` | The database: every table |
| 1 | `/users.json` | Table `users` |
| 2 | `/users/alice.json` | Document `alice` of table `users` |
| 3+ | `/users/alice/address/city.json` | A field nested in the document's `value` |

Key rules:

- A key is 1 to 768 bytes of UTF-8. It must not contain `.`, `$`, `#`, `[`, `]`, `/` or the ASCII control characters 0–31 and 127, as in Firebase.
- **Table keys** (depth 1) must match `[A-Za-z0-9_]{1,64}` and must not start with `_`, as they become RethinkDB table names. Keys starting with `_` are reserved for PariBase's own tables (e.g. `_rules`).
- **Document keys** (depth 2) must be at most 127 bytes, the RethinkDB primary key limit.
- A path has at most 20 keys, and so has written data with the keys of its path, the deepest that can be written to RethinkDB. Anything deeper is a `400`. Firebase allows 32.
- A path or key that breaks these rules is a `400`.
- URL-encoded keys are decoded before they are checked.

### 2.2 Document storage

Each child of a table is stored as one RethinkDB document:

```json
{"id": "alice", "value": {"name": "Alice", "address": {"city": "Ipoh"}}}
```

- `id` is the document key and `value` is the JSON value at `/<table>/<id>`, which can be any JSON value, including a string or a number.
- Storing the value under `value` keeps user data apart from `id`, so a child named `id` does not collide with the primary key.
- Responses never include the `id` and `value` wrapping.
- Documents without a `value` field, such as those that an Angel3 service writes to the same table, are not part of the tree.

### 2.3 Values

PariBase normalises written values the way Firebase does:

- `null` deletes. Writing `null` at a path deletes it, and `null` children of a written object are dropped.
- Empty objects are removed. An object that ends up with no children is deleted, recursively up to the document. A table that ends up empty is kept but reads as `null`.
- Arrays are stored as objects whose keys are the indices (`["a","b"]` is stored as `{"0":"a","1":"b"}`). When read, an object whose keys are all non-negative integers, and in which more than half of the indices from 0 to the largest key are present, is returned as an array, with `null` for the missing indices.
- Numbers are stored as JSON numbers (doubles). Integers up to 2^53 round-trip exactly.

### 2.4 Tables

- **Automatic creation:** a table is created on the first write under it when `database.auto_create_tables` is `true` in `config/`. The database is created first if it is missing. The setting is `true` in `development.yaml`, and `false` otherwise.
- **Concurrent writes to a new table:** RethinkDB lets concurrent `tableCreate`s of one name make several tables of that name. Within one server process, the writes that find a table missing wait for a single creation. Several processes can still race, so in production, create the tables beforehand and keep automatic creation off: `dart bin/migrate.dart up` creates those of `database.tables` in `config/`, as `[users, posts]`, which `PARIBASE__DATABASE__TABLES` overrides.
- **Missing tables:** when the table (or the database) does not exist and creation is off, a write is a `404` and a read returns `null`.

## 3. Methods

### 3.1 `GET`: read

Returns the value at the path, or `null` if there is none.

```bash
curl 'http://localhost:3000/users/alice.json'
# {"name":"Alice","address":{"city":"Ipoh"}}
```

At the root, the result is an object with one key per table.

### 3.2 `PUT`: write

Replaces the value at the path with the body, and returns the body as it was stored (after [2.3](#23-values)).

```bash
curl -X PUT -d '{"name":"Alice"}' 'http://localhost:3000/users/alice.json'
```

| Depth | RethinkDB operation |
|---|---|
| 0 | Not supported: `405` |
| 1 | Delete every document in the table, then insert one per child of the body |
| 2 | `replace` the document (or `delete` it if the body is `null`) |
| 3+ | `update` the document, setting the nested field. Missing parent objects are created. |

### 3.3 `POST`: push

Adds the body as a new child of the path, under a generated push ID, and returns the ID:

```bash
curl -X POST -d '{"text":"Hi"}' 'http://localhost:3000/messages.json'
# {"name":"-O1x8Zk3c9QhVbJ2mTqL"}
```

Push IDs are 20 characters long, built like Firebase's:

1. **First 8 characters:** the current time in milliseconds, encoded in the alphabet `-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz`, most significant character first. IDs therefore sort by creation time.
2. **Last 12 characters:** random characters from the same alphabet. When two IDs are generated in the same millisecond, the random part of the earlier ID is incremented instead, so the IDs stay ordered.

How `POST` maps onto RethinkDB depends on the path depth:

- **Root:** not supported (`405`), as the new child would be a table.
- **Table:** a POST inserts a document.
- **Deeper paths:** a POST sets a nested field.

### 3.4 `PATCH`: update children

Each key of the body names a child of the path, and the whole value at that child is replaced by its value, as with a `PUT` at that child. A key can be a multi-segment path (`"alice/name"`), which updates only that nested child. Children that the body does not name are kept. The response is the body.

```bash
curl -X PATCH -d '{"alice/name":"Alicia","bob":{"name":"Bob"}}' \
  'http://localhost:3000/users.json'
```

The updates are grouped into one RethinkDB query per document. At the root, each key's first segment is a table. A key must not be the ancestor of another key of the body (`400`).

The response is the body, with its [server values](#6-server-values) replaced by the values they wrote.

### 3.5 `DELETE`: remove

Deletes the value at the path, and returns `null`.

| Depth | RethinkDB operation |
|---|---|
| 0 | Not supported: `405` |
| 1 | Delete every document in the table. The table itself is kept. |
| 2 | Delete the document |
| 3+ | Remove the nested field (`without`), then remove any objects left empty |

### 3.6 Method override

Clients that can only send `POST` can send `X-HTTP-Method-Override: PUT`, `PATCH` or `DELETE`, or the `x-http-method-override` query parameter.

## 4. Query parameters

### 4.1 Common

| Parameter | Methods | Effect |
|---|---|---|
| `auth` / `access_token` | All | Token for [authentication](#8-authentication-and-rules) |
| `print=pretty` | All | Indent the response |
| `print=silent` | Writes | Respond `204 No Content`, without a body |
| `shallow=true` | `GET` | Replace each child that is an object with `true`. Cannot be combined with [query](#42-filtering) parameters. |
| `format=export` | `GET` | Accepted. As PariBase has no priorities, the result is the same as without it. |
| `download=<name>` | `GET` | Send `Content-Disposition: attachment; filename=<name>` |
| `callback=<fn>` | `GET` | JSONP: respond `<fn>(<json>);` with `Content-Type: application/javascript` |
| `timeout=<n>ms\|s\|min` | `GET` | Accepted and ignored in v1 |
| `writeSizeLimit=…` | Writes | Accepted and ignored in v1 |

Values are JSON-encoded where Firebase requires it: `orderBy`, `startAt`, `startAfter`, `endAt`, `endBefore` and `equalTo` take JSON, so string values are quoted (`orderBy="name"`).

### 4.2 Filtering

Filtering applies to the children of the value at the path of a `GET`, at any depth: the tables at the root, the documents of a table, or the children of a field. On a value that is not an object, the result is `null`. Query parameters on other methods are a `400`.

| Parameter | Effect |
|---|---|
| `orderBy` | `"$key"`, `"$value"` or `"<child path>"`, e.g. `"address/city"`. Required by every other parameter in this table. |
| `startAt`, `startAfter` | Lower bound, inclusive or exclusive |
| `endAt`, `endBefore` | Upper bound, inclusive or exclusive |
| `equalTo` | Equivalent to the same `startAt` and `endAt` |
| `limitToFirst`, `limitToLast` | Keep the first or last *n* children. The two cannot be combined. |

- Results are returned as a JSON object. As in Firebase, the order of its keys is not significant: clients sort the results themselves.
- Values are compared in Firebase's order:
  1. children without the field (`null`)
  2. `false`
  3. `true`
  4. numbers, ascending
  5. strings, by their UTF-16 code units
  6. objects, which are all equal
- Ties are broken by key.
- Keys, for `orderBy="$key"` and ties, are ordered as in Firebase: keys that are 32-bit integers first, by their value, then the other keys, as strings.
- With `orderBy="$key"`, the bounds must be strings. With the other orders, they must be a string, a number, a boolean or `null`.
- Other invalid combinations are a `400`:
  - another parameter without `orderBy`;
  - `startAt` with `startAfter`, or `endAt` with `endBefore`;
  - `equalTo` with any bound;
  - `limitToFirst` with `limitToLast`;
  - `orderBy="$priority"`.
- **Evaluation:** the server reads the whole value at the path, then orders, filters and limits its children itself. This gets Firebase's mixed-type order right, which RethinkDB's own order (`array < bool < null < number < object < string`) does not. As a result, a query on a large table reads the whole table. Pushing filters down to RethinkDB, with secondary indexes, is left for later. Unlike Firebase, PariBase does not require an `.indexOn` rule.

## 5. Conditional requests

- **Requesting an ETag:** a `GET`, `PUT` or `DELETE` with the `X-Firebase-ETag: true` header gets an `ETag` response header.
  - On a `GET`, it holds the ETag of the whole value at the path, even with `shallow` or query parameters.
  - On a `PUT` or a `DELETE`, it holds the ETag of the value written.
- **ETag format:** the base64-encoded SHA-1 of the value's canonical JSON:
  - keys in the order of [4.2](#42-filtering);
  - no whitespace;
  - numbers without a fraction written as integers, so `1.0` and `1` have the same ETag.

  A missing value's ETag is `null_etag`, so `if-match: null_etag` writes only if there is no value yet.
- **Conditional writes:** a `PUT` or `DELETE` with an `if-match: <etag>` header succeeds only if the value's ETag still matches, and its response has the new ETag. Otherwise the response is `412 Precondition Failed`, with the current value as the body and its ETag in the `ETag` header.
  - A quoted ETag (`"<etag>"`) is accepted too.
  - `if-match` on other methods, at the root or on a table is a `400`.

The server checks and writes atomically, in the per-document update that every write of a document goes through:

1. Read the document.
2. Compute the new document in the server. This is where the ETag is checked and increments are added.
3. Write it with `replace(row => r.branch(row.eq(<read document>), <new document>, r.error(...)))`.
4. If another write changed the document in between, the `replace` fails, and the server starts again from step 1.

## 6. Server values

An object of the form `{".sv": …}` anywhere in a written value is replaced on the server:

| Value | Replaced by |
|---|---|
| `{".sv": "timestamp"}` | The server's time in milliseconds since the epoch. Every timestamp of a request has the same time. |
| `{".sv": {"increment": n}}` | The current number at that path plus *n*. If there is no current number, *n*. |

- **Validation:** any other object with a `.sv` key is a `400`, including one with other keys beside `.sv`.
- **Atomicity:** an increment in a document, or below one, is added in the per-document update of [5](#5-conditional-requests), so concurrent increments of one document are all counted. In a write of a whole table (a `PUT` of a table, or a `PATCH` of the root naming one), increments are added to the table as it is read before the write, which is not atomic.
- **Responses:** a `PUT` or `PATCH` returns the values written, with the server values replaced.

## 7. Streaming

A `GET` with `Accept: text/event-stream` opens a [server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html) stream of the changes at the path:

```
event: put
data: {"path":"/","data":{"alice":{"name":"Alice"}}}

event: put
data: {"path":"/bob","data":{"name":"Bob"}}

event: keep-alive
data: null
```

The response is `200` with `Content-Type: text/event-stream` and `Cache-Control: no-cache`, and stays open until the client closes it. A client is disconnected when more than 1 MB of events waits to be sent to it and it took nothing for 10 seconds, or when more than 32 MB waits. A large event is sent in parts, each of which counts as taken.

| Event | Data | Sent |
|---|---|---|
| `put` | `{"path": <path relative to the URL>, "data": <value>}` | First with the whole value at `/`, then for each change; the value `null` means deleted |
| `patch` | `{"path": …, "data": {<child>: <value>, …}}` | Not sent by v1: every change is a `put` |
| `keep-alive` | `null` | Every 30 seconds without other events |
| `cancel` | `null` | When the [rules](#8-authentication-and-rules) stop allowing the read; the stream then closes |
| `auth_revoked` | `"<reason>"` | With [tokens](#81-tokens), when the token expires, or is revoked, or its user is disabled or deleted; the stream then closes, and the client reconnects with a new token |

- **Errors before the stream starts** (an invalid path, query parameters or `shallow` on a stream, the database not being available) are ordinary JSON error responses.
- **Errors after the stream started:** the server closes the stream, and the client reconnects.
- **Query parameters** on streams are a `400` in v1. Following a filtered window, in which children enter and leave as the data changes, is left for later.

### 7.1 Changefeeds

Each stream follows RethinkDB changefeeds, so it reports every change, including changes made by other instances of the server or directly in the database:

| Depth | Changefeed | Events after the first |
|---|---|---|
| 0 | One `table.changes()` per table of the database | `put` at `/<table>/<id>` |
| 1 | `table.changes()` | `put` at `/<id>` with `new_val.value` (`null` when deleted) |
| 2 | `table.get(id).changes()` | `put` at `/` |
| 3+ | `table.get(id).changes()` | `put` at `/` with the nested value, sent only when it changed |

**The first event.** Every feed is opened with `{include_initial: true, include_states: true}`. RethinkDB then sends the current documents, a `{"state": "ready"}` marker, and the changes after them, with no change lost or repeated between the two. The server collects the documents up to the marker into the first `put`. When a stream follows several feeds (at the root), the first `put` is sent once every feed is ready. A change that arrives before then is folded into it.

**Tables that come and go.** Each stream also follows `rethinkdb.table_config`, filtered to the database (and to the table, below the root). This tells it when a table is created and when one is dropped:

- When a table is created, its feed is opened, and its first documents are sent as a `put`: at `/<table>` for the root, and at `/` below it.
- When a table is dropped, its feed ends, and a `put` of `null` is sent at its path: `/<table>` for the root, `/` below it.
- A stream on a table, or on a path in one, that does not exist yet starts with `null`, and follows the table once it is created.

Following `rethinkdb.table_config` needs read access to the `rethinkdb` system database, which the `admin` user has.

Two details of `rethinkdb.table_config` shape how the server uses it:

- **Its results lag.** The feed's initial results can miss a table created just before, and it can tell of the drop of a table after a new table of the same name was created. So:
  - The stream opens the feed (without `include_initial`), waits for its `ready` state, and only then lists the tables with `tableList()`. No table created in between is missed.
  - Tables are told apart by their id (`table.info()`), and the drop of a table whose id is not the one followed is ignored.
  - When the followed table is dropped, the stream checks for a table of that name created since.
- **New tables are not ready at once.** A table just created cannot be followed until it is ready, so the stream waits for it (`table.wait()`) before opening its feed.

**Values.** Events carry values as [responses](#23-values) do: documents without a `value` field are left out, and arrays are sent as arrays. A whole-table `DELETE` is sent as one `put` of `null` per document, not as one event for the table.

**Clean-up.** When the client disconnects, its feeds are closed. `dart:io` does not tell a response that its client disconnected, so the server takes the connection's socket (`HttpResponse.detachSocket`) after the headers, and writes the events to it. The response has no length and no chunks, and `Connection: close`: the body is everything until the connection closes. The socket ends as soon as the client closes it.

**One feed per stream.** Each stream has its own feeds, so its first `put` and the changes after it are consistent. One feed per table per server process, shared by every stream on that table, would cost the database less with many listeners. But a stream joining a running feed would have to read its snapshot separately, and could not tell which of the feed's changes the snapshot already holds: replaying them could briefly send an older value. Sharing feeds is left for later, if the number of streams needs it, together with keeping the table in memory to take the snapshots from.

### 7.2 Streams over a WebSocket

Phase 7. A client can follow many paths over one WebSocket, instead of one HTTP response per stream as in 7 and [7.1](#71-changefeeds).

**Why.** Browsers keep at most about six HTTP/1.1 connections to a site, and each stream of 7 holds one open, so a page with a few streams blocks its own requests. One socket carries any number of subscriptions. It also takes a refreshed token without reconnecting, and works in browsers, whose HTTP clients buffer responses.

The protocol is PariBase's own. It is not Firebase's, whose WebSocket protocol is not documented, and the Firebase SDKs cannot use it.

#### The connection

- **The endpoint:** `GET /.streams`, upgraded to a WebSocket (RFC 6455), over `ws://` or, in production, `wss://`.
  - No key of the database can start with `.`, so the path does not collide with the database's paths.
  - It does not collide with the `/ws` of the Angel3 services either.
- **The protocol version:** the client asks for the subprotocol `paribase.v1` (`Sec-WebSocket-Protocol`). A request without it is a `400`, before the upgrade.
- **Messages:** every message is a text frame of one JSON object, with a `type`. A binary frame, a message that is not such an object, or one of an unknown `type`, closes the connection with `1002` (protocol error).
- **Size:** a client's message is at most 64 KB (`1009` otherwise). A frame larger than 1 MB is refused as it is read, with `1002`, so that no message is kept whole in memory before it is refused. The server's messages are as large as the values they send.
- **Without the database:** when the server is not connected to the database, the upgrade is answered with a `503`.

#### Authentication

A browser's WebSocket cannot send an `Authorization` header, so tokens are sent as messages. A token in the URL would be logged. A connection starts anonymous.

```json
{"type": "auth", "token": "<ID token or admin key>"}
{"type": "auth", "token": null}
```

- **Checking:** the token is checked as in [8.1](#81-tokens), and the server answers with `{"type": "auth", "ok": true}`, or with `{"type": "auth", "ok": false, "message": "Invalid token."}` (or `Expired token.`), leaving the connection as it was.
- **Changing:** `auth` can be sent at any time, as when the client refreshed its ID token. `null` makes the connection anonymous again.
- **Every subscription follows:** the subscriptions are checked again with the new requester. Those it may not read get `cancel`, and the others go on, without a new first event.

**When the token stops working.** When the connection's token expires or is revoked, or its user is disabled or deleted, the server sends:

```json
{"type": "auth_revoked", "message": "The credential has expired."}
```

The connection's subscriptions are then **paused**: no event is sent until the client sends a new `auth`.
- **Resuming:** with a new `auth`, each subscription is checked again with the new requester. If it may still read, it resumes with a `put` of the whole value at `/` (the changes made while it was paused are not sent one by one). Otherwise, it gets `cancel`.
- **Timeout:** without a new `auth` within 60 seconds, the server closes the connection with `1008` (policy violation).
- **Admin keys** do not expire, so connections of admins are never paused.

There is no cookie or other credential the browser sends by itself, so another site that opens a socket to the server is an anonymous client like any other. The origin of the upgrade is therefore not checked.

#### Subscriptions

```json
{"type": "subscribe", "id": "s1", "path": "/rooms/lobby"}
{"type": "unsubscribe", "id": "s1"}
```

- **`id`:** the client's name for the subscription: a string of at most 64 characters, unique among the connection's subscriptions. A taken `id` is an `error`.
- **`path`:** a path of the database, as the path of a `.json` request without `.json`. Keys are checked as in [2.1](#21-paths). Query parameters are not supported, as on the streams of 7.
- **Checks:** the read is checked as a stream's is ([8.2](#82-rules), [8.4](#84-regular-expressions-data-in-reads-and-root)). A subscription the rules do not allow is answered `{"type": "cancel", "id": "s1"}` at once.
- **Limits:** a connection has at most 100 subscriptions, and a `subscribe` beyond that is an `error`. One path can have several subscriptions, which are followed separately.
- **`unsubscribe`** stops a subscription. Events of it that were on their way may still come before the server stops it, and the client ignores them. An unknown `id` is ignored.

Each subscription is followed as a stream of [7.1](#71-changefeeds) is, by its own changefeeds, and its events are those of 7, tagged with its `id`:

```json
{"type": "put", "id": "s1", "path": "/", "data": {"title": "Lobby"}}
{"type": "put", "id": "s1", "path": "/messages/m1", "data": {"text": "Hi"}}
{"type": "cancel", "id": "s1"}
```

- **The first event** of a subscription is a `put` of the whole value at `/`.
- **Order:** the events of a subscription are in order, but the events of different subscriptions are not ordered between them.
- **`cancel`** ends a subscription: the rules do not allow it, or stopped allowing it. Its `id` can then be used again.
- **Events the client does not use:** `patch` events are not sent, as in 7.

**Errors** of a message are sent as `{"type": "error", "id": "s1", "status": 400, "message": "…"}`, with the `id` of the subscription they are of, if any. They do not close the connection. The `status` is that of the same request over HTTP: `400`, `401` or `503`. After a `503` the subscription is over, but the client can subscribe again after a while. An `auth` that cannot be checked, as the rules cannot be read, closes the connection with `1011` instead: the token is not at fault, and the client connects again.

#### Keeping the connection

- **Pings:** the server sends a WebSocket ping every 30 seconds, which browsers answer by themselves, and closes the connection if no pong comes within 30 seconds after.
- **Application-level pings:** a client can also send `{"type": "ping"}`, answered by `{"type": "pong"}`, to check the connection from its side.
- **Slow clients:** when more than 1 MB of messages waits to be sent to the client and it took nothing for 10 seconds (longer while a large message is sent: a second for each 128 KB), or when more than 32 MB waits, the server closes the connection with `4000` (too slow), rather than keep its events in memory without bound.
- **When the server stops:** it closes connections with `1001` (going away).
- **When the connection closes,** whoever closes it, every subscription and its changefeeds are stopped.

**Reconnecting** is the client's work: after a lost connection, it opens a new one, sends its `auth`, and subscribes again. Each subscription starts again with a `put` of the whole value.

#### The client

In phase 7, the `paribase` client follows its `onValue` and `onEvent` streams over one shared socket in browsers, where streams of 7 do not work. On the Dart VM and in Flutter it can do so too, with `database.transport = StreamTransport.webSocket`; the default there stays the streams of 7.
- **The socket:** it is opened with the first stream, and closed a while after the last one ends.
- **Tokens:** a refreshed ID token is sent with `auth`, without reconnecting.
- **After a lost connection,** the client reconnects with backoff, sends its token, and subscribes again with the same `id`s.

## 8. Authentication and rules

Phase 4 is built after phase A of the [Auth API](auth-spec.md#12-implementation-phases), which issues the tokens it checks.

### 8.1 Tokens

The database API checks the ID tokens of PariBase's [Firebase Auth–compatible API](auth-spec.md#31-id-tokens).

- **Where the token comes from:** the `auth` query parameter, as in Firebase, or the `Authorization: Bearer <ID token>` header, which keeps tokens out of access logs.
  - `access_token` is accepted as another name for `auth`.
  - A request that has both a parameter and a header is a `400`.
  - An `Authorization` header of another scheme is a `401`.
- **Verification:** a token is valid when every one of these holds:
  - it is signed with RS256 by one of the keys of `auth.signing_keys`, named by its `kid`;
  - its `iss` is `auth.issuer` and its `aud` is `auth.project_id`;
  - it has not expired (`exp`);
  - it was not issued before its user's tokens were last revoked (`validSince` and `revocations`, see the Auth API's specification, 3.3), so that revoked tokens stop working at once.

  Verification uses the `auth` section of `config/` and the `_auth_users` table, whether or not the Auth API's routes are enabled. Without signing keys, every token is refused. A token whose user does not exist, or is disabled, is refused too.
- **Caching:** the users' `validSince` and `revocations` are kept in memory by each server process, which follows `_auth_users`' changefeed. A revocation therefore reaches every process. When a process lost the changefeed, as while the database restarts, it reads users from the table, and checks the users of its open streams again once the changefeed is back. A stream whose check fails, as the database does, is closed (a WebSocket with `1011`), for the client to connect again.
- **No token:** `auth` is `null`.
- **An invalid, expired or revoked token** is a `401` with `{"error": "Invalid token."}`, or `{"error": "Expired token."}` for one that has expired. The request is not served as anonymous.
- **Admin requests:** `Authorization: Bearer <admin key>`, with one of `auth.admin_keys`, makes the request an admin request. The rules do not apply to admin requests, as in Firebase's Admin SDK. Only admin requests can read and write the rules.

In the rules, `auth` has the shape of the Firebase Realtime Database's:

```json
{
  "uid": "<sub>",
  "provider": "<firebase.sign_in_provider: password, anonymous, custom, …>",
  "token": {"email": "…", "email_verified": true, "name": "…", "role": "editor", …}
}
```

`auth.token` holds every claim of the ID token, including the custom claims (see the Auth API's [3.1](auth-spec.md#31-id-tokens)).

### 8.2 Rules

Rules are read from and written to `/.settings/rules.json`, by admin requests only:

- **`GET`** returns the rules, as they were written.
- **`PUT`** of new rules responds `{"status": "ok"}`. The rules are checked first, and rules that cannot be parsed, or that use what is not supported, are a `400` naming what is wrong. Nothing is saved then, so a mistake cannot lock everyone out.
- **Format:** the rules are JSON. Firebase's comments (`//`) are not supported.

**Storage.** The rules are stored in the `_rules` table (created by `dart bin/migrate.dart up`, or by the first `PUT`).
- **Every process follows them:** each server process keeps them in memory and follows the table's changefeed, so a change reaches every process at once.
- **Invalid stored rules:** rules written to the table directly, which fail to parse, allow nothing until they are replaced.

PariBase supports a subset of Firebase's rules language, so that rules written for Firebase within that subset work unchanged:

```json
{
  "rules": {
    ".read": false,
    ".write": false,
    "users": {
      "$uid": {
        ".read": "auth != null",
        ".write": "auth != null && auth.uid == $uid && auth.token.email_verified == true"
      }
    },
    "posts": {
      ".read": true,
      ".write": "auth.token.role == 'editor'"
    }
  }
}
```

- **Values:** `.read` and `.write` take `true`, `false`, or an expression.
- **Expressions** combine comparisons with `&&`, `||`, `!` and parentheses:
  - A comparison compares two **operands** with `==` or `!=` (or `===` and `!==`, as in Firebase).
  - An operand is `auth`, `auth.uid`, `auth.provider`, `auth.token.<claim>`, a string in single or double quotes, `true`, `false`, `null`, a number, or a `$<variable>`. A claim can be nested (`auth.token.firebase.sign_in_provider`).
  - An operand alone, such as `auth.token.admin`, is true when it is `true`.
  - A claim that the token does not have is `null`, and `auth.<anything>` is `null` when `auth` is `null`.
- **Variables:** a `$<name>` key matches any key and binds it to the variable. A level has at most one variable, and a named key at the same level takes precedence over it. A variable can only be used below the key that binds it.
- **Inheritance:** as in Firebase, a rule that allows access at a path allows it for everything below.
- **Rules are not filters**, as in Firebase. A read of a path needs a rule that allows it at that path or above: rules that allow each child do not allow a read of the parent. So `GET /users.json` is denied even if every user can read `/users/<own uid>`. This holds for queries and `shallow`, which are checked at their path.
- **Writes:**
  - a `POST` is checked at the path of its new child;
  - a `PATCH` is checked at each path it writes, and writes nothing unless every path is allowed.
- **Defaults:** when no rules are set, the `default_rules` of the `database` section apply. While the stored rules cannot be read, as the server starts or after it lost the database, requests are answered `503`, except those with an admin key.
  - `authenticated` (the default) allows reads and writes by signed-in users only.
  - `public` allows everything. It is meant for development only: `config/development.yaml` sets it, so that requests without tokens work there.
- **More of the language:** `.validate`, `data`, `newData`, `now`, operators and methods are in [8.3](#83-data-in-rules) (phase 6a). `.matches()`, `data` in `.read` and `root` are in [8.4](#84-regular-expressions-data-in-reads-and-root) (phase 6b). `.indexOn` is not planned.
- **Denied requests** are a `401` with `{"error": "Permission denied"}`.

### 8.3 Data in rules

Phase 6a. The rules of 8.2 decide *who* can write a path. With data in rules, they also decide *what* can be written:

- **`.validate`** rules check the value a write makes.
- **`.write`** rules can depend on the value there now, and on the value the write makes.

```json
{
  "rules": {
    "users": {
      "$uid": {
        ".write": "auth.uid == $uid",
        ".validate": "newData.hasChildren(['name']) && !newData.hasChild('role')",
        "name": {".validate": "newData.isString() && newData.val().length <= 50"},
        "age": {".validate": "newData.isNumber() && newData.val() >= 0 && newData.val() % 1 == 0"},
        "$other": {".validate": false}
      }
    },
    "posts": {
      "$id": {
        ".write": "!data.exists() || data.child('author').val() == auth.uid",
        ".validate": "newData.child('author').val() == auth.uid && newData.child('created').val() <= now"
      }
    }
  }
}
```

#### `.validate`

A `.validate` rule takes `true`, `false`, or an expression, as `.write` does. Unlike `.read` and `.write`:

- **What it checks:** it is checked at every path whose value a write changes, and only with the value the write makes there. That is the paths written, their ancestors down from the document, and every path below them in the written values.
- **Not inherited:** a `.validate` at a path does not apply below it.
- **No access:** it cannot grant access. A write needs a `.write` that allows it, and every `.validate` of the paths it changes.
- **Absent rules:** a path without a `.validate` rule is valid. Unknown children are allowed unless a rule refuses them, as with `"$other": {".validate": false}`.
- **Deletes:** a path whose new value is `null` is not validated, as in Firebase, so a delete is checked by `.write` only.

A write that a `.validate` refuses is a `401` with `{"error": "Permission denied"}`, as one that `.write` refuses, and as in Firebase. Admin requests are not checked, as for `.read` and `.write`.

#### Expressions

Phase 6a extends the expressions of 8.2 with the following. Phase 6b adds `.matches()` and `root` ([8.4](#84-regular-expressions-data-in-reads-and-root)). The other methods of Firebase are refused when the rules are saved.

| Kind | What |
|---|---|
| Snapshots | `data`: the value at the rule's path before the write. `newData`: the value after the write, with [server values](#6-server-values) replaced by what they write. |
| Snapshot methods | `val()`; `child(path)`; `parent()`; `exists()`; `hasChild(path)`; `hasChildren()` (whether it is an object); `hasChildren([names])` (whether it has each of them); `isString()`; `isNumber()`; `isBoolean()` |
| String members | `length`, `contains(s)`, `beginsWith(s)`, `endsWith(s)`, `replace(a, b)`, `toLowerCase()`, `toUpperCase()` |
| Operators | `+` (numbers, or strings joined), `-`, `*`, `/`, `%`, unary `-`; `<`, `<=`, `>`, `>=`; `? :`; with `==`, `!=`, `===`, `!==`, `&&`, `\|\|` and `!` of 8.2 |
| Literals | Strings, numbers, `true`, `false`, `null`, and arrays of strings (for `hasChildren`) |
| `now` | The server's time of the request, in milliseconds since the epoch: the time `{".sv": "timestamp"}` writes |

**Values and types**
- **`val()`** returns the value as it is stored ([2.3](#23-values)), so an array is an object keyed by its indices.
- **`child()` and `hasChild()`** take a path, which can be built with `+`, as `data.child('members/' + auth.uid)`.
- **Comparisons:** `<`, `<=`, `>` and `>=` compare numbers with numbers and strings with strings. Values of other types are not comparable: the comparison is false.

**Errors are false.** An expression that fails is false, as in Firebase, for example:
- a string method of a value that is not a string;
- `val()` of an object, compared with a number;
- arithmetic on a value that is not a number.

**Scope**
- **`data` and `newData`** are used in `.write` and `.validate`. `data` can be used in `.read` too, from phase 6b ([8.4](#84-regular-expressions-data-in-reads-and-root)). `newData` cannot.
- **The document:** rules with snapshots are of paths at depth 2 and deeper. `.validate`, and `.write` rules that use `data` or `newData`, at the root or on a top-level key are refused when the rules are saved.
- **`parent()`** stops at the document: above it, it is a snapshot whose methods fail, so a rule that uses it is false.

#### When rules are checked

Every write of a document goes through the update of [5](#5-conditional-requests): read the document, compute the new document, write it if the document has not changed since, and start again if it has. The rules are checked in the second step:

1. `.write`, for each path the write names, with `data` and `newData` of the document as read and as it would be written.
2. `.validate`, for each path whose value changes, with `newData`.

So a check and the write it allows are atomic: a write made in between makes the update start again, and the rules are checked again against the new document.

**Rules that use no snapshot** (all the rules of 8.2) are still checked before the request's body is written, as now.

**Writes of several documents** (a `PATCH` across documents, or a write of a whole table) are not atomic across documents ([11](#11-differences-from-firebase)). Their rules are checked twice:
1. against every document as it is before any is written, so a write that the rules refuse writes nothing;
2. again, atomically, as each document is written.

Only a change made by another write between the two checks can leave such a write partly made.

**A write of a whole table**, by a `PUT`, or by a `PATCH` naming a table, is checked document by document. Its documents that are not in the new value are deleted, which is not validated. Checking it reads the whole table.

#### Limits

- **Size:** rules are at most 256 KB of JSON, as in Firebase, and an expression at most 4 KB.
- **Evaluation:** an evaluation that takes more than 10,000 steps (operators, method calls and the segments of `child()` and `hasChild()` paths together) fails, and so is false.
- **Strings:** a string that a rule makes, with `+` or `replace()`, is at most 64 KB. A longer one fails, so that a rule cannot exhaust the server's memory.

### 8.4 Regular expressions, data in reads, and `root`

Phase 6b. It adds to [8.3](#83-data-in-rules):

#### `.matches()`

`<string>.matches(/<pattern>/<flags>)` is whether the string has a match of the pattern, anywhere unless the pattern is anchored, as JavaScript's `RegExp.test`:

```json
".validate": "newData.isString() && newData.val().matches(/^[a-z0-9_]{3,20}$/)"
```

**Patterns** are Firebase's subset of regular expressions:
- **Characters:** literal characters, `.`, `[…]` and `[^…]` with ranges, and `\d`, `\D`, `\w`, `\W`, `\s`, `\S`, `\t`, `\n`, `\r`, `\uXXXX`. Other escapes are of the character itself.
- **Anchors:** `^`, `$`, `\b` and `\B`.
- **Structure:** groups `(…)` and `(?:…)`, and `|`.
- **Quantifiers:** `*`, `+`, `?`, and `{n}`, `{n,}`, `{n,m}` with numbers up to 100. Lazy quantifiers (`*?`, …) are accepted, and match the same strings.
- **Flags:** `i`, which ignores case.

Backreferences (`\1`), lookarounds (`(?=`, `(?!`, `(?<`) and named groups are refused when the rules are saved.

**Bounded time.** Patterns are matched by an automaton, which does not backtrack, so a match takes time in proportion to the string's length and the pattern's size, whatever the pattern. This is unlike the regular expressions of JavaScript or Dart, which a pattern such as `(a+)+$` can make take exponential time.
- **Size:** a pattern is at most 512 characters, and its automaton (with quantifiers expanded) at most 2,000 states.
- **Steps:** each character matched is a step of the evaluation's 10,000, so a match of a longer string fails, and so is false.

#### `data` in `.read`

`.read` rules below a top-level key can use `data`: the value at the rule's path. `newData` is refused in `.read`.

```json
"posts": {"$id": {".read": "data.child('public').val() == true || data.child('author').val() == auth.uid"}}
```

**Reads:**
- **One copy of the document:** a read of a path below a top-level key reads its document once. The rules are checked against that copy, and the response comes from the same copy, so the two do not disagree. This holds with `shallow`, queries and ETags too.
- **Reads above the document:** rules are not filters ([8.2](#82-rules)), so a read of a table or of the root is decided by the rules at its path and above, which cannot use `data`.

**Streams** of a path whose rules use `data`:
- **When they are checked:** when they are opened, before each event is sent (reading the document again), and when the rules change.
- **When the rules stop allowing them:** they end with `cancel` once the rules no longer allow the read. The event that made the rules stop allowing it is not sent.
- **Not atomic:** a stream checks its event against the document as read just after the change, so a change made in between decides.

#### `root`

`root` is a snapshot of the whole database as it is before the write: `root.child('<table>/<id>/…')` reads another document, as in

```json
".write": "root.child('admins/' + auth.uid).exists()"
```

**Where:**
- `root` can be used in `.read`, `.write` and `.validate`, at any depth.
- It reads documents only: a value of `root` at the root or on a top-level key fails, and so is false. `root.child('admins').child(auth.uid).exists()` reads the document `admins/<uid>`, not the table.

**Atomicity.** `root` is **not atomic** with the write. A document that `root` reads can change between the check and the write, unlike `data`, `newData` and the document written, which [8.3](#83-data-in-rules) checks atomically. Rules where this matters can keep what they read in the document written, or accept it, as with lists of admins that rarely change.

**Cost:**
- **Documents read:** each document `root` reads is read from the database once per evaluation, as it was then, and an evaluation reads at most 20 documents. An evaluation that would read more fails.
- **Where documents are read:** for a write, the documents are read during its document's check ([8.3](#83-data-in-rules)). For a read, they are read before the value is returned.
- **When a rule is decided:** a rule with `root` is never decided before the data is read.

## 9. Errors

| Status | When |
|---|---|
| `400 Bad Request` | Invalid JSON, key or query parameter; an unsupported combination of parameters |
| `401 Unauthorized` | Invalid token, or not allowed by the rules |
| `404 Not Found` | A write to a table that does not exist, with automatic table creation off |
| `405 Method Not Allowed` | `PUT`, `POST` or `DELETE` at the root |
| `412 Precondition Failed` | `if-match` did not match (see [5](#5-conditional-requests)) |
| `413 Payload Too Large` | Body larger than `database.max_body_bytes` (default 16 MiB) |
| `500 Internal Server Error` | Unexpected error |
| `503 Service Unavailable` | The server is not connected to RethinkDB |

The body is always `{"error": "<message>"}`, except for `412`.

## 10. Configuration

The `database` section of `config/*.yaml`:

```yaml
database:
  enabled: false             # Serve the API.
  auto_create_tables: false  # Create a table on the first write under it.
  max_body_bytes: 16777216   # Largest accepted request body.
```

`enabled` is `true` only in `development.yaml` until authentication (phase 4) is implemented, as until then anyone who can reach the server can read and write the whole database. `auto_create_tables` is `true` in `development.yaml` too.

## 11. Differences from Firebase

- **Table keys:** the first key of a path is limited to `[A-Za-z0-9_]`, up to 64 characters, and keys starting with `_` are reserved. Document keys are limited to 127 bytes.
- **Multi-location writes:** a `PATCH`, or a `PUT` or `DELETE` of a whole table, that touches several documents is not atomic. Each document is written atomically, but a failure can leave some documents written and others not.
- **Streaming events:** every change is sent as a `put` (Firebase sends a `patch` for a `PATCH`), a whole-table delete is one `put` per document, and filtered streams are not supported.
- **WebSocket:** streams over a WebSocket ([7.2](#72-streams-over-a-websocket)) use PariBase's own protocol, not Firebase's, so the Firebase SDKs cannot use them.
- **Queries:** they are evaluated by reading the whole value at the path (see [4.2](#42-filtering)), and indexes are not required for them.
- **Rules:** only the subset in [8.2](#82-rules), [8.3](#83-data-in-rules) and [8.4](#84-regular-expressions-data-in-reads-and-root) is supported. Query-based rules (`query.orderByChild`, …) and `.indexOn` are not supported.
- **`root`** reads documents, not whole tables, and is not atomic with the write ([8.4](#84-regular-expressions-data-in-reads-and-root)).
- **Regular expressions** are Firebase's subset, matched without backtracking.
- **Validation of several documents:** a write of several documents is checked against all of them before any is written, but only each document's own write is atomic with its check ([8.3](#83-data-in-rules)).
- **Not supported:** priorities (`.priority`, `orderBy="$priority"`), `timeout` and `writeSizeLimit`.

## 12. Implementation phases

| Phase | Scope |
|---|---|
| 1 (done) | Routing, paths, `GET`/`PUT`/`POST`/`PATCH`/`DELETE`, push IDs, value normalisation, `print`, `shallow`, method override, errors |
| 2 (done) | Filtering, ETags and conditional writes, server values |
| 3 (done) | Streaming |
| 4 (done) | Tokens and rules. Built after phase A of the [Auth API](auth-spec.md#12-implementation-phases), which issues the tokens. |
| 5 (done) | `paribase`: a Dart client for this API and the Auth API, built on `angel3_client` (see its [README](../packages/paribase/README.md)) |
| 6a (done) | Data in rules: `.validate`, `data` and `newData` in `.write` and `.validate`, snapshot and string methods, operators and `now`, checked atomically per document ([8.3](#83-data-in-rules)) |
| 6b (done) | `.matches()` with bounded regular expressions; `data` in `.read`, checked on reads and on each event of a stream; `root`, as a check that is not atomic ([8.4](#84-regular-expressions-data-in-reads-and-root)) |
| 7 (done) | Streams over a WebSocket: `/.streams`, with authentication by message, many subscriptions per connection, pausing on `auth_revoked`, and a client transport for browsers ([7.2](#72-streams-over-a-websocket)) |

Later, and outside this document: a subset of the Firebase Auth REST API (`identitytoolkit.googleapis.com/v1/accounts:*`), and a file storage API modelled on Cloud Storage for Firebase. The Firestore API is not planned.
