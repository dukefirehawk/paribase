# Firebase-compatible APIs

Senangin serves two Firebase APIs with the same paths, request bodies and responses as Firebase. A client written against them works with Senangin once its base URL is changed:

| API | Firebase equivalent | Specification |
| --- | --- | --- |
| [Realtime Database REST API](#1-realtime-database-rest-api) | [Firebase Realtime Database REST API](https://firebase.google.com/docs/reference/rest/database) | [api-spec.md](api-spec.md) |
| [Auth API](#2-auth-api) | [Firebase Authentication REST API](https://firebase.google.com/docs/reference/rest/auth) (Identity Toolkit and Secure Token) | [auth-spec.md](auth-spec.md) |

This page lists what is supported. The specifications describe each call in full, and their **Differences from Firebase** sections list where Senangin behaves differently.

Both APIs are off by default. Turn them on in `config/` or with the environment overrides of [contrib/deployment](../packages/senangin_server/contrib/deployment/README.md#overriding-config):

| API | Setting | Override |
| --- | --- | --- |
| Realtime Database | `database.enabled: true` | `SENANGIN__DATABASE__ENABLED=true` |
| Auth | `auth.enabled: true`, with `api_keys`, `issuer` and `signing_keys` | `SENANGIN__AUTH__ENABLED=true`, … |

The examples use `http://localhost:3000` as the base URL.

## 1. Realtime Database REST API

Every path of the database ends in `.json`, as in Firebase: `https://<project>.firebaseio.com/users/alice.json` becomes `http://localhost:3000/users/alice.json`.

### 1.1 Methods

| Method | Firebase | Senangin | Notes |
| --- | --- | --- | --- |
| `GET` | Read | ✅ | |
| `PUT` | Write | ✅ | Not at the root (`405`) |
| `POST` | Push, with a generated push ID | ✅ | Push IDs are built like Firebase's and sort by time. Not at the root (`405`). |
| `PATCH` | Update children, including multi-path updates (`"a/b": …`) | ✅ | Not atomic across documents |
| `DELETE` | Remove | ✅ | Not at the root (`405`) |
| `X-HTTP-Method-Override` header or `x-http-method-override` query parameter | Method override | ✅ | |

### 1.2 Query parameters

| Parameter | Senangin | Notes |
| --- | --- | --- |
| `auth`, `access_token` | ✅ | An ID token of the [Auth API](#2-auth-api). `Authorization: Bearer <ID token>` works too. |
| `print=pretty`, `print=silent` | ✅ | |
| `shallow=true` | ✅ | |
| `orderBy` (`"$key"`, `"$value"`, `"<child path>"`) | ✅ | `"$priority"` is a `400` |
| `startAt`, `startAfter`, `endAt`, `endBefore`, `equalTo` | ✅ | |
| `limitToFirst`, `limitToLast` | ✅ | |
| `download=<name>` | ✅ | |
| `callback=<fn>` (JSONP) | ✅ | |
| `format=export` | Accepted | The same as without it, as there are no priorities |
| `timeout`, `writeSizeLimit` | Accepted, ignored | |

Queries don't need `.indexOn` rules.

```bash
curl -G 'http://localhost:3000/users.json' \
  --data-urlencode 'orderBy="name"' --data-urlencode 'limitToFirst=10'
```

### 1.3 Conditional requests

| Header | Senangin |
| --- | --- |
| `X-Firebase-ETag: true` on a request, `ETag` on the response | ✅ |
| `if-match: <etag>` on a `PUT` or `DELETE`, with `412` and the current value when it does not match | ✅ |
| `if-match: null_etag`, to write only if there is no value | ✅ |

### 1.4 Server values

| Value | Senangin |
| --- | --- |
| `{".sv": "timestamp"}` | ✅ |
| `{".sv": {"increment": n}}` | ✅ |

### 1.5 Streaming

`GET` with `Accept: text/event-stream` opens a server-sent events stream, as in Firebase:

| Event | Senangin |
| --- | --- |
| `put` | ✅ |
| `patch` | Not sent: every change is a `put` |
| `keep-alive` | ✅ |
| `cancel` | ✅ |
| `auth_revoked` | ✅ |

Query parameters are not supported on streams (`400`).

```bash
curl -N -H 'Accept: text/event-stream' 'http://localhost:3000/users.json'
```

### 1.6 Security rules

Rules are read and written at `/.settings/rules.json`, as in Firebase, with an admin key (`Authorization: Bearer <admin key>`) instead of a Firebase secret. Until rules are set, `database.default_rules` applies: `authenticated` (the default) or `public`.

| Rule feature | Senangin |
| --- | --- |
| `.read`, `.write`, `.validate` | ✅ |
| `$` wildcards | ✅ |
| `auth`, `auth.uid`, `auth.token.*` (including custom claims) | ✅ |
| `data`, `newData`, `root`, `now` | ✅ (`root` is not atomic with the write) |
| Snapshot methods (`child`, `parent`, `exists`, `val`, `hasChild`, …) and string methods | ✅ |
| `.matches()` | ✅, with Firebase's subset of regular expressions |
| `query.*` rules, `.indexOn` | ❌ |

See [api-spec.md, 8.2](api-spec.md#82-rules) for the supported subset.

### 1.7 Not supported

- Priorities (`.priority`, `orderBy="$priority"`)
- The Firebase Realtime Database SDKs' WebSocket protocol, so the Firebase database SDKs cannot connect. Use the REST API, or the [`senangin`](../packages/senangin/README.md) Dart client.
- Atomic multi-document writes: each document is written atomically, but a `PATCH` of several documents is not.
- Table keys (the first segment of a path) are limited to `[A-Za-z0-9_]`, up to 64 characters, and must not start with `_`.

## 2. Auth API

The paths are Firebase's, with the Google host as the first segment, which is what Firebase SDKs call in emulator mode:

```curl
POST http://localhost:3000/identitytoolkit.googleapis.com/v1/accounts:<method>?key=<API key>
POST http://localhost:3000/securetoken.googleapis.com/v1/token?key=<API key>
```

The API key must be one of `auth.api_keys`, sent as the `key` query parameter or the `X-Goog-Api-Key` header.

Firebase Auth SDKs connect through their emulator hook. For the web SDK:

```js
connectAuthEmulator(auth, 'http://localhost:3000', { disableWarnings: true });
```

For other platforms, use `useAuthEmulator(host, port)` or the platform's equivalent.

### 2.1 Identity Toolkit endpoints

| Endpoint | Firebase SDK calls | Senangin |
| --- | --- | --- |
| `accounts:signUp` | `createUserWithEmailAndPassword`, `signInAnonymously`, `linkWithCredential` (email and password) | ✅ |
| `accounts:signInWithPassword` | `signInWithEmailAndPassword` | ✅ |
| `accounts:signInWithCustomToken` | `signInWithCustomToken` | ✅ Tokens are signed with `auth.custom_token_keys`, not a Google service account |
| `accounts:lookup` | `reload`, getting the current user | ✅ |
| `accounts:update` | `updateProfile`, `updateEmail`, `updatePassword`, `applyActionCode`, `unlink` | ✅ |
| `accounts:delete` | `user.delete` | ✅ |
| `accounts:sendOobCode` | `sendPasswordResetEmail`, `sendEmailVerification`, `verifyBeforeUpdateEmail`, `sendSignInLinkToEmail` | ✅ |
| `accounts:resetPassword` | `confirmPasswordReset`, `verifyPasswordResetCode`, `checkActionCode` | ✅ |
| `accounts:signInWithEmailLink` | `signInWithEmailLink` | ✅ Linking an email link to a signed-in user is not supported yet |
| `accounts:signInWithIdp` | `signInWithCredential`, `linkWithCredential` (identity providers) | ✅ Google, GitHub and OpenID Connect providers |
| `accounts:createAuthUri` | `fetchSignInMethodsForEmail` | ✅ Always returns no methods, as with Firebase's email enumeration protection |

### 2.2 Secure Token endpoint

| Endpoint | Firebase SDK calls | Senangin |
| --- | --- | --- |
| `securetoken.googleapis.com/v1/token` (`grant_type=refresh_token`) | Refreshing the ID token (`getIdToken`) | ✅ |

### 2.3 Admin endpoints

With `Authorization: Bearer <admin key>`, where the key is one of `auth.admin_keys`, the endpoints above take a `localId` instead of an `idToken`. They are also served under Firebase's admin paths, `/identitytoolkit.googleapis.com/v1/projects/<project_id>/accounts:<method>`.

| Endpoint | Firebase Admin SDK equivalent | Senangin |
| --- | --- | --- |
| `accounts:signUp` | `createUser` | ✅ |
| `accounts:lookup` | `getUser`, `getUserByEmail`, `getUsers` | ✅ |
| `accounts:update` (including `disableUser`, `customAttributes`, `validSince`) | `updateUser`, `setCustomUserClaims`, `revokeRefreshTokens` | ✅ |
| `accounts:delete` | `deleteUser` | ✅ |
| `accounts:batchGet` | `listUsers` | ✅ |
| `accounts:sendOobCode` with `returnOobLink: true` | `generatePasswordResetLink`, `generateEmailVerificationLink`, `generateSignInWithEmailLink` | ✅ |

The Firebase Admin SDKs themselves cannot be used: in emulator mode they authenticate with `Bearer owner`, which Senangin refuses. Call these endpoints over REST with an admin key.

### 2.4 Tokens

- ID tokens have Firebase's claims (`sub`, `aud`, `iss`, `firebase.sign_in_provider`, `firebase.identities`, custom claims), but are signed with Senangin's keys, and their `iss` is `auth.issuer`.
- Firebase's `verifyIdToken` does not accept them. Verify them with Senangin's public keys at `GET /.well-known/jwks.json`.

### 2.5 Not supported

- `signInWithPopup` and `signInWithRedirect` of the web SDK, which need Firebase's hosted `/__/auth/handler` page. Senangin can run the redirect itself; see [auth-spec.md, 5.13](auth-spec.md#513-identity-providers).
- Identity providers other than Google, GitHub and OpenID Connect (Apple, Facebook, Twitter, Microsoft's non-OpenID flows, …), and SAML
- Phone sign-in and multi-factor authentication
- Tenants, session cookies, and user import and export
- reCAPTCHA and blocking functions

## 3. Senangin's own APIs

These have no Firebase equivalent:

| Path | What |
| --- | --- |
| `GET /.streams` (WebSocket) | Many database streams over one WebSocket, with Senangin's own protocol ([api-spec.md, 7.2](api-spec.md#72-streams-over-a-websocket)) |
| `GET /.well-known/jwks.json` | The public keys of the ID tokens |
| `/auth/action` | The page that the links in emails open: password reset, email verification, email sign-in |
| `/api/sample`, `/api/sample/:id` | An Angel3 REST service on the `sample` table |
| `/ws` | Angel3's WebSocket transport for the `/api/…` services |
