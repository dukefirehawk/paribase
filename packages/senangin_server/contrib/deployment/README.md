# Running with Podman

[`compose.yaml`](compose.yaml) runs the Senangin server and its database in containers, in production mode on port 3000:

* `rethinkdb`: RethinkDB 2.4, with its data in the `rethinkdb-data` volume.
* `migrate`: builds the server's `Containerfile` (native executables in a `scratch` image) from the root of the pub workspace, as pub resolves the server's dependencies there, runs `bin/migrate up` once the database is ready to create the database and its tables, and exits.
* `server`: the server, of the same image, once the tables exist. It serves both its pages and the files of `web/`, which are built into the image.

## Requirements

* [Podman](https://podman.io/) 4 or later
* [`podman-compose`](https://github.com/containers/podman-compose), or Docker Compose with the Podman socket enabled (`systemctl --user enable --now podman.socket`)

## Usage

From `packages/senangin_server`:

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

Then open <http://localhost:3000>, the REST API at <http://localhost:3000/api/sample>, or the WebSockets at `ws://localhost:3000/ws`.

`podman compose` (with a space) works too, but it runs whichever compose provider is installed. If that is Docker Compose, it fails with "failed to connect to the docker API" until the Podman socket is enabled.

## Configuration

Set these in the environment, or in a `.env` file in this folder:

| Variable | Default | |
| --- | --- | --- |
| `DB_PASSWORD` | `App1970#` | The password of RethinkDB's `admin` user |
| `APP_PORT` | `3000` | The host port of the server |

`rethinkdb` sets the password on its first start only. To change it afterwards, delete the data with `down -v`, or change it in the database.

The server and the migrations read the `rethinkdb` section of `config/`, except for its `host`, `username` and `password`, which `compose.yaml` overrides with the `RETHINKDB_HOST`, `RETHINKDB_USERNAME` and `RETHINKDB_PASSWORD` environment variables. In a container, `localhost` is the container itself, so `RETHINKDB_HOST` is `rethinkdb`.

RethinkDB's web UI is not published. To open it at <http://localhost:8080>, uncomment `ports` of `rethinkdb` in `compose.yaml`.

### The Auth API's secrets

`server` passes on these variables from the environment, or the `.env` file, only when they are set there. A variable set but empty would override `config/` with nothing, as an empty list of admin keys.

| Variable | |
| --- | --- |
| `SENANGIN_AUTH_SIGNING_KEYS` | The files of the signing keys, separated by commas, as `config/keys/<file>.json` |
| `SENANGIN_AUTH_ADMIN_KEYS` | The admin keys, separated by commas |
| `SENANGIN_AUTH_SMTP_PASSWORD` | The password of the SMTP server of `auth.email` |
| `SENANGIN_AUTH_GOOGLE_COM_CLIENT_SECRET`, `SENANGIN_AUTH_GITHUB_COM_CLIENT_SECRET` | The client secrets of Google and GitHub, for sign-ins by redirect |
| `SENANGIN_KEYS_DIR` | The folder of the signing keys, mounted read-only at `/app/config/keys`. Default: the server's `config/keys/`, where `bin/keys.dart` writes them, and which git ignores |

For an OpenID Connect provider `oidc.<name>`, add `SENANGIN_AUTH_OIDC_<NAME>_CLIENT_SECRET:` to `environment` of `server` in `compose.yaml`.

The paths of `SENANGIN_AUTH_SIGNING_KEYS` are read in the container, whose working directory is `/app`: `config/keys/<file>.json` is a key of `SENANGIN_KEYS_DIR`. A key that cannot be read stops the server when it starts.

The secrets do not turn the Auth API on: set `enabled`, `api_keys` and `issuer` in the `auth` section of `config/production.yaml`, which the image includes, and rebuild it (`up --build`). `bin/keys.dart` prints them:

```bash
# From packages/senangin_server
dart bin/keys.dart
```

## Notes

* **Secrets**: the image includes `config/`, but not `config/keys/`, so it has no signing key of the Auth API, nor any other secret. `server` mounts the signing keys and takes the other secrets from the environment (see [The Auth API's secrets](#the-auth-apis-secrets)). Keep the `.env` file out of the repository, as `.gitignore` does. Change the database's default password too.
* **Static files**: the files of `web/` are built into the image, so rebuild it (`up --build`) after changing them. In production, browsers cache them for an hour, and then check them with an ETag. At higher traffic, a reverse proxy such as NGINX can serve them instead.
* **Network**: the server is published on `127.0.0.1` only, and the database not at all. Change `ports` of `server` in `compose.yaml` to `"3000:3000"` to expose the server on every interface.
* **Hardening**: `server` and `migrate` run with a read-only root filesystem, no Linux capabilities and `no-new-privileges`.
