# Change Log

## 1.0.0

* Initial release

### New in 1.0.0

* **Database:** The server serves the reads and writes of the Firebase Realtime Database REST API (`GET`, `PUT`, `POST`, `PATCH` and `DELETE` at paths ending in `.json`), with push IDs and the `print`, `shallow`, `download` and `callback` parameters, storing each child of the root as a RethinkDB table. It is turned on by `enabled` in the `database` section of the configuration, only in development until it has authentication.
