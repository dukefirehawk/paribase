import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';
import 'package:logging/logging.dart';

import '../auth/errors.dart';
import '../auth/tokens.dart';
import '../config/plugins/rethinkdb.dart' show ConnectionKeeper;
import 'errors.dart';
import 'rules.dart';
import 'store.dart' show DocumentCheck;

/// Who makes a request: an admin, a user of an ID token, or no one.
class Requester {
  /// Whether the request has an admin key, and so is not limited by the
  /// rules.
  final bool admin;

  /// The rules' `auth`: `{uid, provider, token}`, or `null` without a token.
  final Map<String, Object?>? auth;

  /// When the token was issued and expires, in seconds since the epoch.
  final int? issuedAt, expiresAt;

  /// The user's `revocations` when the token was issued.
  final int revocations;

  const Requester._(
    this.admin,
    this.auth,
    this.issuedAt,
    this.expiresAt, [
    this.revocations = 0,
  ]);

  static const anonymous = Requester._(false, null, null, null);
  static const administrator = Requester._(true, null, null, null);

  factory Requester.user(Map<String, Object?> claims) => Requester._(
    false,
    {
      'uid': claims['sub'],
      'provider': (claims['firebase'] as Map?)?['sign_in_provider'],
      'token': claims,
    },
    claims['iat'] as int,
    claims['exp'] as int,
    revocationsOf(claims),
  );

  String? get uid => auth?['uid'] as String?;
}

/// What revokes a user's tokens: its `validSince` and `revocations`, and
/// whether it is disabled.
class UserStatus {
  final int validSince;
  final bool disabled;

  final int revocations;

  const UserStatus({
    required this.validSince,
    this.disabled = false,
    this.revocations = 0,
  });
}

/// The current rules, and their changes.
abstract class RulesSource {
  /// Completes once the rules are known. Throws a `503` if they cannot be
  /// read now.
  Future<void> get ready;
  RuleSet get current;

  /// An event each time the rules change.
  Stream<void> get changes;

  Future<void> save(RuleSet rules);
}

/// The statuses of the users of the Auth API, and their changes.
abstract class UserStatuses {
  /// The status of [uid], or `null` if there is no such user.
  Future<UserStatus?> status(String uid);

  /// In [changes], any user: changes may have been missed.
  static const everyone = '';

  /// The uid of each user whose status changes, or [everyone].
  Stream<String> get changes;
}

/// Rules kept in memory, for tests and for a server without a database.
class MemoryRules implements RulesSource {
  @override
  RuleSet current;
  final _changes = StreamController<void>.broadcast(sync: true);

  MemoryRules(this.current);

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<void> save(RuleSet rules) async {
    current = rules;
    _changes.add(null);
  }
}

/// User statuses kept in memory, for tests.
class MemoryUserStatuses implements UserStatuses {
  final statuses = <String, UserStatus>{};
  final _changes = StreamController<String>.broadcast(sync: true);

  @override
  Future<UserStatus?> status(String uid) async => statuses[uid];

  /// Sets the status of [uid], or deletes the user for `null`.
  void set(String uid, UserStatus? status) {
    if (status == null) {
      statuses.remove(uid);
    } else {
      statuses[uid] = status;
    }
    _changes.add(uid);
  }

  @override
  Stream<String> get changes => _changes.stream;
}

/// Authenticates database requests, and checks them against the rules (see
/// `docs/api-spec.md`, 8).
class DatabaseSecurity {
  /// The verifier of ID tokens, or `null` if no signing keys are configured,
  /// when every token is refused.
  final IdTokens? idTokens;
  final Set<String> adminKeys;
  final RulesSource rules;
  final UserStatuses? users;

  DatabaseSecurity({
    this.idTokens,
    this.adminKeys = const {},
    required this.rules,
    this.users,
  });

  /// Security that allows every request, without tokens, as the database API
  /// was before its phase 4: for tests of the other parts of the API.
  factory DatabaseSecurity.allowAll() =>
      DatabaseSecurity(rules: MemoryRules(RuleSet.public));

  /// Who makes [req]: its admin key, or the user of its ID token, from the
  /// `auth` (or `access_token`) parameter or the `Authorization` header.
  Future<Requester> authenticate(
    RequestContext req,
    Map<String, String> query,
  ) async {
    var header = req.headers?.value('authorization');
    String? bearer;
    if (header != null) {
      if (!header.toLowerCase().startsWith('bearer ')) {
        throw const DatabaseException(401, 'Invalid token.');
      }
      bearer = header.substring(7).trim();
    }
    var parameter = query['auth'] ?? query['access_token'];
    if (bearer != null && parameter != null) {
      throw const DatabaseException.badRequest(
        'A request can have a token in the auth parameter or in the '
        'Authorization header, not both.',
      );
    }
    if (bearer != null && adminKeys.any((key) => _equal(key, bearer!))) {
      return Requester.administrator;
    }
    return authenticateToken(bearer ?? parameter, admin: false);
  }

  /// Who has [token]: the user of an ID token, an admin of an admin key
  /// (with [admin]), or no one for `null`. Throws a `401` for any other
  /// token.
  Future<Requester> authenticateToken(
    String? token, {
    bool admin = true,
  }) async {
    // Admins do not need the rules.
    if (token != null && admin && adminKeys.any((key) => _equal(key, token))) {
      return Requester.administrator;
    }
    await rules.ready;
    if (token == null) return Requester.anonymous;

    var verifier = idTokens;
    if (verifier == null) throw const DatabaseException(401, 'Invalid token.');
    Map<String, Object?> claims;
    try {
      claims = verifier.verify(token);
    } on AuthException catch (e) {
      throw DatabaseException(
        401,
        e.message == AuthException.tokenExpired.message
            ? 'Expired token.'
            : 'Invalid token.',
      );
    }
    var requester = Requester.user(claims);
    if (!await isValid(requester)) {
      throw const DatabaseException(401, 'Invalid token.');
    }
    return requester;
  }

  /// Whether the token of [requester] is still valid: not expired, and of a
  /// user that exists, is not disabled, and has not revoked it since.
  Future<bool> isValid(Requester requester) async {
    var uid = requester.uid;
    if (requester.admin || uid == null) return true;
    if (requester.expiresAt! <= epochSeconds()) return false;
    var status = await users?.status(uid);
    return status != null &&
        !status.disabled &&
        requester.issuedAt! >= status.validSince &&
        requester.revocations >= status.revocations;
  }

  /// Throws `401 Permission denied` unless [requester] can read [keys].
  ///
  /// Rules that read the data (see `docs/api-spec.md`, 8.4) are checked with
  /// the document of [keys], read with [reader], which is returned, so that
  /// the response comes from the same copy as the check; and with the
  /// documents `root` reads.
  Future<({bool hasDocument, Object? document})> checkRead(
    Requester requester,
    List<String> keys, {
    required int now,
    required DocumentReader reader,
  }) async {
    if (requester.admin) return (hasDocument: false, document: null);
    var rules = this.rules.current;
    switch (rules.checkRead(keys, requester.auth, now: now)) {
      case Decision.allow:
        return (hasDocument: false, document: null);
      case Decision.deny:
        throw permissionDenied;
      case Decision.unknown:
        var hasDocument = keys.length >= 2;
        var document = hasDocument ? await reader(keys.sublist(0, 2)) : null;
        var allowed = await rules.allowsRead(
          keys,
          requester.auth,
          document: document,
          now: now,
          root: reader,
        );
        if (!allowed) throw permissionDenied;
        return (hasDocument: hasDocument, document: document);
    }
  }

  /// Whether [requester] can read [keys] now, as [checkRead].
  Future<bool> canRead(
    Requester requester,
    List<String> keys, {
    required DocumentReader reader,
  }) async {
    try {
      await checkRead(
        requester,
        keys,
        now: DateTime.now().millisecondsSinceEpoch,
        reader: reader,
      );
      return true;
    } on DatabaseException {
      return false;
    }
  }

  /// Whether a read of [keys] by [requester] is decided by rules that read
  /// the data, which a stream checks again at each event.
  bool readNeedsData(Requester requester, List<String> keys) =>
      !requester.admin &&
      rules.current.checkRead(keys, requester.auth) == Decision.unknown;

  /// Checks a write of every path of [paths] as far as the rules can before
  /// its data is read: throws `401 Permission denied` if they cannot allow
  /// it. Returns the check of each document it writes, for the store to run
  /// with the data (see `docs/api-spec.md`, 8.3), or `null` if the rules do
  /// not read the data.
  DocumentCheck? checkWrite(
    Requester requester,
    Iterable<List<String>> paths, {
    required int now,
    DocumentReader? root,
  }) {
    if (requester.admin) return null;
    var rules = this.rules.current;
    var auth = requester.auth;
    var unknown = false;
    for (var keys in paths) {
      switch (rules.checkWrite(keys, auth, now: now)) {
        case Decision.deny:
          throw permissionDenied;
        case Decision.unknown:
          unknown = true;
        case Decision.allow:
          break;
      }
    }
    if (!rules.checksWrites && !unknown) return null;
    return (write) async {
      var allowed = await rules.allowsDocumentWrite(
        write,
        auth,
        now: now,
        root: root,
      );
      if (!allowed) throw permissionDenied;
    };
  }

  static const permissionDenied = DatabaseException(401, 'Permission denied');

  static bool _equal(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// The rules of the `_rules` table, which every server process follows with
/// a changefeed, so that a change reaches each of them.
class RethinkRules implements RulesSource {
  final Connection _connection;

  /// The connection given, or the one that replaced it.
  Connection get connection => ConnectionKeeper.currentOf(_connection);
  final RethinkDb r;
  final String database;

  /// The rules when none are set.
  final RuleSet defaults;
  final Logger _logger;

  /// Rules that allow nothing, used until the stored rules are read, or found
  /// not to exist: [defaults] may allow what they do not.
  static final _denyAll = RuleSet.parse('{"rules": {}}');

  RuleSet _current = _denyAll;

  /// Whether [_current] are the rules now: not [_denyAll] until they are
  /// read, nor those of before the feed was lost, which may have changed.
  var _known = false;

  /// Completes once the rules were read, or could not be. Another one when the
  /// feed is lost.
  var _tried = Completer<void>();
  final _changes = StreamController<void>.broadcast(sync: true);
  Cursor? _feed;
  Timer? _retry;
  var _closed = false;

  RethinkRules(
    this._connection,
    this.r, {
    required this.database,
    required this.defaults,
    Logger? logger,
  }) : _logger = logger ?? Logger('paribase.rules') {
    _follow();
  }

  Table get _table => r.db(database).table('_rules');

  @override
  Future<void> get ready async {
    if (!_known) await _tried.future;
    if (!_known) {
      throw const DatabaseException(503, 'The rules are not available yet.');
    }
  }

  @override
  RuleSet get current => _current;

  @override
  Stream<void> get changes => _changes.stream;

  Future<void> _follow() async {
    try {
      var feed =
          await _table
                  .get('rules')
                  .changes({'include_initial': true})
                  .run(connection)
              as Cursor;
      if (_closed) {
        await feed.close();
        return;
      }
      _feed = feed;
      feed.listen(
        (event) => _set((event as Map)['new_val'] as Map?),
        onError: (Object e) => _lost(e, feed),
        onDone: () => _lost(StateError('The rules feed ended.'), feed),
      );
    } catch (e) {
      _lost(e);
    }
  }

  void _set(Map? document) {
    RuleSet rules;
    if (document == null) {
      rules = defaults;
    } else {
      try {
        rules = RuleSet.parse(document['source'] as String);
      } catch (e) {
        // Written to the table directly, as save checks the rules.
        _logger.severe('The stored rules are invalid: nothing is allowed.', e);
        rules = _denyAll;
      }
    }
    _current = rules;
    _known = true;
    if (!_tried.isCompleted) _tried.complete();
    _changes.add(null);
  }

  /// The feed could not be started, or [feed] ended.
  void _lost(Object error, [Cursor? feed]) {
    if (_closed || (feed != null && !identical(feed, _feed))) return;
    _feed = null;
    if (error is RqlError && error.message.contains('does not exist')) {
      // No rules were ever saved: the defaults apply until some are.
      _current = defaults;
      _known = true;
    } else {
      // The last rules read go on applying to the streams that are open, and
      // requests wait for the next try. Without any, nothing is allowed.
      _logger.warning('The rules feed failed: retrying.', error);
      if (_known) {
        _known = false;
        if (_tried.isCompleted) _tried = Completer();
      } else if (!_tried.isCompleted) {
        _tried.complete();
      }
    }
    if (_known && !_tried.isCompleted) _tried.complete();
    _retry?.cancel();
    _retry = Timer(Duration(seconds: _known ? 5 : 1), _follow);
  }

  @override
  Future<void> save(RuleSet rules) async {
    try {
      await r.db(database).tableCreate('_rules').run(connection);
      await _table.wait().run(connection);
    } on ReqlOpFailedError catch (e) {
      if (!e.message.contains('already exists')) rethrow;
    }
    await _table
        .insert(
          {'id': 'rules', 'source': rules.source},
          {'conflict': 'replace'},
        )
        .run(connection);
    _current = rules;
    _known = true;
    if (!_tried.isCompleted) _tried.complete();
    _changes.add(null);
    if (_feed == null) {
      _retry?.cancel();
      unawaited(_follow());
    }
  }

  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    await _feed?.close();
  }
}

/// The statuses of the users of `_auth_users`, kept in memory by each server
/// process, which follows the table's changefeed, so that a revocation
/// reaches each of them.
class RethinkUserStatuses implements UserStatuses {
  final Connection _connection;

  /// The connection given, or the one that replaced it.
  Connection get connection => ConnectionKeeper.currentOf(_connection);
  final RethinkDb r;
  final String database;
  final Logger _logger;

  /// The statuses known, by uid; `null` for a user that does not exist.
  final _cache = <String, UserStatus?>{};

  /// The number of changes of each uid seen, so that a read made while the
  /// user changed is not cached.
  final _versions = <String, int>{};
  final _changes = StreamController<String>.broadcast(sync: true);

  static const _maxCached = 100000;

  Cursor? _feed;
  var _live = false;

  /// Whether the feed was lost, so that changes may have been missed.
  var _missed = false;
  Future<void>? _starting;
  var _closed = false;

  RethinkUserStatuses(
    this._connection,
    this.r, {
    required this.database,
    Logger? logger,
  }) : _logger = logger ?? Logger('paribase.users');

  Table get _table => r.db(database).table('_auth_users');

  @override
  Stream<String> get changes => _changes.stream;

  @override
  Future<UserStatus?> status(String uid) async {
    await (_starting ??= _start());
    if (_live && _cache.containsKey(uid)) return _cache[uid];
    var version = _versions[uid] ?? 0;
    Map? document;
    try {
      document = await _table.get(uid).run(connection) as Map?;
    } on ReqlOpFailedError catch (e) {
      // Without the Auth API's tables, there are no users.
      if (e.message.contains('does not exist')) return null;
      rethrow;
    }
    var status = _of(document);
    if (_live && (_versions[uid] ?? 0) == version) {
      if (_cache.length >= _maxCached) _cache.clear();
      _cache[uid] = status;
    }
    return status;
  }

  static UserStatus? _of(Map? document) => document == null
      ? null
      : UserStatus(
          validSince: (document['validSince'] as num).toInt(),
          disabled: document['disabled'] as bool? ?? false,
          revocations: (document['revocations'] as num?)?.toInt() ?? 0,
        );

  Future<void> _start() async {
    Cursor? started;
    try {
      var feed =
          await _table
                  .pluck('id', 'validSince', 'disabled', 'revocations')
                  .changes({'include_states': true})
                  .run(connection)
              as Cursor;
      if (_closed) {
        await feed.close();
        return;
      }
      var ready = Completer<void>();
      _feed = started = feed;
      // Lost before it is ready, it is not waited for.
      void lost(Object e) =>
          ready.isCompleted ? _lost(e, feed) : ready.completeError(e);
      feed.listen(
        (event) {
          event as Map;
          if (event['state'] == 'ready' && !ready.isCompleted) {
            _live = true;
            ready.complete();
            if (_missed) {
              _missed = false;
              _changes.add(UserStatuses.everyone);
            }
          }
          if (event.containsKey('state')) return;
          var document = (event['new_val'] ?? event['old_val']) as Map;
          var uid = document['id'] as String;
          _versions[uid] = (_versions[uid] ?? 0) + 1;
          if (_cache.containsKey(uid)) {
            _cache[uid] = _of(event['new_val'] as Map?);
          }
          _changes.add(uid);
        },
        onError: lost,
        onDone: () => lost(StateError('The users feed ended.')),
      );
      await ready.future.timeout(const Duration(seconds: 10));
    } catch (e) {
      _lost(e, started);
      // It may still be open, if it took too long.
      started?.close().ignore();
    }
  }

  void _lost(Object error, [Cursor? feed]) {
    if (_closed || (feed != null && !identical(feed, _feed))) return;
    _live = false;
    _missed = true;
    _cache.clear();
    _feed = null;
    var missing = error is RqlError && error.message.contains('does not exist');
    if (!missing) {
      _logger.warning('The users feed failed: retrying.', error);
    }
    // Statuses are read from the table each time until the feed is back.
    Timer(Duration(seconds: missing ? 5 : 1), () {
      if (!_closed) _starting = _start();
    });
  }

  Future<void> close() async {
    _closed = true;
    await _feed?.close();
  }
}
