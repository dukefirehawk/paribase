# senangin_integration_test

The tests of the `senangin` client against a Senangin server. They are kept apart from the client, so that it does not depend on `senangin_server`.

The tests start a server in the test process, with `senangin_server`'s `SenanginTestServer` (`package:senangin_server/testing.dart`), over RethinkDB on `RETHINKDB_HOST` (default `localhost`), and are skipped without one:

```bash
podman run --rm -p 28015:28015 docker.io/library/rethinkdb:2.4
dart test
```
