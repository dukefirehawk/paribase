# Change Log

## 1.0.0

* Initial release

### New in 1.0.0

* **Database:** The server serves the reads and writes of the Firebase Realtime Database REST API (`GET`, `PUT`, `POST`, `PATCH` and `DELETE` at paths ending in `.json`), with push IDs and the `print`, `shallow`, `download` and `callback` parameters, storing each child of the root as a RethinkDB table. It is turned on by `enabled` in the `database` section of the configuration, only in development until it has authentication.
* **Database:** `GET` requests take the query parameters `orderBy`, `startAt`, `startAfter`, `endAt`, `endBefore`, `equalTo`, `limitToFirst` and `limitToLast`, ordering children as the Firebase Realtime Database does.
* **Database:** The `X-Firebase-ETag` header returns a value's ETag, and a `PUT` or `DELETE` with `if-match` writes only if the value has not changed since, or answers `412` with the current value.
* **Database:** Written values can contain the server values `{".sv": "timestamp"}` and `{".sv": {"increment": n}}`. Concurrent increments of one document are all counted.
* **Database:** A `GET` with `Accept: text/event-stream` streams the changes at its path as server-sent events, as the Firebase Realtime Database does: a `put` of the whole value, then a `put` of each change, whoever made it, from RethinkDB changefeeds. Streams follow tables as they are created and dropped.
* **Database:** Automatic table creation creates the database too, and concurrent writes to a new table create it once. Without the database, reads are `null`.
* **Auth:** The server serves a Firebase Auth-compatible API (Identity Toolkit and Secure Token): email and password sign-up and sign-in, anonymous users and their linking, custom tokens, token refresh, and reading, updating and deleting accounts. Its ID tokens are RS256 JWTs, whose keys are published at `/.well-known/jwks.json`. It is turned on by `enabled` in the `auth` section of the configuration.
* **Auth:** `bin/keys.dart` generates the keys of the Auth API, and `bin/token.dart` mints custom tokens. `bin/migrate.dart` creates its tables.
* **Database:** Requests are checked against rules, a subset of the Firebase Realtime Database's (`.read`, `.write`, `$variables`, and expressions of `auth`), with the ID tokens of the Auth API in `?auth=` or `Authorization: Bearer`. Admin keys are not limited by the rules, and read and write them at `/.settings/rules.json`. Without rules, `database.default_rules` applies: `authenticated`, or `public` in development.
* **Database:** Rule changes and token revocations reach every server process, through changefeeds. Streams end with `cancel` when the rules stop allowing them, and with `auth_revoked` when their token expires or is revoked.
* **Auth:** Password resets, email verification, email changes and sign-in by email link, with codes sent by email (SMTP, or the log in development), and a page at `/auth/action` that completes them. Codes are single-use, expire, and are refused once they no longer fit their user.
* **Auth:** Admin endpoints, with an admin key: creating, reading, listing, updating and deleting users by uid, custom claims, disabling users and revoking their tokens, and action links returned rather than sent. They are also served under Firebase's `projects/<id>/accounts:…` paths.
* **Auth:** Sign-in with identity providers: Google, GitHub and any OpenID Connect provider, with a credential the client has (`signInWithCredential`) or with a redirect the server completes, with PKCE. Providers are linked to and unlinked from users; accounts are never linked by email alone.
* **Database:** Rules can check the data: `.validate` rules, and `data`, `newData`, `now`, snapshot and string methods, arithmetic and conditionals in `.write` and `.validate`. They are checked atomically with each document's write, and a write of several documents is checked against all of them before any is written.
* **Database:** Rules can match strings against regular expressions (`.matches(/…/)`), matched without backtracking so that no pattern can make a match take long. `.read` rules can read `data`, checked against the copy a read returns and again before each event of a stream. `root` reads other documents, as for lists of admins; it is not atomic with the write.
* **Database:** Streams over a WebSocket, at `/.streams`: one connection carries many subscriptions, takes a refreshed token without reconnecting, and pauses when its token expires until a new one comes. Clients that read too slowly are cut off.
* **Configuration:** Environment variables named `SENANGIN__` and the keys of a value of `config/`, with two underscores between them, override it, as `SENANGIN__AUTH__ENABLED=true` for `auth.enabled`.
* **Testing:** `package:senangin_server/testing.dart`'s `SenanginTestServer` starts a server of the Auth and database APIs for the tests of clients.
