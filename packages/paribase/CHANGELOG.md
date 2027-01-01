# Change Log

## 1.0.4

### New in 1.0.4

* **Dependencies:** Requires Dart 3.14 or later, as `angel3_client` 10.1 does, and `http` 1.7.

### Fixes in 1.0.4

* **Database:** A stream over server-sent events goes on after the server, or a proxy in front of it, answers with an error that passes (`5xx` or `429`), as while the server restarts. It ended with the error.
* **Database:** A stream that cannot reconnect for about half an hour goes on waiting between attempts, where it then tried again and again without a wait.
* **Database:** A stream over a WebSocket goes on after the server answers that it cannot serve it now (`503`), as while the database restarts. It ended with the error.

## 1.0.3

### New in 1.0.3

* **Example:** `example/paribase_example.dart`, a tour of the client against a server: anonymous sign-in, `set`, `update`, `push`, a query, a transaction and an `onValue` stream. Its header lists the server's settings it needs.
* **Docs:** The README installs the package from pub.dev, and links to its API reference.
* **Docs:** The README runs a server for the client with Podman Compose, from the published image: the Auth API's keys, the settings both APIs need, and RethinkDB's web UI, kept on the local machine or reached through an SSH tunnel.
* **Docs:** The README shows how to run `example/paribase_example.dart`, and what `Paribase.close()` does.

## 1.0.2

### Fixes in 1.0.2

* **Docs:** Missing logo.

## 1.0.1

### Fixes in 1.0.1

* **Docs:** Documentation of every public member of the API, for the API reference: the fields of `ParibaseUser`, `Session` and `ActionCodeInfo`, the sign-in and email action methods of `ParibaseAuth` and the errors they throw, the methods of `Query`, and `DatabaseEvent`. The `public_member_api_docs` lint keeps it complete.

## 1.0.0

### New in 1.0.0

* **Auth:** Sign-up and sign-in (email and password, anonymous, custom tokens, email links, identity providers' credentials), the account (profile, password, linking, unlinking, deletion), and email actions. ID tokens are refreshed before they expire, and sessions can be kept by a `SessionStorage`.
* **Database:** References with `get`, `set`, `update`, `push` and `remove`, queries, `shallow`, server values, conditional writes with ETags, and transactions.
* **Database:** `onValue` and `onEvent` streams, which reconnect when their connection fails or their token expires, and fail when the rules stop allowing them.
* **Database:** Streams can follow the server over one WebSocket (`StreamTransport.webSocket`), the default in browsers, which then support streams. Refreshed tokens are sent without reconnecting, and lost connections are made again.
* **Errors:** `ParibaseException.isTransient` tells whether a request may succeed if made again later: the server failed (5xx), or asked for fewer requests (429).
