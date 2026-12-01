# paribase_integration_test

The tests of the `paribase` client against a PariBase server. They are kept apart from the client, so that it does not depend on `paribase_server`.

The tests start a server in the test process, with `paribase_server`'s `ParibaseTestServer` (`package:paribase_server/testing.dart`), over RethinkDB on `RETHINKDB_HOST` (default `localhost`), and are skipped without one:

```bash
podman run --rm -p 28015:28015 docker.io/library/rethinkdb:2.4
dart test
```
