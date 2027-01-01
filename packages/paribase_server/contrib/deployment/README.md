# Running with Podman

[`compose.yaml`](compose.yaml) runs the PariBase server and its database in containers, in production mode on port 3000:

* `rethinkdb`: RethinkDB 2.4, with its data in the `rethinkdb-data` volume.
* `migrate`: builds the server's `Containerfile` (native executables in a `scratch` image) from the root of the pub workspace, as pub resolves the server's dependencies there, runs `bin/migrate up` once the database is ready to create the database and its tables, and exits.
* `server`: the server, of the same image, once the tables exist. It serves both its pages and the files of `web/`, which are built into the image.

## Requirements

* [Podman](https://podman.io/) 4 or later
* [`podman-compose`](https://github.com/containers/podman-compose), or Docker Compose with the Podman socket enabled (`systemctl --user enable --now podman.socket`)

## Usage

From `packages/paribase_server`, set the password of the database in a `.env` file, once. Every `podman-compose` command below needs it, and git ignores the file:

```bash
grep -qs '^PARIBASE__RETHINKDB__PASSWORD=' contrib/deployment/.env ||
  (umask 077; echo "PARIBASE__RETHINKDB__PASSWORD=$(openssl rand -hex 24)" >> contrib/deployment/.env)
```

Then:

```bash
# Build the image, and start the database, the migrations and the server
podman-compose -f contrib/deployment/compose.yaml up --build -d

# Follow the server's logs
podman-compose -f contrib/deployment/compose.yaml logs -f server

# Stop and remove the containers, keeping the database's data
podman-compose -f contrib/deployment/compose.yaml down

# ... and also delete the data
podman-compose -f contrib/deployment/compose.yaml down -v
```

Then open <http://localhost:3000>. The database API is at every path ending in `.json`, for the tables of `PARIBASE__DATABASE__TABLES` (see [Overriding `config/`](#overriding-config)), as `http://localhost:3000/users.json`.

`podman compose` (with a space) works too, but it runs whichever compose provider is installed. If that is Docker Compose, it fails with "failed to connect to the docker API" until the Podman socket is enabled.

## Configuration

Set these in the environment, or in a `.env` file in this folder:

| Variable | Default | |
| --- | --- | --- |
| `PARIBASE__RETHINKDB__PASSWORD` | None: required | The password of RethinkDB's `admin` user |
| `APP_PORT` | `3000` | The host port of the server |
| `PARIBASE_VERSION` | `latest` | The tag of the image `localhost/paribase`, which `--build` builds and both `migrate` and `server` run. It is also recorded in the image's `org.opencontainers.image.version` label |

`rethinkdb` sets the password on its first start only. To change it afterwards, delete the data with `down -v`, or change it in the database. Data made when the password had a default, `App1970#`, still has that password: set it as `PARIBASE__RETHINKDB__PASSWORD='App1970#'` to go on with the data, then change it in both.

The server and the migrations connect to RethinkDB with the `rethinkdb` section of `config/`, which these variables override:

| Variable | Default | Overrides |
| --- | --- | --- |
| `PARIBASE__RETHINKDB__HOST` | `rethinkdb` | `rethinkdb.host`. In a container, `localhost` is the container itself, so the default is the `rethinkdb` service |
| `PARIBASE__RETHINKDB__PORT` | `28015`, of `config/` | `rethinkdb.port` |
| `PARIBASE__RETHINKDB__DATABASE_NAME` | `appdb`, of `config/` | `rethinkdb.database_name` |
| `PARIBASE__RETHINKDB__USERNAME` | `admin`, of `config/` | `rethinkdb.username` |
| `PARIBASE__RETHINKDB__PASSWORD` | None: required | `rethinkdb.password`; it also sets the password of the `rethinkdb` service |

With another host, the `rethinkdb` service still starts, but nothing uses it.

The server also reads `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD`, which take precedence over `config/` and so over these. `compose.yaml` does not pass them on.

RethinkDB's web UI is not published. It asks for no password, and can read and change everything. To open it at <http://localhost:8080>, in development only, uncomment `ports` of `rethinkdb` in `compose.yaml`.

### Overriding `config/`

The image includes `config/`. Its values can be overridden without rebuilding the image, by environment variables named `PARIBASE__` and the keys, with two underscores between them. `migrate` and `server` pass on these from the environment, or the `.env` file, only when they are set there, besides those of RethinkDB above:

| Variable | Overrides |
| --- | --- |
| `PARIBASE__AUTH__ENABLED` | `auth.enabled`: `true` turns the Auth API on |
| `PARIBASE__AUTH__ISSUER` | `auth.issuer`: the public URL of the server |
| `PARIBASE__AUTH__API_KEYS` | `auth.api_keys`, as a YAML list: `[key1, key2]` |
| `PARIBASE__AUTH__ALLOWED_ORIGINS` | `auth.allowed_origins`, as a YAML list: the origins of web apps that may call the Auth API and the database API from a browser (CORS), as `[http://localhost:8080]` |
| `PARIBASE__AUTH__SIGN_IN_METHODS` | `auth.sign_in_methods`, as a YAML list: `[password, email_link]` |
| `PARIBASE__AUTH__EMAIL__FROM` | `auth.email.from`: the sender of the emails, as `"PariBase <no-reply@example.com>"` |
| `PARIBASE__AUTH__EMAIL__TRANSPORT` | `auth.email.transport`: `smtp` sends the emails of password resets, email verification and email links |
| `PARIBASE__AUTH__EMAIL__SMTP__HOST` | `auth.email.smtp.host` |
| `PARIBASE__AUTH__EMAIL__SMTP__PORT` | `auth.email.smtp.port` |
| `PARIBASE__AUTH__EMAIL__SMTP__USERNAME` | `auth.email.smtp.username`; the password is `PARIBASE_AUTH_SMTP_PASSWORD`, of the secrets below |
| `PARIBASE__DATABASE__ENABLED` | `database.enabled`: `true` turns the database API on |
| `PARIBASE__DATABASE__DEFAULT_RULES` | `database.default_rules`: `authenticated` by default, so only signed-in users can read and write until rules are set. `public` lets everyone, for development only |
| `PARIBASE__DATABASE__AUTO_CREATE_TABLES` | `database.auto_create_tables`: `true` creates a table on the first write under it. Convenient for development; in production, list the tables in `PARIBASE__DATABASE__TABLES` and let `migrate` create them, as concurrent first writes from several servers can create duplicate tables |
| `PARIBASE__DATABASE__TABLES` | `database.tables`: the tables for `migrate` to create, besides those of the services, as a YAML list: `[users, posts]`. Table names are up to 64 letters, digits and underscores, not starting with an underscore. To add one, add it and run `up -d` again: `migrate` creates only what is missing, and no rebuild is needed |

A value is converted to the type of the one it overrides; one that cannot be, as `PARIBASE__AUTH__ENABLED=yes`, is reported in the log, and the value of `config/` is kept. To override another value, add its variable to `x-config-env` in `compose.yaml`, as `PARIBASE__AUTH__ID_TOKEN_LIFETIME_SECONDS:`.

### The Auth API's secrets

`server` passes on these variables from the environment, or the `.env` file, only when they are set there. A variable set but empty would override `config/` with nothing, as an empty list of admin keys.

| Variable | |
| --- | --- |
| `PARIBASE_AUTH_SIGNING_KEYS` | The files of the signing keys, separated by commas, as `config/keys/<file>.json` |
| `PARIBASE_AUTH_ADMIN_KEYS` | The admin keys, separated by commas |
| `PARIBASE_AUTH_SMTP_PASSWORD` | The password of the SMTP server of `auth.email` |
| `PARIBASE_AUTH_GOOGLE_COM_CLIENT_SECRET`, `PARIBASE_AUTH_GITHUB_COM_CLIENT_SECRET` | The client secrets of Google, for sign-ins by redirect, and GitHub, for every sign-in |
| `PARIBASE_KEYS_DIR` | The folder of the signing keys, mounted read-only at `/app/config/keys`. Default: the server's `config/keys/`, where `bin/keys.dart` writes them, and which git ignores |

For an OpenID Connect provider `oidc.<name>`, add `PARIBASE_AUTH_OIDC_<NAME>_CLIENT_SECRET:` to `environment` of `server` in `compose.yaml`.

The paths of `PARIBASE_AUTH_SIGNING_KEYS` are read in the container, whose working directory is `/app`: `config/keys/<file>.json` is a key of `PARIBASE_KEYS_DIR`. A key that cannot be read stops the server when it starts.

The secrets do not turn the Auth API on: set `PARIBASE__AUTH__ENABLED`, `PARIBASE__AUTH__API_KEYS` and `PARIBASE__AUTH__ISSUER` too (see [Overriding `config/`](#overriding-config)).

### Generating the keys

The image includes `keys`, the compiled `bin/keys.dart`, so the keys can be made without the Dart SDK. From `packages/paribase_server`, once the image is built (`up --build`):

```bash
podman run --rm --umask 0077 -v ./config/keys:/app/config/keys:z localhost/paribase:latest /app/bin/keys
```

* **The signing key** is written to `config/keys/<id>.json`, the default `PARIBASE_KEYS_DIR`. The path it prints, `config/keys/<id>.json`, is the one for `PARIBASE_AUTH_SIGNING_KEYS`.
* **The API key and the admin key** are printed. Set them in `PARIBASE__AUTH__API_KEYS` and `PARIBASE_AUTH_ADMIN_KEYS`.
* **`--umask 0077`** makes the key readable by its owner only. The image has no `chmod`, so without it the key is readable by everyone on the host, and `keys` says so.

With the Dart SDK, `dart bin/keys.dart` does the same from `packages/paribase_server`.

### Minting custom tokens

The image also includes `token`, the compiled `bin/token.dart`, which mints a [custom token](../../../../docs/auth-spec.md#34-custom-tokens) to try `accounts:signInWithCustomToken`, with an `hs256_secret` of `auth.custom_token_keys`:

```bash
podman run --rm \
  -e PARIBASE__AUTH__CUSTOM_TOKEN_KEYS='{backend: {hs256_secret: <a secret of 32 bytes or more>}}' \
  localhost/paribase:latest /app/bin/token --uid alice --iss backend --claim role=editor
```

The server must have the same key in `auth.custom_token_keys`, and `custom_token` in `PARIBASE__AUTH__SIGN_IN_METHODS`.

## Notes

* **Secrets**: the image includes `config/`, but not `config/keys/`, so it has no signing key of the Auth API, nor any other secret. `server` mounts the signing keys and takes the other secrets from the environment (see [The Auth API's secrets](#the-auth-apis-secrets)). Keep the `.env` file out of the repository, as `.gitignore` does.
* **Static files**: the files of `web/` are built into the image, so rebuild it (`up --build`) after changing them. In production, browsers cache them for an hour, and then check them with an ETag. At higher traffic, a reverse proxy such as NGINX can serve them instead.
* **Network**: the server is published on `127.0.0.1` only, and the database not at all. Change `ports` of `server` in `compose.yaml` to `"3000:3000"` to expose the server on every interface.
* **Hardening**: `server` and `migrate` run with a read-only root filesystem, no Linux capabilities and `no-new-privileges`.
