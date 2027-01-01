# Change Log

## 1.1.0

### New in 1.1.0

* **Dependencies:** Requires Dart 3.14 or later, and depends on the latest versions of its packages, among them `angel3_framework` 10.7, `belatuk_rethinkdb` 2.1 and `hashlib` 4.

### Fixes in 1.1.0

* **Security:** The production server (`bin/prod.dart`) uses the production configuration when `ANGEL_ENV` is not set. It used that of `config/development.yaml`, whose `public` rules let everyone read and write the database until rules were set.
* **Security:** The compose file of `contrib/deployment` defaults to `PARIBASE__DATABASE__DEFAULT_RULES=authenticated`, where it was `public`. Set it to `public` to go on without the Auth API, in development only.
* **Security:** A `PATCH` of many paths no longer holds up the server: the time it took grew with the square of their number, 27 seconds for 20,000 paths, even for a request the rules refused.
* **Security:** An email change requested before the user's password was changed or their tokens revoked can no longer be completed, so whoever was locked out of an account cannot take it back with an old link.
* **Security:** Signing in by email link to an account whose email was never verified removes its password, identity providers and sessions, as whoever made it may not have the email. They could still sign in to it.
* **Security:** Resetting the password of an account whose email was never verified also unlinks its identity providers, for the same reason. A user who never verified their email links them again.
* **Security:** The compose file of `contrib/deployment` has no default password for RethinkDB: set `PARIBASE__RETHINKDB__PASSWORD`, or `podman-compose` stops with an error. A database made with the former default, `App1970#`, keeps it until it is changed in RethinkDB. There is no default SMTP password either.
* **Security:** The compose file no longer publishes RethinkDB's web UI, which asks for no password, on `localhost:8080`.
* **Deployment:** The compose file passes on `PARIBASE_AUTH_SMTP_PASSWORD` and the client secrets of Google and GitHub, as its README says. They were ignored.
* **Security:** GitHub access tokens issued to another app are refused: that app could use them to sign in as its users. Checking them needs GitHub's `client_secret`, so `signInWithCredential` with GitHub fails without it. Set `PARIBASE_AUTH_GITHUB_COM_CLIENT_SECRET`.
* **Security:** With `trust_x_forwarded_for`, the client's IP is the one that the proxy added to `X-Forwarded-For`, where it was the first, which a client can forge to get past the limits by IP. Behind more than one proxy, set the new `auth.rate_limits.trusted_proxies` to their number, or all clients share the limits of one.
* **Security:** A key that an OpenID provider withdrew is refused after an hour, where it was accepted until the server was restarted. While the provider cannot be reached, the keys last read are used for 6 hours more.
* **Security:** When the stored rules cannot be read as the server starts, requests get `503` until they can, where `default_rules` applied. Requests with an admin key, which need no rules, are served.
* **Security:** A path of more than 20 keys, or data nested deeper than that with the keys of its path, is refused (`400`), where writing it was a `500`, as it is deeper than can be stored, and a `PATCH` could write some of its documents before it failed. One `PATCH` with a path of millions could use up the server's memory.
* **Database:** A server-sent events stream whose client stops reading is ended once more than 1 MB waits for it and it took nothing for 10 seconds, where its events were kept in memory without bound, or within seconds once its token or the rules no longer allow it.
* **Auth:** A `continueUrl`, `continueUri` or `requestUri` of an app's own scheme (`myapp://…`) is refused as any other that is not allowed, where it was a `500`.
* **Auth:** Linking an identity provider twice at once no longer unlinks it, and redirect sign-ins that were never completed are deleted from the database.
* **Auth:** Creating a user whose uid and email are those of an existing one, as by an import run twice, no longer makes the existing user unable to sign in with their email.
* **Database:** A WebSocket of streams whose client reads is no longer closed when a large write makes more than 1 MB of messages at once.
* **Configuration:** `bin/migrate.dart` reads the production configuration when `ANGEL_ENV` is not set, as the production server does, and no longer that of development. `bin/token.dart`, a tool of development, still reads that of development. `ANGEL_ENV` can still be set in `config/.env`.
* **Security:** Revoking a user's tokens, as by a password reset, also revokes those issued in the same second, and stops requests that were under way. Whoever was locked out of an account could take it back with them. ID tokens of users whose tokens were revoked have a new claim, `firebase.revocations`.
* **Security:** After the connection to RethinkDB was lost, requests get `503` until the rules are read again, as they may have changed meanwhile, and the users of open streams are checked again.
* **Security:** A stream is ended if the rules changed or its user was revoked while it was opening, or if the database fails as they are checked again, where a revoked user could go on reading.
* **Auth:** An admin's `validSince` in the past revokes only the refresh tokens issued before it, where it revoked them all.
* **Database:** Token checks no longer wait for up to 10 seconds when the database is lost just as the server starts to follow the users.
* **Auth:** Keys of an OpenID provider of kinds that are not supported, such as `OKP`, are skipped, where they made every sign-in with the provider fail.
* **Database:** A client that reads a large event slowly is no longer cut off while it is sent.
* **Database:** A WebSocket cut off while its new token was being checked no longer leaves changefeeds running.
* **Security:** A `config/.env` is no longer copied into a container image built from the source, where whoever could pull the image could read its secrets.
* **Database:** The server reconnects to RethinkDB when the connection is lost, as when the database restarts. Every request failed until the server was restarted.
* **Database:** The request of a stream is closed when the stream ends, over server-sent events and over a WebSocket. `angel3_framework` 10.5 and later leave this to the handler, so each stream would have kept its request in memory.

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
* **Configuration:** Environment variables named `PARIBASE__` and the keys of a value of `config/`, with two underscores between them, override it, as `PARIBASE__AUTH__ENABLED=true` for `auth.enabled`.
* **Testing:** `package:paribase_server/testing.dart`'s `ParibaseTestServer` starts a server of the Auth and database APIs for the tests of clients.
