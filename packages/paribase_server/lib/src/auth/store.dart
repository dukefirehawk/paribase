import 'dart:async';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../config/plugins/rethinkdb.dart' show ConnectionKeeper;
import 'errors.dart';
import 'users.dart';

/// The tables of the Auth API (see `docs/auth-spec.md`, 4).
const authTables = [
  'users',
  'emails',
  'refresh_tokens',
  'rate_limits',
  'oob_codes',
  'identities',
  'idp_sessions',
];

/// A stored email action code (see `docs/auth-spec.md`, 5.8).
class OobCode {
  /// `PASSWORD_RESET`, `VERIFY_EMAIL`, `VERIFY_AND_CHANGE_EMAIL` or
  /// `EMAIL_SIGNIN`.
  final String requestType;

  /// The user it is for, or `null` for an `EMAIL_SIGNIN` of an email without
  /// an account.
  final String? uid;

  /// The email it was sent for: the user's email when it was sent.
  final String email;

  /// The email a `VERIFY_AND_CHANGE_EMAIL` changes to.
  final String? newEmail;

  /// When it was made, in seconds since the epoch, and when it expires, in
  /// milliseconds since the epoch.
  final int createdAt;
  final int expiresAt;

  /// The user's `revocations` when it was made.
  final int revocations;

  const OobCode({
    required this.requestType,
    this.uid,
    required this.email,
    this.newEmail,
    required this.createdAt,
    required this.expiresAt,
    this.revocations = 0,
  });

  Map<String, Object?> toDocument(String id) => {
    'id': id,
    'requestType': requestType,
    'uid': ?uid,
    'email': email,
    'newEmail': ?newEmail,
    'createdAt': createdAt,
    'expiresAt': expiresAt,
    'revocations': revocations,
  };

  factory OobCode.fromDocument(Map document) => OobCode(
    requestType: document['requestType'] as String,
    uid: document['uid'] as String?,
    email: document['email'] as String,
    newEmail: document['newEmail'] as String?,
    createdAt: (document['createdAt'] as num).toInt(),
    expiresAt: (document['expiresAt'] as num).toInt(),
    revocations: (document['revocations'] as num?)?.toInt() ?? 0,
  );
}

/// A stored refresh token.
class StoredRefreshToken {
  final String uid;

  /// When it was made, and when its user signed in, in seconds since the
  /// epoch.
  final int createdAt;
  final int authTime;

  /// How the user signed in: the `firebase.sign_in_provider` of the ID tokens
  /// it is refreshed to.
  final String signInProvider;

  /// The custom claims of the custom token it was made of, for the ID tokens
  /// it is refreshed to.
  final Map<String, Object?> claims;

  /// The user's `revocations` when it was made.
  final int revocations;

  const StoredRefreshToken({
    required this.uid,
    required this.createdAt,
    required this.authTime,
    required this.signInProvider,
    this.claims = const {},
    this.revocations = 0,
  });
}

/// The users of the Auth API, in RethinkDB tables whose names start with
/// `_auth_`, which the database API does not serve.
class AuthStore {
  final Connection _connection;

  /// The connection given, or the one that replaced it.
  Connection get connection => ConnectionKeeper.currentOf(_connection);
  final RethinkDb r;
  final String database;

  /// How many times a user is read again and its write retried, when it was
  /// changed by another write in between.
  final int maxAttempts;

  AuthStore(
    this._connection,
    this.r, {
    required this.database,
    this.maxAttempts = 20,
  });

  static const _conflict = 'paribase:conflict';

  Table _table(String name) => r.db(database).table('_auth_$name');

  /// Creates the database, the tables and their indexes that are missing.
  Future<void> ensureTables() async {
    var databases = await r.dbList().run(connection) as List;
    if (!databases.contains(database)) {
      await r.dbCreate(database).run(connection);
    }
    var existing = await r.db(database).tableList().run(connection) as List;
    for (var name in authTables) {
      if (!existing.contains('_auth_$name')) {
        await r.db(database).tableCreate('_auth_$name').run(connection);
      }
    }
    var indexes = await _table('refresh_tokens').indexList().run(connection);
    if (!(indexes as List).contains('uid')) {
      await _table('refresh_tokens').indexCreate('uid').run(connection);
    }
    await _table('refresh_tokens').indexWait().run(connection);
  }

  Future<AuthUser?> user(String uid) async {
    var document = await _table('users').get(uid).run(connection) as Map?;
    return document == null ? null : AuthUser.fromDocument(document);
  }

  /// The user of [email], in its stored form.
  Future<AuthUser?> userByEmail(String email) async {
    var row = await _table('emails').get(email).run(connection) as Map?;
    if (row == null) return null;
    var user = await this.user(row['uid'] as String);
    // A row left by a sign-up whose user was not written.
    return user?.email == email ? user : null;
  }

  /// Makes [email] the email of [uid], or throws [AuthException.emailExists]
  /// if another user has it. Atomic, as the email is the primary key.
  Future<void> reserveEmail(String email, String uid) async {
    var result = await _table(
      'emails',
    ).insert({'id': email, 'uid': uid}).run(connection) as Map;
    if ((result['errors'] as int? ?? 0) == 0) return;
    var row = await _table('emails').get(email).run(connection) as Map?;
    if (row?['uid'] == uid) return;
    // A row of a user that does not have the email any more is taken over.
    if (row != null) {
      var owner = await user(row['uid'] as String);
      if (owner?.email != email) {
        var taken =
            await _table('emails')
                    .get(email)
                    .replace(
                      (current) => r.branch(
                        current('uid').eq(row['uid']),
                        r.expr({'id': email, 'uid': uid}),
                        r.error(_conflict),
                      ),
                    )
                    .run(connection)
                as Map;
        if ((taken['errors'] as int? ?? 0) == 0) return;
      }
    }
    throw AuthException.emailExists;
  }

  /// Gives up [email], if it is the email of [uid].
  Future<void> releaseEmail(String email, String uid) async {
    await _table('emails')
        .get(email)
        // A literal null would be dropped from the arguments by the driver.
        .replace((row) => r.branch(row('uid').eq(uid), r.expr(null), row))
        .run(connection);
  }

  /// Undoes [reserveEmail] when the write that needed it failed, unless
  /// [email] is the one [uid] has: it was the user's before, or another
  /// request gave it to them meanwhile.
  Future<void> unreserveEmail(String email, String uid) async {
    if ((await user(uid))?.email == email) return;
    await releaseEmail(email, uid);
  }

  /// Writes the new [user], reserving its email first. Throws
  /// [AuthException.emailExists] if another user has the email, and returns
  /// `null` if a user of its uid exists.
  Future<AuthUser?> createUser(AuthUser user) async {
    var email = user.email;
    if (email != null) await reserveEmail(email, user.uid);
    try {
      var result = await _table(
        'users',
      ).insert(user.toDocument()).run(connection) as Map;
      if ((result['errors'] as int? ?? 0) > 0) {
        if ((result['first_error'] as String? ?? '').startsWith(
          'Duplicate primary key',
        )) {
          if (email != null) await unreserveEmail(email, user.uid);
          return null;
        }
        throw StateError('RethinkDB write failed: ${result['first_error']}');
      }
      return user;
    } catch (_) {
      if (email != null) await unreserveEmail(email, user.uid);
      rethrow;
    }
  }

  /// Replaces the user [uid] by `change(user)`, atomically: if the user was
  /// changed after it was read, it is read again and [change] run again.
  /// Throws [AuthException.userNotFound] if there is no such user.
  ///
  /// For a change that a token, code or password allows, [revocations] is
  /// that of the user when it was checked: if the user's tokens were revoked
  /// since, as by a password reset, nothing is changed, and [revoked] thrown.
  Future<AuthUser> updateUser(
    String uid,
    FutureOr<AuthUser> Function(AuthUser user) change, {
    int? revocations,
    AuthException revoked = AuthException.invalidIdToken,
  }) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      var old = await _table('users').get(uid).run(connection) as Map?;
      if (old == null) throw AuthException.userNotFound;
      var user = AuthUser.fromDocument(old);
      if (revocations != null && user.revocations > revocations) throw revoked;
      var updated = await change(user);
      var result =
          await _table('users')
                  .get(uid)
                  .replace(
                    (row) => r.branch(
                      row.eq(old),
                      r.expr(updated.toDocument()),
                      r.error(_conflict),
                    ),
                  )
                  .run(connection)
              as Map;
      var errors = result['errors'] as int? ?? 0;
      if (errors == 0) return updated;
      if (!(result['first_error'] as String? ?? '').startsWith(_conflict)) {
        throw StateError('RethinkDB write failed: ${result['first_error']}');
      }
    }
    throw AuthException.internalError;
  }

  /// Up to [limit] users, in the order of their uids, after the uid [after]
  /// if it is given.
  Future<List<AuthUser>> listUsers({String? after, int limit = 1000}) async {
    var rows =
        await _table('users')
                .between(after ?? r.minval, r.maxval, {
                  'index': 'id',
                  'left_bound': after == null ? 'closed' : 'open',
                })
                .orderBy({'index': 'id'})
                .limit(limit)
                .coerceTo('array')
                .run(connection)
            as List;
    return [for (var row in rows) AuthUser.fromDocument(row as Map)];
  }

  static String _identityKey(String providerId, String rawId) =>
      '$providerId:$rawId';

  /// The user the identity of [providerId] and [rawId] is linked to.
  Future<AuthUser?> userByIdentity(String providerId, String rawId) async {
    var row = await _table(
      'identities',
    ).get(_identityKey(providerId, rawId)).run(connection) as Map?;
    if (row == null) return null;
    var user = await this.user(row['uid'] as String);
    // A row left by a link whose user was not written.
    return user?.identityOf(providerId)?.rawId == rawId ? user : null;
  }

  /// Links the identity of [providerId] and [rawId] to [uid], or throws
  /// `FEDERATED_USER_ID_ALREADY_LINKED` if another user has it. Atomic, as
  /// the identity is the primary key.
  Future<void> reserveIdentity(
    String providerId,
    String rawId,
    String uid,
  ) async {
    var id = _identityKey(providerId, rawId);
    var result = await _table(
      'identities',
    ).insert({'id': id, 'uid': uid}).run(connection) as Map;
    if ((result['errors'] as int? ?? 0) == 0) return;
    var row = await _table('identities').get(id).run(connection) as Map?;
    if (row?['uid'] == uid) return;
    if (row != null) {
      var owner = await user(row['uid'] as String);
      if (owner?.identityOf(providerId)?.rawId != rawId) {
        var taken =
            await _table('identities')
                    .get(id)
                    .replace(
                      (current) => r.branch(
                        current('uid').eq(row['uid']),
                        r.expr({'id': id, 'uid': uid}),
                        r.error(_conflict),
                      ),
                    )
                    .run(connection)
                as Map;
        if ((taken['errors'] as int? ?? 0) == 0) return;
      }
    }
    throw const AuthException('FEDERATED_USER_ID_ALREADY_LINKED');
  }

  /// Gives up an identity, if it is linked to [uid].
  Future<void> releaseIdentity(
    String providerId,
    String rawId,
    String uid,
  ) async {
    await _table('identities')
        .get(_identityKey(providerId, rawId))
        // A literal null would be dropped from the arguments by the driver.
        .replace((row) => r.branch(row('uid').eq(uid), r.expr(null), row))
        .run(connection);
  }

  /// Undoes [reserveIdentity] when the write that needed it failed, unless
  /// [uid] has the identity, as another request linked it meanwhile.
  Future<void> unreserveIdentity(
    String providerId,
    String rawId,
    String uid,
  ) async {
    if ((await user(uid))?.identityOf(providerId)?.rawId == rawId) return;
    await releaseIdentity(providerId, rawId, uid);
  }

  /// Keeps what a redirect sign-in needs until it returns, by the hash of
  /// its session id.
  Future<void> saveIdpSession(String hash, Map<String, Object?> session) async {
    await _table('idp_sessions')
        .insert({'id': hash, ...session})
        .run(connection);
  }

  /// Uses the session of [hash]: deletes it, and returns it if it was there.
  Future<Map<String, Object?>?> takeIdpSession(String hash) async {
    var result = await _table(
      'idp_sessions',
    ).get(hash).delete({'return_changes': true}).run(connection) as Map;
    var changes = result['changes'] as List? ?? const [];
    if (changes.isEmpty) return null;
    return Map<String, Object?>.from(
      (changes.first as Map)['old_val'] as Map? ?? const {},
    );
  }

  /// Deletes the sessions that have expired.
  Future<void> deleteExpiredIdpSessions({DateTime? now}) =>
      _deleteExpired('idp_sessions', now);

  Future<void> _deleteExpired(String table, DateTime? now) async {
    var time = (now ?? DateTime.now()).millisecondsSinceEpoch;
    await _table(table)
        .filter((row) => row('expiresAt').lt(time))
        .delete()
        .run(connection);
  }

  /// Deletes [user], its email, its identities and its refresh tokens.
  Future<void> deleteUser(AuthUser user) async {
    await _table('users').get(user.uid).delete().run(connection);
    if (user.email != null) await releaseEmail(user.email!, user.uid);
    for (var identity in user.identities) {
      await releaseIdentity(identity.providerId, identity.rawId, user.uid);
    }
    await deleteRefreshTokens(user.uid);
  }

  Future<void> saveRefreshToken(String hash, StoredRefreshToken token) async {
    await _table('refresh_tokens')
        .insert({
          'id': hash,
          'uid': token.uid,
          'createdAt': token.createdAt,
          'authTime': token.authTime,
          'signInProvider': token.signInProvider,
          'claims': token.claims,
          'revocations': token.revocations,
        })
        .run(connection);
  }

  Future<StoredRefreshToken?> refreshToken(String hash) async {
    var row = await _table('refresh_tokens').get(hash).run(connection) as Map?;
    if (row == null) return null;
    return StoredRefreshToken(
      uid: row['uid'] as String,
      createdAt: (row['createdAt'] as num).toInt(),
      authTime: (row['authTime'] as num).toInt(),
      signInProvider: row['signInProvider'] as String,
      claims: Map<String, Object?>.from(row['claims'] as Map? ?? const {}),
      revocations: (row['revocations'] as num?)?.toInt() ?? 0,
    );
  }

  /// Revokes every refresh token of [uid].
  /// Deletes the refresh tokens of [uid], or those [createdBefore] a time, in
  /// seconds since the epoch.
  Future<void> deleteRefreshTokens(String uid, {int? createdBefore}) async {
    var tokens = _table('refresh_tokens').getAll(uid, {'index': 'uid'});
    await (createdBefore == null
            ? tokens
            : tokens.filter((row) => row('createdAt').lt(createdBefore)))
        .delete()
        .run(connection);
  }

  Future<void> saveOobCode(String hash, OobCode code) async {
    await _table('oob_codes').insert(code.toDocument(hash)).run(connection);
  }

  /// The code of [hash], without using it.
  Future<OobCode?> oobCode(String hash) async {
    var row = await _table('oob_codes').get(hash).run(connection) as Map?;
    return row == null ? null : OobCode.fromDocument(row);
  }

  /// Uses the code of [hash]: deletes it, and returns it if it was there.
  /// Atomic, so that a code can be used once only.
  Future<OobCode?> takeOobCode(String hash) async {
    var result = await _table(
      'oob_codes',
    ).get(hash).delete({'return_changes': true}).run(connection) as Map;
    var changes = result['changes'] as List? ?? const [];
    if (changes.isEmpty) return null;
    var old = (changes.first as Map)['old_val'] as Map?;
    return old == null ? null : OobCode.fromDocument(old);
  }

  /// Deletes the codes that have expired.
  Future<void> deleteExpiredOobCodes({DateTime? now}) =>
      _deleteExpired('oob_codes', now);

  var _hits = 0;

  /// Counts a hit of [key] in the current [window], and returns the count of
  /// the window so far, this one included.
  Future<int> hit(String key, Duration window, {DateTime? now}) async {
    var time = (now ?? DateTime.now()).millisecondsSinceEpoch;
    var index = time ~/ window.inMilliseconds;
    var id = '$key:$index';
    var result =
        await _table('rate_limits')
                .get(id)
                .replace(
                  (row) => r.branch(
                    row,
                    row.merge({'count': row('count').add(1)}),
                    r.expr({
                      'id': id,
                      'count': 1,
                      'expiresAt': (index + 1) * window.inMilliseconds,
                    }),
                  ),
                  {'return_changes': true},
                )
                .run(connection)
            as Map;
    // Now and then, the windows that have ended are deleted.
    if (++_hits % 500 == 0) {
      unawaited(
        _table('rate_limits')
            .filter((row) => row('expiresAt').lt(time))
            .delete()
            .run(connection)!
            .catchError((_) => null),
      );
    }
    var changes = result['changes'] as List;
    return ((changes.first as Map)['new_val'] as Map)['count'] as int;
  }

  /// The count of [key] in the current [window].
  Future<int> count(String key, Duration window, {DateTime? now}) async {
    var time = (now ?? DateTime.now()).millisecondsSinceEpoch;
    var id = '$key:${time ~/ window.inMilliseconds}';
    var row = await _table('rate_limits').get(id).run(connection) as Map?;
    return row?['count'] as int? ?? 0;
  }
}
