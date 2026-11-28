# Change Log

## 1.0.0

* Initial release

### New in 1.0.0

* **Database:** The server serves the reads and writes of the Firebase Realtime Database REST API (`GET`, `PUT`, `POST`, `PATCH` and `DELETE` at paths ending in `.json`), with push IDs and the `print`, `shallow`, `download` and `callback` parameters, storing each child of the root as a RethinkDB table. It is turned on by `enabled` in the `database` section of the configuration, only in development until it has authentication.
* **Database:** `GET` requests take the query parameters `orderBy`, `startAt`, `startAfter`, `endAt`, `endBefore`, `equalTo`, `limitToFirst` and `limitToLast`, ordering children as the Firebase Realtime Database does.
* **Database:** The `X-Firebase-ETag` header returns a value's ETag, and a `PUT` or `DELETE` with `if-match` writes only if the value has not changed since, or answers `412` with the current value.
* **Database:** Written values can contain the server values `{".sv": "timestamp"}` and `{".sv": {"increment": n}}`. Concurrent increments of one document are all counted.
