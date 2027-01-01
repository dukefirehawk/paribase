# PariBase Auth API Specification

Status: **Draft**. Phases A to E of the [implementation phases](#12-implementation-phases) are implemented in `paribase_server` (`lib/src/auth/`); the endpoints of later phases answer `OPERATION_NOT_ALLOWED`.

PariBase serves a self-hosted subset of the Firebase Authentication REST API: the [Identity Toolkit API](https://cloud.google.com/identity-platform/docs/reference/rest) (`identitytoolkit.googleapis.com/v1`) and the Secure Token API (`securetoken.googleapis.com/v1`). Firebase Auth client SDKs (web, Android, iOS, Flutter) can use it through their emulator hook, and other clients through plain REST. The ID tokens it issues are what the database API's rules check (see [8](#8-the-database-api)).

The request and response shapes below are written from Firebase's documentation and the behaviour of its SDKs. Before implementing an endpoint, check its shapes against the [Firebase Auth emulator](https://firebase.google.com/docs/emulator-suite/connect_auth) in `firebase-tools`, which serves the same API locally: it is the reference for field names, field types (several numbers are sent as strings) and error messages. Where PariBase cannot behave like Firebase, this document says so under [Differences from Firebase](#11-differences-from-firebase).

## 1. Overview

### 1.1 Routes

The API is served under two path prefixes, named after the Google hosts the SDKs call:

```
POST /identitytoolkit.googleapis.com/v1/accounts:<method>?key=<API key>
POST /securetoken.googleapis.com/v1/token?key=<API key>
GET  /.well-known/jwks.json
```

- An SDK connected with its emulator hook calls exactly these paths on the configured host.
  - **Web:** `connectAuthEmulator(auth, 'https://auth.example.com', {disableWarnings: true})`. Without `disableWarnings`, the web SDK shows a banner saying it runs against an emulator.
  - **Other platforms:** `useAuthEmulator(host, port)` or the platform's equivalent.

  This is an unofficial use of a hook meant for local development: an SDK release could change what it calls in emulator mode. Each SDK version PariBase supports is tested against it (see [10](#10-testing)).
- REST clients call the same paths with their own base URL.
- The routes are registered before the database API and the static files. They do not end in `.json`, so they do not collide with the database API.

### 1.2 Requests

- **Methods:** every endpoint is a `POST`, except the JWKS.
  - Identity Toolkit bodies are JSON.
  - The Secure Token body is `application/x-www-form-urlencoded`, as SDKs send it. A JSON body is accepted too.
- **Unknown fields** of a request body are ignored, as SDKs send fields that PariBase does not use, such as `clientType` and `recaptchaVersion`.
- **API key:** every request carries an API key, as the `key` query parameter or the `X-Goog-Api-Key` header. It must be one of `auth.api_keys` in `config/`.
  - The key identifies the project, so it is not a secret: it is built into client apps.
  - A missing or unknown key is a `400` with the message `API key not valid. Please pass a valid API key.`
- **Browsers:** CORS is answered for the origins of `auth.allowed_origins`, as the web SDK calls from the browser. The preflight allows `POST`, `Content-Type`, `X-Goog-Api-Key`, `X-Client-Version` and `X-Firebase-gmpid`.

### 1.3 Errors

Errors have Google's format, and SDKs map their `message` to their own error codes, so the messages must be exact:

```json
{
  "error": {
    "code": 400,
    "message": "EMAIL_EXISTS",
    "errors": [{"message": "EMAIL_EXISTS", "domain": "global", "reason": "invalid"}]
  }
}
```

| Message | Status | When |
|---|---|---|
| `INVALID_EMAIL` | 400 | The email is not an email address |
| `MISSING_EMAIL`, `MISSING_PASSWORD` | 400 | A required field is missing |
| `EMAIL_EXISTS` | 400 | Sign-up, or a change of email, to an email that has an account |
| `WEAK_PASSWORD : Password should be at least 6 characters` | 400 | A password shorter than `auth.password_min_length` (the number follows the setting) |
| `INVALID_LOGIN_CREDENTIALS` | 400 | Wrong email or password. It is never `EMAIL_NOT_FOUND` or `INVALID_PASSWORD`, so that sign-in does not tell which emails have accounts. |
| `USER_DISABLED` | 400 | The account is disabled |
| `INVALID_ID_TOKEN` | 400 | An `idToken` that is not valid, or was revoked |
| `TOKEN_EXPIRED` | 400 | A token that has expired, or a refresh token revoked by a change of password |
| `USER_NOT_FOUND` | 400 | The account of a token was deleted |
| `INVALID_REFRESH_TOKEN`, `MISSING_REFRESH_TOKEN`, `INVALID_GRANT_TYPE` | 400 | Secure Token errors |
| `INVALID_CUSTOM_TOKEN`, `CREDENTIAL_MISMATCH` | 400 | A custom token that is not valid, or is signed by an unknown key |
| `MISSING_ID_TOKEN` | 400 | A call that needs an `idToken` without one |
| `INSUFFICIENT_PERMISSION` | 403 | An admin call, admin path or admin field without an admin key |
| `Request had invalid authentication credentials.` | 401 | An `Authorization` header that is not an admin key |
| `MISSING_LOCAL_ID`, `INVALID_LOCAL_ID`, `DUPLICATE_LOCAL_ID` | 400 | Admin calls of a missing, invalid or taken uid |
| `INVALID_CLAIMS`, `FORBIDDEN_CLAIM : <name>`, `CLAIMS_TOO_LARGE` | 400 | Invalid `customAttributes` |
| `EMAIL_NOT_FOUND` | 400 | Of admin calls only, which may tell which emails have accounts |
| `INVALID_MAX_RESULTS` | 400 | A `batchGet` of a `maxResults` that is not 1 to 1000 |
| `INVALID_PROVIDER_ID` | 400 | A provider that `auth.providers` does not have |
| `INVALID_IDP_RESPONSE : <detail>` | 400 | A credential or redirect of a provider that cannot be used |
| `MISSING_OR_INVALID_NONCE` | 400 | An ID token whose nonce is not the one given |
| `FEDERATED_USER_ID_ALREADY_LINKED` | 400 | Linking an identity that another user has |
| `PROVIDER_ALREADY_LINKED` | 400 | Linking an email and password to a user that has a password |
| `INVALID_OOB_CODE`, `EXPIRED_OOB_CODE` | 400 | An email action code that is not valid, was used, is stale, or has expired |
| `INVALID_REQ_TYPE` | 400 | A `sendOobCode` of an unknown `requestType` |
| `MISSING_CONTINUE_URI` | 400 | An `EMAIL_SIGNIN` without a `continueUrl` |
| `UNAUTHORIZED_DOMAIN : Domain not allowlisted by project` | 400 | A `continueUrl` that is not of an allowed origin |
| `OPERATION_NOT_ALLOWED` | 400 | A sign-in method that `auth.sign_in_methods` does not enable |
| `TOO_MANY_ATTEMPTS_TRY_LATER` | 400 | A [rate limit](#9-security) was reached |
| `INTERNAL_ERROR` | 500 | Unexpected error |

## 2. Users

### 2.1 Accounts

A user has:
- `localId`: the uid, 28 random characters of `[A-Za-z0-9]`, like Firebase's;
- an optional email and password;
- a profile (`displayName`, `photoUrl`);
- `emailVerified`, `disabled`, custom claims;
- timestamps.

An account is one of:

| Kind | Made by | `sign_in_provider` |
|---|---|---|
| Email and password | `accounts:signUp` with `email` and `password` | `password` |
| Anonymous | `accounts:signUp` without `email` | `anonymous` |
| Custom | `accounts:signInWithCustomToken`, for a uid that has no account yet | `custom` |

An anonymous account becomes an email account when it is given an email and password. Its uid does not change. The SDKs do this with `accounts:signUp` and the user's `idToken` (see [5.1](#51-accountssignup)); `accounts:update` with both an email and a password does the same.

### 2.2 Emails

- **Stored form:** emails are compared and stored lower-cased and trimmed.
- **Uniqueness:** an email belongs to at most one account, which [4](#4-storage) makes atomic.

### 2.3 Passwords

- **Hashing:** passwords are hashed with Argon2id. PariBase uses OWASP's minimum parameters, 19 MiB of memory, 2 iterations and 1 lane, and the `auth.password_hash` setting can raise them.
- **Format:** the hash is stored as a PHC string (`$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>`), so that its parameters can be raised later. A password is hashed again with the current parameters when it signs in with older ones.
- **Rules:** passwords must have at least `auth.password_min_length` characters (default 6, as Firebase), and at most 4096 bytes.

## 3. Tokens

### 3.1 ID tokens

An ID token is a JWT signed with RS256, with a `kid` header, valid for `auth.id_token_lifetime_seconds` (default 3600):

```json
{
  "iss": "<auth.issuer>",
  "aud": "<auth.project_id>",
  "sub": "<uid>",
  "user_id": "<uid>",
  "auth_time": 1700000000,
  "iat": 1700000000,
  "exp": 1700003600,
  "email": "alice@example.com",
  "email_verified": false,
  "name": "Alice",
  "picture": "https://…",
  "firebase": {
    "identities": {"email": ["alice@example.com"]},
    "sign_in_provider": "password"
  },
  "role": "editor"
}
```

- **Claims of the user:** `email`, `email_verified`, `name` and `picture` are present when the user has them.
- **Custom claims** (`role` above) are copied to the top level, as Firebase does. They must not use the names of the standard claims.
- **`auth_time`** is when the user signed in. `iat` is when this token was issued: a refresh gives a new `iat` and the same `auth_time`.
- **`iss`** is `auth.issuer`, the public URL of the server. It is not Firebase's `https://securetoken.google.com/<project>`, as the tokens are not Google's. Client SDKs read the claims of ID tokens but do not check `iss` or the signature. Servers verify the tokens with PariBase's keys.
- **Signing keys** are RSA keys of at least 2048 bits, read from files of private JSON Web Keys named by `auth.signing_keys`. `dart bin/keys.dart` makes them.
  - The first key signs, and all of them are published at `/.well-known/jwks.json`, so that a key can be rotated: add the new key first, and remove the old one once the tokens it signed have expired.
  - `angel3_oidc_server`'s `OpenIdSigningKey` signs, with RSA blinding against timing attacks. `jose_plus` verifies.

### 3.2 Refresh tokens

- **Form:** a refresh token is 32 random bytes, base64url-encoded. Only its SHA-256 is stored, with its uid and creation time (see [4](#4-storage)).
- **Lifetime:** it does not expire, but it is revoked:
  - when the user changes their password or email, or is disabled or deleted;
  - when an admin revokes the user's tokens.
- **Rotation:** as in Firebase, a refresh returns the same refresh token. Rotating it on each refresh, and treating the reuse of an old one as theft, is left for later.

### 3.3 Revocation

Each user has `validSince`, in seconds since the epoch. Changing the password or the email, or revoking the user's tokens, sets it to the current time, and adds one to the user's `revocations`. Tokens carry the `revocations` of when they were issued (ID tokens as `firebase.revocations`, left out while it is 0), as seconds alone would leave the tokens issued in the second of the revocation valid. Then:

- refresh tokens created before `validSince`, or with fewer `revocations` than the user, are rejected with `TOKEN_EXPIRED`;
- ID tokens whose `iat` is before `validSince`, or with fewer `revocations` than the user, are rejected wherever PariBase verifies them (`INVALID_ID_TOKEN` here, `401` in the database API);
- a request that checked its token, code or password before the revocation, and writes after it, changes nothing.

A `validSince` that an admin sets to a time in the past (more than 5 seconds ago) leaves `revocations` as it is, so that the ID and refresh tokens issued after that time go on working.

The response that changes the password gives the client new tokens, so it stays signed in.

### 3.4 Custom tokens

A custom token lets an app's own backend sign users in, for users that the backend authenticates itself. The flow:

1. The backend signs a JWT.
2. The client sends it to `accounts:signInWithCustomToken`.
3. The client gets ID and refresh tokens, as with any other sign-in.

```json
{
  "iss": "<backend id>",
  "sub": "<backend id>",
  "aud": "https://identitytoolkit.googleapis.com/google.identity.identitytoolkit.v1.IdentityToolkit",
  "uid": "<uid, up to 128 characters>",
  "claims": {"role": "editor"},
  "iat": 1700000000,
  "exp": 1700000300
}
```

- **Signing:** Firebase's custom tokens are signed by a Google service account. PariBase accepts tokens signed by the keys of `auth.custom_token_keys`: either an HS256 secret of at least 32 bytes, or the public key of an RS256 key pair (a file of a public JSON Web Key), each named by the `iss` it is for.
  - An RS256 key lets the backend sign without PariBase being able to: prefer it whenever the backend is a separate service.
  - An HS256 secret is shared, so anyone who can verify tokens with it can also make them.
- **Lifetime:** the token is valid for at most one hour (`exp - iat <= 3600`).
- **Claims:** `claims` become the user's custom claims for the tokens of this sign-in.
- **New users:** a uid that has no account gets one.
- **`dart bin/token.dart --uid alice [--claim role=editor]`** mints a custom token with a key of `config/`, for development and scripts.

## 4. Storage

The users are stored in RethinkDB, in tables whose names start with `_`. The database API does not serve those tables (its table keys must not start with `_`), and its streams do not follow them.

| Table | Primary key | Holds |
|---|---|---|
| `_auth_users` | `id`: the uid | `email`, `passwordHash`, `displayName`, `photoUrl`, `emailVerified`, `disabled`, `customClaims`, `provider`, `validSince`, `revocations`, `createdAt`, `lastLoginAt`, `lastRefreshAt`, `passwordUpdatedAt` |
| `_auth_emails` | `id`: the stored form of the email | `uid` |
| `_auth_refresh_tokens` | `id`: the SHA-256 of the token, in hex | `uid`, `createdAt`, `authTime`, `signInProvider`, and `claims`: the custom claims of the custom token of the sign-in |
| `_auth_rate_limits` | `id`: `<limit>:<key>:<window>` | `count`, `expiresAt`. A hit increments its window's count atomically, with `get(id).replace(…)`; windows that have ended are deleted now and then. |
| `_auth_identities` | `id`: `<providerId>:<rawId>` | `uid` |
| `_auth_idp_sessions` | `id`: the SHA-256 of the session id, in hex | `providerId`, `state`, `nonce`, `codeVerifier`, `redirectUri`, `expiresAt` |
| `_auth_oob_codes` | `id`: the SHA-256 of the code, in hex | `uid`, `email`, `requestType`, `newEmail`, `expiresAt` |

- **Unique emails:** RethinkDB has no unique secondary indexes, so `_auth_emails` makes emails unique through its primary key.
  - **Sign-up** inserts the email first. A duplicate primary key there is `EMAIL_EXISTS`, atomically, whatever other requests do at the same time. The user is inserted next. If that fails, the email is deleted again.
  - **A change of email** inserts the new email, updates the user, then deletes the old email.
- **Indexes:** a secondary index on `uid` in `_auth_refresh_tokens` lets a user's tokens be deleted together.
- **Creation:** `dart bin/migrate.dart up` creates the tables. Unlike the database API's tables, they are never created automatically.

## 5. Endpoints

Each endpoint below is under `/identitytoolkit.googleapis.com/v1/`, except [5.10](#510-securetoken-token). Timestamps are as the Firebase emulator returns them; several are strings of milliseconds.

The token fields of a sign-in response are named the *tokens* below:

```json
{"idToken": "…", "refreshToken": "…", "expiresIn": "3600", "localId": "<uid>"}
```

They are returned when the request has `returnSecureToken: true`, which SDKs always send.

### 5.1 `accounts:signUp`

| Body | Effect | Response |
|---|---|---|
| `{email, password, displayName?, returnSecureToken}` | Creates an email account | `{kind, email, displayName?, …tokens}` |
| `{returnSecureToken}` | Creates an anonymous account | `{kind, …tokens}` |
| `{idToken, email, password, returnSecureToken}` | Links an email and password to the user of `idToken`, as SDKs link an anonymous user (`linkWithCredential`) | `{kind, localId, email, …tokens}` |

The errors are `INVALID_EMAIL`, `MISSING_PASSWORD`, `WEAK_PASSWORD : …`, `EMAIL_EXISTS` and `OPERATION_NOT_ALLOWED`.

### 5.2 `accounts:signInWithPassword`

The body is `{email, password, returnSecureToken}`.

- **Response:** `{kind, email, displayName, registered: true, …tokens}`.
- **On sign-in:** it sets `lastLoginAt`, and rehashes the password if its hash parameters are old.
- **Errors:** `INVALID_LOGIN_CREDENTIALS` and `USER_DISABLED`.
- **Timing:** an email without an account is answered after hashing the password anyway, so that the time taken does not tell whether the email has an account.

### 5.3 `accounts:signInWithCustomToken`

The body is `{token, returnSecureToken}`, where `token` is a [custom token](#34-custom-tokens).

- **Response:** `{kind, isNewUser, …tokens}`.
- **Errors:** `INVALID_CUSTOM_TOKEN`, `CREDENTIAL_MISMATCH` and `USER_DISABLED`.

### 5.4 `accounts:lookup`

The body is `{idToken}`. The response is:

```json
{
  "kind": "identitytoolkit#GetAccountInfoResponse",
  "users": [{
    "localId": "<uid>",
    "email": "alice@example.com",
    "emailVerified": false,
    "displayName": "Alice",
    "photoUrl": "https://…",
    "providerUserInfo": [{"providerId": "password", "email": "alice@example.com",
                          "federatedId": "alice@example.com", "rawId": "alice@example.com"}],
    "passwordUpdatedAt": 1700000000000,
    "validSince": "1700000000",
    "disabled": false,
    "lastLoginAt": "1700000000000",
    "createdAt": "1700000000000",
    "lastRefreshAt": "2026-11-28T00:00:00.000Z",
    "customAttributes": "{\"role\":\"editor\"}"
  }]
}
```

`customAttributes` is a JSON string, as in Firebase. The password hash is never returned.

### 5.5 `accounts:update`

The body is `{idToken, …changes, returnSecureToken}`:

| Change | Effect |
|---|---|
| `email` | Changes the email: `EMAIL_EXISTS` if another account has it. Sets `emailVerified` to `false`, and `validSince`. |
| `password` | Changes the password, and sets `validSince` |
| `displayName`, `photoUrl` | Changes the profile |
| `deleteAttribute: ["DISPLAY_NAME", "PHOTO_URL"]` | Removes those from the profile |
| `email` and `password`, on an anonymous account | Links it: it becomes an email account with the same uid |
| `oobCode`, without `idToken` | Applies an email verification or email change code (see [5.8](#58-accountssendoobcode)) |

The response is the updated profile, as in `accounts:lookup`, and new tokens if `returnSecureToken` is set. They are needed after a change of password or email, which revokes the old ones.

### 5.6 `accounts:delete`

The body is `{idToken}`. It deletes the account, its email, its refresh tokens and its codes, and responds `{kind}`.

The user's data in the database API is not deleted: that is the app's to do, as in Firebase.

### 5.7 `accounts:createAuthUri`

The body is `{identifier, continueUri}`. The response is `{kind, registered: false, signinMethods: [], sessionId}`, whether the email has an account or not, so that the endpoint does not tell which emails have accounts. Firebase answers the same with email enumeration protection on, which is its default for new projects.

### 5.8 `accounts:sendOobCode`

| `requestType` | Body | Sends |
|---|---|---|
| `PASSWORD_RESET` | `{requestType, email}` | A link to reset the password |
| `VERIFY_EMAIL` | `{requestType, idToken}` | A link to verify the user's email |
| `VERIFY_AND_CHANGE_EMAIL` | `{requestType, idToken, newEmail}` | A link, to the new email, that changes the email once followed |
| `EMAIL_SIGNIN` | `{requestType, email, continueUrl}` | A link to sign in without a password |

**Response.** The endpoint always responds `{kind, email}`, whether the email has an account or not.
- **Who gets an email:** none is sent for an email without an account, except for `EMAIL_SIGNIN`, whose sign-in creates one.
- **`PASSWORD_RESET`** is sent only to accounts that sign in with a password.
- **`VERIFY_AND_CHANGE_EMAIL`** to an email that another account has is `EMAIL_EXISTS`, as its user is signed in.
- **Sending:** emails are sent in the background, so that the response takes about as long whether an email is sent or not. A failure to send is logged.
- **Rate limits:** `sendOobCode` is limited by IP (`send_oob_code_per_ip_per_hour`) and by email (`send_oob_code_per_email_per_hour`).

**`continueUrl`**, of any request type, must be of an allowed origin: one of `auth.allowed_origins`, or the issuer's or the action page's. Any other is `UNAUTHORIZED_DOMAIN`, so that links cannot send users anywhere.

**Codes.**
- **Form:** 32 random bytes, base64url-encoded. Only their SHA-256 is stored.
- **Validity:** a code is valid for `auth.email.code_lifetime_minutes` (default 60), and can be used once: using it deletes it, atomically.
- **Staleness:** a code is refused (`INVALID_OOB_CODE`) when it no longer fits its user:
  - the user's email is no longer the one it was sent for;
  - for a password reset, the password or email changed after it was sent, which also makes a reset revoke the other reset codes.
- **The link** is `<auth.email.action_url>?mode=<resetPassword|verifyEmail|verifyAndChangeEmail|signIn>&oobCode=<code>&apiKey=<key>&continueUrl=<url>`.
- **Action page:** `action_url` is the app's own page, which completes the action with the SDK or the calls below. PariBase also serves a minimal page at `/auth/action` (the default `action_url`), rendered from `views/auth/action.jael`. By the mode of its link:
  - **`resetPassword`:** it asks for a new password, and sets it with a form `POST` to itself.
  - **`verifyEmail`** and **`verifyAndChangeEmail`:** it applies the code.
  - **`signIn`:** it redirects (`303`) to the `continueUrl`, with the parameters of the link, which the app gives to `signInWithEmailLink`.

  Because the code is in its URL, the page is sent with `Cache-Control: no-store`, `Referrer-Policy: no-referrer`, `X-Frame-Options: DENY` and a strict `Content-Security-Policy`.

**Sending.** Emails are sent by SMTP, with the settings of `auth.email`. Their HTML is rendered from `views/auth/email.jael`, and each also has a plain-text part. With `auth.email.transport: log`, they are written to the log instead, for development.

### 5.9 Completing email actions

| Endpoint | Body | Effect | Response |
|---|---|---|---|
| `accounts:resetPassword` | `{oobCode}` | Checks a code of any type, without using it, as the SDKs' `checkActionCode` and `verifyPasswordResetCode` do | `{kind, email, requestType, newEmail?}` |
| `accounts:resetPassword` | `{oobCode, newPassword}` | Sets the password, uses the code, verifies the email, sets `validSince` and revokes the refresh tokens. An account whose email was never verified also loses its identity providers, as whoever made it may not have the email; its user links them again. | `{kind, email, requestType: "PASSWORD_RESET"}` |
| `accounts:update` | `{oobCode}` | Verifies the email, or changes it (which sets `validSince` and revokes the refresh tokens), and uses the code | `{kind, localId, email, emailVerified: true}` |
| `accounts:signInWithEmailLink` | `{email, oobCode}` | Signs in, creating the account if there is none, with `emailVerified: true`. The email must be the one the link was sent to. An account whose email was never verified loses its password, identity providers and sessions, as whoever made it may not have the email. | `{kind, localId, email, isNewUser, …tokens}`, with the tokens always, as the SDKs do not send `returnSecureToken` |

An account made by an email link has an email and no password, and its provider is `password`, as in Firebase. Linking an email link to a signed-in user (`signInWithEmailLink` with an `idToken`) is not supported yet: it is `OPERATION_NOT_ALLOWED`.

The errors are `INVALID_OOB_CODE` and `EXPIRED_OOB_CODE`. A code that resets the password or changes the email is `INVALID_OOB_CODE` once the user's tokens were revoked after it was made, as by a change of password.

### 5.10 `securetoken…/v1/token`

The body is `grant_type=refresh_token&refresh_token=<token>`, and it returns a new ID token. Unlike the rest of the API, the response is in snake_case:

```json
{
  "access_token": "<ID token>",
  "expires_in": "3600",
  "token_type": "Bearer",
  "refresh_token": "<the same refresh token>",
  "id_token": "<ID token>",
  "user_id": "<uid>",
  "project_id": "<auth.project_id>"
}
```

It sets `lastRefreshAt`. The errors are `MISSING_REFRESH_TOKEN`, `INVALID_GRANT_TYPE`, `INVALID_REFRESH_TOKEN`, `TOKEN_EXPIRED`, `USER_DISABLED` and `USER_NOT_FOUND`.

### 5.11 Calls the SDKs may also make

Recent SDKs may call endpoints beyond these, depending on their version and the flow. Examples:
- the project's configuration (`GET /identitytoolkit.googleapis.com/v1/projects`), for its authorized domains;
- `v2/passwordPolicy`;
- `v2/recaptchaConfig`.

Which ones each supported SDK makes in emulator mode is found by the tests of [10](#10-testing). The Firebase JS SDK 13.5.1 makes none of them in the flows of phase A. Any found later is answered with what lets the SDK go on:
- a configuration listing `auth.allowed_origins`' hosts;
- the policy of `auth.password_min_length`;
- reCAPTCHA off.

### 5.12 Admin endpoints

An admin request carries `Authorization: Bearer <admin key>`, where the admin key is one of `auth.admin_keys`. Admin keys are random strings of at least 32 bytes, kept out of client apps, for an app's backend.
- **API key:** an admin request needs none.
- **Other credentials:** an `Authorization` header that is not an admin key is a `401` (`Request had invalid authentication credentials.`, status `UNAUTHENTICATED`).
- **Limits:** admin requests are not rate limited, and not limited by `auth.sign_in_methods`.

With an admin key, endpoints name users by `localId`, without the user's token:

| Endpoint | Admin body | Effect | Response |
|---|---|---|---|
| `accounts:signUp` | `{localId?, email?, password?, displayName?, photoUrl?, emailVerified?, disabled?}` | Creates a user, without signing it in. `DUPLICATE_LOCAL_ID` if the uid is taken, `EMAIL_EXISTS` if the email is. | `{kind, localId, email?, displayName?}` |
| `accounts:lookup` | `{localId: [<uid>, …], email: [<email>, …]}`, up to 100 of each | Reads users. Users that do not exist are left out. | `{kind, users?}`, as [5.4](#54-accountslookup) |
| `accounts:update` | `{localId, …}`, with the fields of [5.5](#55-accountsupdate) and those below | Changes a user. It signs no one in, so it returns no tokens. | As [5.5](#55-accountsupdate), with `disabled` and `customAttributes` |
| `accounts:delete` | `{localId}` | Deletes a user | `{kind}` |
| `accounts:batchGet` | `{maxResults?, nextPageToken?}`, in the body or, with a `GET`, the query | Lists users in the order of their uids, `maxResults` (default and most 1000) at a time. `nextPageToken` is the last uid of a full page. | `{kind, users, nextPageToken?}` |
| `accounts:sendOobCode` | `{requestType, email, newEmail?, continueUrl?, returnOobLink: true}` | Makes the link of a code for the user of `email` (`EMAIL_NOT_FOUND` without one), and returns it rather than sending it, as the Admin SDKs' `generatePasswordResetLink`, `generateEmailVerificationLink` and `generateSignInWithEmailLink` do. Email settings are not needed. | `{kind, email, oobLink}` |

The fields of `accounts:update` that only admin requests can have (`INSUFFICIENT_PERMISSION`, `403`, for others):

| Field | Effect |
|---|---|
| `disableUser` | Disables (`true`) or enables a user. Disabling also sets `validSince` and revokes the refresh tokens, so that the user's ID tokens stop working at once. |
| `customAttributes` | Sets the custom claims, as a JSON string of an object, of at most 1000 characters (`CLAIMS_TOO_LARGE`). They cannot have the names of the ID token's own claims (`FORBIDDEN_CLAIM : <name>`). `"{}"` removes them. |
| `validSince` | Revokes the ID and refresh tokens issued before it, in seconds since the epoch |
| `emailVerified` | Sets whether the email is verified |

Custom claims set this way are in the ID tokens issued from the next refresh, as in Firebase.

**Paths.** Each endpoint is also served under Firebase's admin paths, which name the project: `/identitytoolkit.googleapis.com/v1/projects/<project_id>/accounts:<method>`. These paths need an admin key, and another project's is a `404`.

**The Firebase Admin SDKs** cannot be used. Pointed at an emulator, they authenticate with a fixed `Bearer owner`, which PariBase does not accept. A backend calls these endpoints with its admin key instead.

### 5.13 Identity providers

Users can sign in with the identity providers of `auth.providers`:

| Id | Provider | Credential |
|---|---|---|
| `google.com` | Google, an OpenID Connect provider (issuer `https://accounts.google.com`) | An ID token |
| `github.com` | GitHub, an OAuth 2.0 provider whose users are read from its API. `web_url` and `api_url` name a GitHub Enterprise server. | An access token |
| `oidc.<name>` | Any OpenID Connect provider, of its `issuer`, whose discovery document names its endpoints and keys | An ID token |

A provider is enabled by being configured: `auth.sign_in_methods` does not list them.

**ID tokens** of OpenID providers are checked against the provider's keys, which are read from its discovery document and kept for an hour, after which a key that the provider withdrew is no longer accepted. While the provider cannot be reached, they are kept for 6 hours more, and tried again once a minute. An unknown `kid` reads them again, at most once a minute.
- **Algorithms:** RS256 or ES256.
- **Issuer and audience:** the `iss` must be the issuer, and the `aud` one of the `client_id` and `client_ids` of the provider. Those of the Android and iOS apps of Google are accepted too.
- **Times:** the token must not have expired, nor have been issued in the future.
- **Nonce:** when a nonce is given, it must match the token's (`MISSING_OR_INVALID_NONCE`).

**GitHub's** access tokens do not name the app they were issued to, so the server asks GitHub, with the provider's client secret, and refuses those of other apps. Without a client secret, they are all refused. The user is read from `/user`. Its email is its primary email, if GitHub has verified it, from `/user/emails`, which needs the `user:email` scope.

#### Signing in with a credential

`accounts:signInWithIdp` with a `postBody` of the credential, as the SDKs' `signInWithCredential` sends it:

```json
{"postBody": "id_token=<ID token>&providerId=google.com", "requestUri": "http://localhost",
 "returnSecureToken": true, "returnIdpCredential": true}
```

The `postBody` has `id_token` (OpenID providers), or `access_token` (GitHub), with `providerId`, and optionally `nonce`.

#### Signing in with a redirect

The server can run the redirect itself, for clients without the provider's SDK, with PKCE (S256), a `state` and an OpenID nonce:

1. `accounts:createAuthUri` with `{providerId, continueUri, oauthScope?}` returns `{kind, authUri, providerId, sessionId}`.
   - `continueUri` is where the provider sends the user back, so it must be registered with the provider, and be of an allowed origin (`UNAUTHORIZED_DOMAIN` otherwise).
   - The session can be used for 10 minutes. It is kept in `_auth_idp_sessions`, from which expired ones are deleted now and then.
2. The client sends the user to `authUri`.
3. The provider sends the user back to `continueUri?code=…&state=…`.
4. `accounts:signInWithIdp` with `{requestUri: <that URL>, sessionId, returnSecureToken: true}`. The server checks the state and the `requestUri`, uses the session once, and exchanges the code, with the client secret and the PKCE verifier.

The web SDK's `signInWithPopup` and `signInWithRedirect` are not supported: they need Firebase's hosted sign-in page (`/__/auth/handler`).

#### Accounts

A provider's account is an **identity** of a user, of the provider's id and its id of the user (`sub`, or GitHub's numeric id). Identities are kept in the user's `identities`, and in `_auth_identities`, keyed by `<providerId>:<rawId>`. This makes an identity belong to one user at most, atomically.

| Case | Result |
|---|---|
| The identity is linked to a user | That user is signed in. `USER_DISABLED` if it is disabled. |
| It is not, and `idToken` names a signed-in user | It is linked to that user (see below) |
| It is not, and the provider's verified email is another account's | `needConfirmation: true`, without tokens: the SDKs throw `account-exists-with-different-credential` |
| Otherwise | A new user is made of it (`isNewUser: true`). It has the provider's email only if the provider verified it, so that no one can take an email they do not own. |

**No linking by email.** Accounts are not linked by email alone, as Firebase does not for the providers it does not trust. Linking a provider to an account that someone made with the same email, but never verified, would give that person the account. The user signs in to the account first, then links the provider.

**Linking:** `signInWithIdp` with an `idToken`, as `linkWithCredential` sends it.
- `FEDERATED_USER_ID_ALREADY_LINKED` if another user has the identity.
- `PROVIDER_ALREADY_LINKED` if the user has another identity of the provider.
- An anonymous user given an identity is anonymous no more.

**Unlinking:** `accounts:update` with `deleteProvider: [<providerId>, …]`, as `unlink` sends it. It can unlink `password` too.

**The response** has `kind`, `providerId`, `federatedId`, `localId`, `email`, `emailVerified`, `displayName`, `fullName`, `firstName`, `lastName`, `photoUrl`, `rawUserInfo` (what the provider returned, as JSON), `isNewUser`, and the tokens, always, as Firebase. With `returnIdpCredential`, it also has `oauthIdToken` and `oauthAccessToken`.

**Tokens and lookups:**
- The ID tokens of a provider's sign-in have `firebase.sign_in_provider: "<providerId>"`.
- Their `firebase.identities` list the user's identities.
- `accounts:lookup` lists them in `providerUserInfo`.

## 6. Configuration

The `auth` section of `config/*.yaml`:

```yaml
auth:
  enabled: false
  project_id: paribase
  # The public URL of the server: the `iss` of ID tokens.
  issuer: http://localhost:3000
  api_keys: ["<random key>"]
  # Origins allowed by CORS.
  allowed_origins: ["http://localhost:5173"]
  # Files of private JSON Web Keys, as bin/keys.dart makes them. The first one signs.
  signing_keys: ["config/keys/auth-20261129-AbCd.json"]
  id_token_lifetime_seconds: 3600
  # password, anonymous, custom_token, email_link
  sign_in_methods: [password, anonymous]
  password_min_length: 6
  password_hash: {memory_kib: 19456, iterations: 2, parallelism: 1}
  # Keys of custom tokens, by their `iss`.
  custom_token_keys:
    backend: {hs256_secret: "<secret>"}
    # other-service: {rs256_public_jwk: "config/keys/other-service.public.json"}
  admin_keys: ["<random key>"]
  email:
    transport: smtp           # smtp, or log for development
    action_url: https://auth.example.com/auth/action   # default: <issuer>/auth/action
    from: "PariBase <no-reply@example.com>"
    code_lifetime_minutes: 60
    smtp: {host: localhost, port: 587, ssl: false, allow_insecure: false, username: "", password: ""}
  rate_limits:
    sign_in_per_ip_per_minute: 20
    sign_up_per_ip_per_hour: 20
    failed_sign_ins_per_email_per_hour: 10
    send_oob_code_per_email_per_hour: 5
    send_oob_code_per_ip_per_hour: 20
    # Behind a proxy, take the client's IP from X-Forwarded-For.
    trust_x_forwarded_for: false
    # How many proxies are in front of the server. Each adds the IP it was
    # called from to the end of X-Forwarded-For, so the client's is this many
    # from the end: what is before it can be forged.
    trusted_proxies: 1
  # Refuse requests that did not come over HTTPS. Default: true in production.
  require_https: true
```

- **Secrets:** API keys and allowed origins can be in the repository. Signing keys, custom token secrets, admin keys and SMTP passwords cannot. They are read from files or from environment variables (`PARIBASE_AUTH_ADMIN_KEYS`, …) that override `config/`.
- **`dart bin/keys.dart`** generates a signing key into `config/keys/`, which `.gitignore` keeps out of the repository, and prints a new API key and admin key.
- **Environment variables:** `PARIBASE_AUTH_SIGNING_KEYS` and `PARIBASE_AUTH_ADMIN_KEYS`, lists separated by commas, override `signing_keys` and `admin_keys`. `PARIBASE_AUTH_SMTP_PASSWORD` overrides the SMTP password.
- **Availability:** with `enabled: false`, the routes are not served.

## 7. Request handling

Every endpoint goes through the same steps:

1. Check the API key, and answer CORS.
2. Apply the rate limits of the endpoint.
3. Parse the body, ignoring unknown fields.
4. Verify the token of the request (ID, refresh, custom or admin), and load its user.
5. Check that the sign-in method is enabled and the user is not disabled.
6. Make the change, atomically where [4](#4-storage) says how.
7. Respond, with tokens issued from the user as now stored.

Tokens, passwords, codes and request bodies are never logged.

## 8. The database API

The database API's [authentication](api-spec.md#8-authentication-and-rules) checks the ID tokens of this API. Its sections 8.1 and 8.2 are the reference for how; in short:

- **Where the token comes from:** the `auth` query parameter, as in Firebase, or `Authorization: Bearer <ID token>`.
- **Verification:**
  - the signature, with the keys of `auth.signing_keys`;
  - `iss` must be `auth.issuer` and `aud` `auth.project_id`;
  - `exp`;
  - `iat` must not be before the user's `validSince`, nor `firebase.revocations` lower than the user's `revocations`.

  The users' `validSince` and `revocations` are cached, and the cache follows `_auth_users`' changefeed, so that a revocation reaches every server process.
- **The rules' `auth`**, as in the Firebase Realtime Database:

  ```json
  {"uid": "<sub>", "provider": "<firebase.sign_in_provider>", "token": {<every claim>}}
  ```

  A rule reads the email as `auth.token.email`, and a custom claim as `auth.token.role`, as in Firebase, so that rules written for Firebase work unchanged.
- **Admin requests:** an admin key as `Authorization: Bearer <admin key>` makes a database request an admin request, which the rules do not limit. This is how the rules at `/.settings/rules.json` are read and written.
- **Streams:** a stream's `auth_revoked` event is sent when its ID token expires, or is revoked.

## 9. Security

- **HTTPS:** passwords, refresh tokens and codes travel in request bodies, so the server is served over HTTPS, or behind a proxy that is. With `auth.enabled`, a request that did not come over HTTPS, as the proxy's `X-Forwarded-Proto` tells, is refused in production.
- **Rate limits:** sign-in, sign-up and `sendOobCode` are limited by IP and by email, with `angel3_security`'s rate limiter, answering `TOO_MANY_ATTEMPTS_TRY_LATER`.
  - The limits are kept in RethinkDB, so that they hold across server processes.
  - Several failed sign-ins of one email lock its password sign-in for a while, rather than the whole account.
- **Not telling which emails have accounts:**
  - sign-in answers `INVALID_LOGIN_CREDENTIALS`, and takes as long for an email without an account (see [5.2](#52-accountssigninwithpassword));
  - `createAuthUri` and `sendOobCode` answer the same either way.
- **Comparisons:** tokens and codes are compared by their SHA-256, in constant time.
- **Disabled users:** an admin disabling a user sets `validSince` too, so the user's ID tokens stop working at once, not when they expire.

## 10. Testing

- **Unit tests:** token signing and verification, password hashing, and the error format.
- **API tests** against RethinkDB, as the database API's are: every endpoint, its errors, concurrent sign-ups with one email (exactly one succeeds), revocation.
- **SDK tests:** the Firebase JS SDK, in Node, connected to PariBase with `connectAuthEmulator` (`test/sdk/auth.mjs`, run by `test/auth/sdk_test.dart`). It signs up, updates a profile, refreshes, changes a password, signs in, deletes a user, links an anonymous user and signs in with a custom token. A second script (`test/sdk/auth_email.mjs`) has the SDK send a verification, a password reset and an email link, then use their codes: `applyActionCode`, `checkActionCode`, `verifyPasswordResetCode`, `confirmPasswordReset`, `isSignInWithEmailLink` and `signInWithEmailLink`. The SDK versions tested are the ones PariBase supports: so far, `firebase` 13.5.1.
- **SMTP test:** an email is sent through a local [Mailpit](https://mailpit.axllent.org) server, and read back from its API (`test/auth/smtp_test.dart`, skipped without one).
- **Reference comparison:** the same requests are sent to the Firebase Auth emulator and to PariBase, and the shapes of the responses compared. Values that differ by nature (uids, tokens, times) are left out of the comparison.

## 11. Differences from Firebase

- **Issuer and keys:** ID tokens are signed by PariBase's keys, and their `iss` is `auth.issuer`. The Firebase Admin SDK's `verifyIdToken` and Google's services do not accept them: other servers verify them with PariBase's JWKS.
- **Custom tokens** are signed by the keys of `auth.custom_token_keys`, not by a Google service account.
- **Admin access** is by admin key, not by a Google service account with OAuth. The Firebase Admin SDKs cannot be used (see [5.12](#512-admin-endpoints)).
- **SDK connection:** SDKs connect through their emulator hook, which Firebase supports for local development only.
- **Not supported yet:**
  - identity providers other than Google, GitHub and OpenID Connect ones (Apple, Facebook, Twitter, Microsoft's non-OpenID flows…), and the web SDK's `signInWithPopup` and `signInWithRedirect`;
  - phone sign-in;
  - multi-factor authentication;
  - tenants;
  - SAML and OIDC providers;
  - session cookies;
  - user import and export;
  - reCAPTCHA;
  - blocking functions.
- **Email enumeration protection** is always on.

## 12. Implementation phases

| Phase | Scope |
|---|---|
| A (done) | Routes, API keys, CORS, errors, signing keys and JWKS, `_auth_*` tables, `signUp` (email and anonymous), `signInWithPassword`, `signInWithCustomToken`, token refresh, `lookup`, `update` (without codes), `delete`, revocation, rate limits, `bin/keys.dart` and `bin/token.dart`, SDK tests |
| B (done) | The database API's phase 4: it checks these ID tokens, and applies its rules (see [8](#8-the-database-api)). It needs phase A. |
| C (done) | Email actions: `sendOobCode`, `resetPassword`, email verification and change, email link sign-in, SMTP, the action page |
| D (done) | Admin endpoints |
| E (done) | Identity providers (`signInWithIdp`), with `angel3_auth`'s OAuth2 strategies |
