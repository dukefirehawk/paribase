# Setting up security

This guide takes a Senangin server from its open development defaults to one where only signed-in users can read and write, and only what the rules let them. It uses the Podman setup of [contrib/deployment](../packages/senangin_server/contrib/deployment/README.md). With Dart, set the same values in `config/` instead.

## What protects what

| Part of the server | Protected by |
| --- | --- |
| Database API (paths ending in `.json`) | The [rules](#4-write-rules), which check the ID tokens of the Auth API |
| Rules (`/.settings/rules.json`) | The admin key only |
| Auth API (`/identitytoolkit.googleapis.com/…`) | The API key, the enabled sign-in methods, and rate limits |
| Admin requests (`Authorization: Bearer <admin key>`) | Nothing: they bypass the rules, so keep the admin key secret |
| Services that you add, and `/ws` | **Nothing** of the above: see [Lock down the rest](#6-lock-down-the-rest) |

The database trusts a token only if one of the server's **signing keys** signed it. Without a signing key, every token is refused, and signed-in users are denied like everyone else.

## 1. Generate the keys

The image includes `keys`, which generates them without the Dart SDK. From `packages/senangin_server`, build the image, then run `keys` from it:

```bash
podman-compose -f contrib/deployment/compose.yaml build
podman run --rm --umask 0077 -v ./config/keys:/app/config/keys:z localhost/senangin:latest /app/bin/keys
```

It writes a new signing key, a private JSON Web Key, to `config/keys/<id>.json` on the host, and prints a new **API key** and **admin key**. The path it prints, `config/keys/<id>.json`, is the one for `SENANGIN_AUTH_SIGNING_KEYS` [below](#2-configure-the-server).

- **`--umask 0077`** makes the key readable by you only. Without it, every user of the host can read it: `keys` then warns you, and you should `chmod 600` the file.
- **With the Dart SDK**, `dart bin/keys.dart`, from `packages/senangin_server`, does the same.

- **The signing key** signs the ID tokens. Anyone who has it can sign in as anyone.
- **The admin key** reads and writes everything, and manages users.
- **The API key** is not a secret: it identifies the project, and is built into client apps.

`config/keys/` is ignored by git, and compose mounts it into the server read-only. Never commit the signing key or the admin key.

## 2. Configure the server

In `packages/senangin_server/contrib/deployment/.env` (ignored by git):

```bash
# The database: only signed-in users, until rules are set
SENANGIN__DATABASE__DEFAULT_RULES=authenticated
# Create tables with migrate, not on the first write
SENANGIN__DATABASE__AUTO_CREATE_TABLES=false
SENANGIN__DATABASE__TABLES=[users, posts]

# The Auth API
SENANGIN__AUTH__ENABLED=true
SENANGIN__AUTH__API_KEYS=[<API key>]
SENANGIN__AUTH__ISSUER=http://localhost:3000
SENANGIN__AUTH__SIGN_IN_METHODS=[password]
# The origins of your web apps, if they are served from elsewhere
SENANGIN__AUTH__ALLOWED_ORIGINS=[]

# The secrets, which only the server gets
SENANGIN_AUTH_SIGNING_KEYS=config/keys/<id>.json
SENANGIN_AUTH_ADMIN_KEYS=<admin key>

# The database's password
SENANGIN__RETHINKDB__PASSWORD=<a strong password>
```

- **`DEFAULT_RULES`:** the compose file defaults to `public`, which lets everyone read and write. `authenticated` lets any signed-in user read and write everything, until you [write rules](#4-write-rules).
- **`ISSUER`:** the public URL of the server, which goes into every ID token. In production, set it to the HTTPS URL that clients use.
- **`SIGN_IN_METHODS`:** only the methods your app uses: `password`, `anonymous`, `email_link` or `custom_token`. Leave out `anonymous` unless you want anyone to be able to get a token, since `authenticated` lets anonymous users in too.
- **`RETHINKDB__PASSWORD`:** RethinkDB sets it on its first start only. To change it later, change it in RethinkDB too, or delete the data with `down -v`.

Apply it:

```bash
podman-compose -f contrib/deployment/compose.yaml up -d
```

## 3. Check it

```bash
B=http://localhost:3000
KEY=<API key>
ADMIN=<admin key>

# Without a token: denied
curl -i "$B/users.json"
# HTTP/1.1 401 … {"error":"Permission denied"}

# Make a user, and take its ID token
TOKEN=$(curl -s -X POST "$B/identitytoolkit.googleapis.com/v1/accounts:signUp?key=$KEY" \
  -H 'Content-Type: application/json' \
  -d '{"email":"alice@example.com","password":"a long password","returnSecureToken":true}' |
  jq -r .idToken)

# With the token: allowed
curl -H "Authorization: Bearer $TOKEN" "$B/users.json"
```

ID tokens expire after an hour (`auth.id_token_lifetime_seconds`). Clients get new ones with their refresh token, from `securetoken.googleapis.com/v1/token`, which the SDKs and the `senangin` client do for you.

## 4. Write rules

`authenticated` lets every signed-in user read and write everything, including other users' data. Rules say who can do what, path by path.

### How rules work

- **Saving rules replaces `default_rules`** for the whole database. Whatever the rules do not allow is denied, so give a rule to every table you use.
- **Rules are stored** in the `_rules` table. You do not need to create it: `migrate up` creates it, and so does the first save. Every server process follows it, so a change applies at once, without a restart.
- **`.read` and `.write`** are `true`, `false` or an expression, such as `"auth != null"`.
- **Inheritance:** a rule that allows access at a path allows it everywhere below it. A rule below cannot take it away.
- **Rules are not filters.** A read needs a rule that allows it at its own path or above. If each user can read `/users/<own uid>`, `GET /users.json` is still denied.
- **`$` keys** match any key, and name it: under `"$uid"`, the variable `$uid` is the key of the path.
- **`auth`** is `null` without a token. Otherwise, `auth.uid` is the user's uid, `auth.provider` how they signed in, and `auth.token` the claims of their token, such as `auth.token.email_verified` and your [custom claims](#5-roles-with-custom-claims).

### Example

```json
{
  "rules": {
    "users": {
      "$uid": {
        ".read": "auth != null && auth.uid == $uid",
        ".write": "auth != null && auth.uid == $uid",
        ".validate": "newData.hasChildren(['name'])",
        "name": {".validate": "newData.isString() && newData.val().length <= 50"}
      }
    },
    "posts": {
      ".read": "auth != null",
      "$id": {
        ".write": "auth != null && (!data.exists() || data.child('author').val() == auth.uid)",
        ".validate": "newData.child('author').val() == auth.uid"
      }
    },
    "settings": {
      ".read": true,
      ".write": "auth.token.role == 'admin'"
    }
  }
}
```

- **`users`:** each user reads and writes only their own `/users/<uid>`, which must have a `name` of at most 50 characters.
- **`posts`:** signed-in users read every post. A user can create a post, and change or delete only their own, whose `author` is their uid.
- **`settings`:** everyone, even without a token, reads them, and only users with the `admin` [role](#5-roles-with-custom-claims) write them.
- **`.validate`** checks the value a write would leave. `data` is the value there now, `newData` the value after the write. They are checked atomically with the write.

### Save, read and change them

Save the rules in a file, as `rules.json`, and send it with the admin key:

```bash
curl -X PUT -H "Authorization: Bearer $ADMIN" --data-binary @rules.json "$B/.settings/rules.json"

# Read the rules that apply now
curl -H "Authorization: Bearer $ADMIN" "$B/.settings/rules.json"
```

Rules that use what Senangin does not support are refused with a `400`, and the rules in force are kept. Keep `rules.json` in your repository, so you can review changes and go back to an earlier version.

See [api-spec.md, 8](api-spec.md#8-authentication-and-rules) for everything rules can use, and [Firebase-compatible APIs](list-api.md#16-security-rules) for what is not supported.

### Check the rules

```bash
# Alice reads her own data: allowed
UID=$(curl -s -X POST "$B/identitytoolkit.googleapis.com/v1/accounts:lookup?key=$KEY" \
  -H 'Content-Type: application/json' -d "{\"idToken\":\"$TOKEN\"}" | jq -r '.users[0].localId')
curl -X PUT -H "Authorization: Bearer $TOKEN" -d '{"name":"Alice"}' "$B/users/$UID.json"

# Someone else's data, or the whole table: 401
curl -i -H "Authorization: Bearer $TOKEN" "$B/users/someone-else.json"
curl -i -H "Authorization: Bearer $TOKEN" "$B/users.json"
```

## 5. Roles with custom claims

Custom claims are set by your backend, with the admin key, and are in the user's tokens from their next refresh. Rules read them as `auth.token.<claim>`:

```bash
curl -X POST -H "Authorization: Bearer $ADMIN" -H 'Content-Type: application/json' \
  -d "{\"localId\":\"$UID\",\"customAttributes\":\"{\\\"role\\\":\\\"admin\\\"}\"}" \
  "$B/identitytoolkit.googleapis.com/v1/accounts:update"
```

`customAttributes` is a JSON string of at most 1000 characters. `"{}"` removes the claims. Users cannot set their own claims.

## 6. Lock down the rest

- **Services of your own:** the server has none, but an Angel3 service added in `lib/src/services/services.dart` is served at its path and over `/ws` without the rules or the ID tokens: anyone who can reach the server can use it. Check requests in its hooks.
- **HTTPS:** the server speaks plain HTTP. Put a reverse proxy with TLS, such as NGINX or Caddy, in front of it, so that tokens and passwords are not sent in the clear, and set `SENANGIN__AUTH__ISSUER` to its URL.
- **Network:** compose publishes the server on `127.0.0.1` only, and RethinkDB not at all. Keep it that way, and let the proxy reach the server. Do not publish RethinkDB's port 28015, or its web UI on 8080, to the network: they bypass Senangin.
- **CORS:** list in `SENANGIN__AUTH__ALLOWED_ORIGINS` only the origins of your own web apps.
- **Tables:** keep `AUTO_CREATE_TABLES` off, and list the tables in `SENANGIN__DATABASE__TABLES`, so that writes cannot create tables.

## 7. Manage keys and users

- **Revoke a user's tokens**, as after a stolen device: `accounts:update` with `{"localId": "<uid>", "validSince": "<now, in seconds>"}` and the admin key. The tokens issued before stop working at once, on every server process.
- **Disable a user:** `accounts:update` with `{"localId": "<uid>", "disableUser": true}`. It also revokes their tokens.
- **Rotate the admin key:** `SENANGIN_AUTH_ADMIN_KEYS` takes several keys, separated by commas. Add the new one, move your backends to it, then remove the old one.
- **Rotate the signing key:** `SENANGIN_AUTH_SIGNING_KEYS` takes several files, and the first one signs. Put a new key first, and keep the old one until the tokens it signed have expired (an hour), then remove it.

After changing `.env`, apply it with `up -d`.

## Checklist

- [ ] A signing key, an API key and an admin key are generated, and the secrets are kept out of git.
- [ ] `SENANGIN__AUTH__ENABLED=true`, and `SENANGIN__AUTH__SIGN_IN_METHODS` lists only the methods your app uses.
- [ ] `SENANGIN__DATABASE__DEFAULT_RULES=authenticated`, never `public`.
- [ ] Rules are saved, with a rule for every table you use, and checked with tokens of different users.
- [ ] RethinkDB has a strong password, and its ports are not published.
- [ ] Any service you added checks its requests.
- [ ] The server is behind HTTPS, and `SENANGIN__AUTH__ISSUER` is its URL.
- [ ] `SENANGIN__DATABASE__AUTO_CREATE_TABLES=false`, with the tables in `SENANGIN__DATABASE__TABLES`.
