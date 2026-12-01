import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'errors.dart';
import 'paribase.dart';

/// A signed-in user, as the Auth API's `accounts:lookup` returns it.
class ParibaseUser {
  /// The user's ID, as `auth.uid` in the database's rules.
  final String uid;

  /// The email, or `null` for a user without one, as an anonymous user.
  final String? email;

  /// Whether the user followed the link of [ParibaseAuth.sendEmailVerification]
  /// (or of a provider that verified the email).
  final bool emailVerified;

  /// The name to show, of [ParibaseAuth.updateProfile], or `null`.
  final String? displayName;

  /// The URL of the user's photo, of [ParibaseAuth.updateProfile], or `null`.
  final String? photoUrl;

  /// Whether an admin disabled the user, who then cannot sign in.
  final bool disabled;

  /// The providers the user signs in with: `password`, `google.com`, …
  final List<String> providerIds;

  /// The custom claims an admin set.
  final Map<String, Object?> customClaims;

  /// A user of [uid].
  const ParibaseUser({
    required this.uid,
    this.email,
    this.emailVerified = false,
    this.displayName,
    this.photoUrl,
    this.disabled = false,
    this.providerIds = const [],
    this.customClaims = const {},
  });

  /// Whether the user has no email and no provider: an anonymous user.
  bool get isAnonymous => email == null && providerIds.isEmpty;

  /// The user of an entry of `users` in the response of `accounts:lookup`.
  factory ParibaseUser.fromLookup(Map json) {
    var attributes = json['customAttributes'];
    return ParibaseUser(
      uid: json['localId'] as String,
      email: json['email'] as String?,
      emailVerified: json['emailVerified'] == true,
      displayName: json['displayName'] as String?,
      photoUrl: json['photoUrl'] as String?,
      disabled: json['disabled'] == true,
      providerIds: [
        for (var info in json['providerUserInfo'] as List? ?? const [])
          (info as Map)['providerId'] as String,
      ],
      customClaims: attributes is String
          ? Map<String, Object?>.from(jsonDecode(attributes) as Map)
          : const {},
    );
  }

  @override
  String toString() => 'ParibaseUser($uid, ${email ?? 'anonymous'})';
}

/// The tokens of a signed-in user.
class Session {
  /// The ID of the signed-in user.
  final String uid;

  /// The ID token, a JWT that requests carry as `Authorization: Bearer …`.
  final String idToken;

  /// The token that gets a new [idToken]. Keep it secret.
  final String refreshToken;

  /// When [idToken] expires.
  final DateTime expiresAt;

  /// The session of [uid].
  const Session({
    required this.uid,
    required this.idToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  /// The session as JSON, for a [SessionStorage]; [Session.fromJson] reads
  /// it back.
  Map<String, Object?> toJson() => {
    'uid': uid,
    'idToken': idToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
  };

  /// The session of [toJson].
  factory Session.fromJson(Map json) => Session(
    uid: json['uid'] as String,
    idToken: json['idToken'] as String,
    refreshToken: json['refreshToken'] as String,
    expiresAt: DateTime.fromMillisecondsSinceEpoch(json['expiresAt'] as int),
  );
}

/// Keeps the session across restarts of the app, as in a file or Flutter's
/// secure storage. The session holds a refresh token: keep it secret.
abstract class SessionStorage {
  /// The session last saved, or `null` if there is none.
  Future<String?> load();

  /// Saves [session], or deletes it for `null`.
  Future<void> save(String? session);
}

/// A [SessionStorage] in memory.
class MemorySessionStorage implements SessionStorage {
  /// The session saved, or `null`.
  String? session;

  @override
  Future<String?> load() async => session;

  @override
  Future<void> save(String? session) async => this.session = session;
}

/// What an email action code is for, as [ParibaseAuth.checkActionCode]
/// returns it.
class ActionCodeInfo {
  /// `PASSWORD_RESET`, `VERIFY_EMAIL`, `VERIFY_AND_CHANGE_EMAIL` or
  /// `EMAIL_SIGNIN`.
  final String operation;

  /// The email the code was sent to.
  final String email;

  /// The email that a `VERIFY_AND_CHANGE_EMAIL` code changes [email] to, or
  /// `null`.
  final String? newEmail;

  /// What a code of [operation], sent to [email], is for.
  const ActionCodeInfo(this.operation, this.email, [this.newEmail]);
}

/// The result of a sign-in with an identity provider.
class ProviderSignIn {
  /// Whether a new user was made.
  final bool isNewUser;

  /// What the provider returned of the user.
  final Map<String, Object?> rawUserInfo;

  /// The result of a sign-in that made a new user if [isNewUser].
  const ProviderSignIn({required this.isNewUser, required this.rawUserInfo});
}

/// The Firebase Auth–compatible API of the server (its
/// `docs/auth-spec.md`): sign-up and sign-in, the signed-in user's ID token,
/// which it refreshes before it expires, and the user's account.
class ParibaseAuth {
  final Paribase _paribase;
  final SessionStorage _storage;

  /// How long before it expires an ID token is refreshed.
  final Duration refreshMargin;

  Session? _session;
  ParibaseUser? _user;

  /// The refresh under way, of [Session], shared by the calls that need it.
  ({Session session, Future<void> done})? _refreshing;
  final _changes = StreamController<ParibaseUser?>.broadcast();

  /// The Auth API of [Paribase.auth]: use that one rather than another.
  ///
  /// [storage] keeps the session, in memory without one.
  ParibaseAuth(
    this._paribase, {
    SessionStorage? storage,
    this.refreshMargin = const Duration(minutes: 5),
  }) : _storage = storage ?? MemorySessionStorage();

  /// The signed-in user, or `null`.
  ParibaseUser? get currentUser => _user;

  /// The tokens of the signed-in user, or `null`.
  Session? get session => _session;

  /// The user each time it signs in, changes, or signs out (`null`).
  Stream<ParibaseUser?> get userChanges => _changes.stream;

  /// Signs the user of the stored session back in, and returns it, or `null`
  /// if there is none, or if it was revoked.
  ///
  /// If the server cannot be reached, or fails, it throws, and keeps the
  /// stored session, so that it can be tried again.
  Future<ParibaseUser?> restore() async {
    var stored = await _storage.load();
    if (stored == null) return null;
    var session = Session.fromJson(jsonDecode(stored) as Map);
    try {
      _session = session;
      return await reload();
    } catch (e) {
      if (e is AuthException && !e.isTransient) {
        await signOut();
        return null;
      }
      // Not signed in until the user is read.
      if (identical(_session, session)) _session = null;
      rethrow;
    }
  }

  // ------------------------------------------------------------- Sign-in

  /// Makes a user of [email] and [password], and signs it in. If an
  /// anonymous user is signed in, it is replaced: use [linkWithPassword] to
  /// keep it instead.
  ///
  /// Throws an [AuthException] of `EMAIL_EXISTS` if the email is another
  /// user's, or of `WEAK_PASSWORD`.
  Future<ParibaseUser> signUp(
    String email,
    String password, {
    String? displayName,
  }) async => _signedIn(
    await _call('signUp', {
      'email': email,
      'password': password,
      'displayName': ?displayName,
      'returnSecureToken': true,
    }),
  );

  /// Makes a user without an email, and signs it in. [linkWithPassword] or
  /// [signInWithCredential] with `link` keeps it, with a way to sign in
  /// again.
  Future<ParibaseUser> signInAnonymously() async =>
      _signedIn(await _call('signUp', {'returnSecureToken': true}));

  /// Signs in the user of [email] and [password].
  ///
  /// Throws an [AuthException] of `INVALID_LOGIN_CREDENTIALS` if there is
  /// none, or of `USER_DISABLED`.
  Future<ParibaseUser> signInWithPassword(
    String email,
    String password,
  ) async => _signedIn(
    await _call('signInWithPassword', {
      'email': email,
      'password': password,
      'returnSecureToken': true,
    }),
  );

  /// Signs in with a custom token, which the app's backend signed.
  Future<ParibaseUser> signInWithCustomToken(String token) async => _signedIn(
    await _call('signInWithCustomToken', {
      'token': token,
      'returnSecureToken': true,
    }),
  );

  /// Signs in with the link of an email of [sendSignInLinkToEmail].
  Future<ParibaseUser> signInWithEmailLink(String email, String link) async {
    var code = Uri.parse(link).queryParameters['oobCode'];
    if (code == null) {
      throw AuthException(400, 'INVALID_OOB_CODE');
    }
    return _signedIn(
      await _call('signInWithEmailLink', {
        'email': email,
        'oobCode': code,
        'returnSecureToken': true,
      }),
    );
  }

  /// Signs in with a credential of an identity provider: an [idToken] of
  /// Google or an OpenID provider, or an [accessToken] of GitHub. With
  /// [link], the provider is linked to the signed-in user instead.
  ///
  /// Throws an [AuthException] of `ACCOUNT_EXISTS_WITH_DIFFERENT_CREDENTIAL`
  /// if the provider's email is another account's: sign in to that account,
  /// and link the provider.
  Future<ProviderSignIn> signInWithCredential(
    String providerId, {
    String? idToken,
    String? accessToken,
    String? nonce,
    bool link = false,
  }) async {
    var response = await _call('signInWithIdp', {
      'postBody': Uri(
        queryParameters: {
          'providerId': providerId,
          'id_token': ?idToken,
          'access_token': ?accessToken,
          'nonce': ?nonce,
        },
      ).query,
      'requestUri': 'http://localhost',
      'returnSecureToken': true,
      if (link) 'idToken': await _requireIdToken(),
    });
    if (response['needConfirmation'] == true) {
      throw AuthException(400, 'ACCOUNT_EXISTS_WITH_DIFFERENT_CREDENTIAL');
    }
    await _signedIn(response);
    var raw = response['rawUserInfo'];
    return ProviderSignIn(
      isNewUser: response['isNewUser'] == true,
      rawUserInfo: raw is String
          ? Map<String, Object?>.from(jsonDecode(raw) as Map)
          : const {},
    );
  }

  /// Signs the user out: its session is forgotten, here and in the storage.
  Future<void> signOut() async {
    _session = null;
    _user = null;
    await _storage.save(null);
    _emit(null);
  }

  // ---------------------------------------------------------- Email codes

  /// Sends a link to [email] to reset its password, for
  /// [confirmPasswordReset]. Once done, the link leads to [continueUrl].
  Future<void> sendPasswordResetEmail(String email, {String? continueUrl}) =>
      _call('sendOobCode', {
        'requestType': 'PASSWORD_RESET',
        'email': email,
        'continueUrl': ?continueUrl,
      });

  /// Sends a link to the signed-in user's email, whose code
  /// [applyActionCode] applies, to verify it. Once done, the link leads to
  /// [continueUrl].
  Future<void> sendEmailVerification({String? continueUrl}) async =>
      _call('sendOobCode', {
        'requestType': 'VERIFY_EMAIL',
        'idToken': await _requireIdToken(),
        'continueUrl': ?continueUrl,
      });

  /// Sends a link to [newEmail] that changes the user's email to it once
  /// followed.
  Future<void> verifyBeforeUpdateEmail(
    String newEmail, {
    String? continueUrl,
  }) async => _call('sendOobCode', {
    'requestType': 'VERIFY_AND_CHANGE_EMAIL',
    'idToken': await _requireIdToken(),
    'newEmail': newEmail,
    'continueUrl': ?continueUrl,
  });

  /// Sends a link to [email] that signs it in, with
  /// [signInWithEmailLink]. The link leads to [continueUrl], which the app
  /// should handle.
  Future<void> sendSignInLinkToEmail(String email, String continueUrl) => _call(
    'sendOobCode',
    {'requestType': 'EMAIL_SIGNIN', 'email': email, 'continueUrl': continueUrl},
  );

  /// What the email action [code] is for, without using it.
  ///
  /// Throws an [AuthException] of `INVALID_OOB_CODE` or `EXPIRED_OOB_CODE`
  /// if it cannot be used.
  Future<ActionCodeInfo> checkActionCode(String code) async {
    var response = await _call('resetPassword', {'oobCode': code});
    return ActionCodeInfo(
      response['requestType'] as String,
      response['email'] as String,
      response['newEmail'] as String?,
    );
  }

  /// Sets the password to [newPassword], with the [code] of the link of
  /// [sendPasswordResetEmail].
  Future<void> confirmPasswordReset(String code, String newPassword) =>
      _call('resetPassword', {'oobCode': code, 'newPassword': newPassword});

  /// Applies an email verification or email change code.
  Future<void> applyActionCode(String code) async {
    await _call('update', {'oobCode': code});
    if (_session != null) await reload();
  }

  // ------------------------------------------------------------- Account

  /// Reads the signed-in user again from the server.
  Future<ParibaseUser> reload() async {
    var response = await _call('lookup', {'idToken': await _requireIdToken()});
    var users = response['users'] as List? ?? const [];
    if (users.isEmpty) throw AuthException(400, 'USER_NOT_FOUND');
    return _setUser(ParibaseUser.fromLookup(users.single as Map));
  }

  /// Changes the signed-in user's [displayName] and [photoUrl], or deletes
  /// them with [deleteDisplayName] and [deletePhotoUrl]; those left out are
  /// kept. Returns the user as changed.
  Future<ParibaseUser> updateProfile({
    String? displayName,
    String? photoUrl,
    bool deleteDisplayName = false,
    bool deletePhotoUrl = false,
  }) => _update({
    'displayName': ?displayName,
    'photoUrl': ?photoUrl,
    if (deleteDisplayName || deletePhotoUrl)
      'deleteAttribute': [
        if (deleteDisplayName) 'DISPLAY_NAME',
        if (deletePhotoUrl) 'PHOTO_URL',
      ],
  });

  /// Changes the password, which signs the user out of its other sessions.
  Future<ParibaseUser> updatePassword(String password) =>
      _update({'password': password});

  /// Gives an anonymous user an email and a password.
  Future<ParibaseUser> linkWithPassword(String email, String password) async =>
      _signedIn(
        await _call('signUp', {
          'idToken': await _requireIdToken(),
          'email': email,
          'password': password,
          'returnSecureToken': true,
        }),
      );

  /// Unlinks a provider, or `password`, from the user.
  Future<ParibaseUser> unlink(String providerId) => _update({
    'deleteProvider': [providerId],
  });

  /// Deletes the user, and signs it out.
  Future<void> delete() async {
    await _call('delete', {'idToken': await _requireIdToken()});
    await signOut();
  }

  Future<ParibaseUser> _update(Map<String, Object?> changes) async {
    var response = await _call('update', {
      'idToken': await _requireIdToken(),
      ...changes,
      'returnSecureToken': true,
    });
    if (response['idToken'] != null) _setSession(response);
    return reload();
  }

  // -------------------------------------------------------------- Tokens

  /// The ID token of the signed-in user, refreshed if it expires within
  /// [refreshMargin], or with [forceRefresh]; `null` without a user.
  Future<String?> getIdToken({bool forceRefresh = false}) async {
    var session = _session;
    if (session == null) return null;
    var soon = DateTime.now().add(refreshMargin);
    if (!forceRefresh && session.expiresAt.isAfter(soon)) {
      return session.idToken;
    }
    var refreshing = _refreshing;
    if (refreshing == null || !identical(refreshing.session, session)) {
      late Future<void> done;
      done = _refresh(session).whenComplete(() {
        if (identical(_refreshing?.done, done)) _refreshing = null;
      });
      refreshing = _refreshing = (session: session, done: done);
    }
    await refreshing.done;
    // The user may have signed out, or another signed in, meanwhile.
    return _session?.idToken;
  }

  Future<String> _requireIdToken() async =>
      await getIdToken() ?? (throw AuthException(400, 'MISSING_ID_TOKEN'));

  /// Refreshes [session], if it is still the current one when the server
  /// answers.
  Future<void> _refresh(Session session) async {
    var response = await _paribase.send(
      http.Request(
          'POST',
          _paribase.url('/securetoken.googleapis.com/v1/token', {
            'key': _paribase.apiKey,
          }),
        )
        ..bodyFields = {
          'grant_type': 'refresh_token',
          'refresh_token': session.refreshToken,
        },
    );
    var body = await _decode(response);
    // Signed out, or in as another user, meanwhile: the answer is stale.
    if (!identical(_session, session)) return;
    if (response.statusCode != 200) {
      var error = _error(response.statusCode, body);
      // A session that the server revoked is over.
      if (const {
        'INVALID_REFRESH_TOKEN',
        'TOKEN_EXPIRED',
        'USER_NOT_FOUND',
        'USER_DISABLED',
      }.contains(error.code)) {
        await signOut();
      }
      throw error;
    }
    body as Map;
    var refreshed = Session(
      uid: body['user_id'] as String,
      idToken: body['id_token'] as String,
      refreshToken: body['refresh_token'] as String,
      expiresAt: _expiry(body['expires_in']),
    );
    _session = refreshed;
    await _save();
  }

  // ------------------------------------------------------------- Helpers

  Future<ParibaseUser> _signedIn(Map<String, Object?> response) async {
    _setSession(response);
    return reload();
  }

  void _setSession(Map<String, Object?> response) {
    _session = Session(
      uid: response['localId'] as String,
      idToken: response['idToken'] as String,
      refreshToken: response['refreshToken'] as String,
      expiresAt: _expiry(response['expiresIn']),
    );
  }

  Future<ParibaseUser> _setUser(ParibaseUser user) async {
    _user = user;
    await _save();
    _emit(user);
    return user;
  }

  /// Tells [userChanges] of [user], unless the client was closed.
  void _emit(ParibaseUser? user) {
    if (!_changes.isClosed) _changes.add(user);
  }

  Future<void> _save() async {
    var session = _session;
    await _storage.save(session == null ? null : jsonEncode(session.toJson()));
  }

  static DateTime _expiry(Object? expiresIn) =>
      DateTime.now().add(Duration(seconds: int.tryParse('$expiresIn') ?? 3600));

  Future<Map<String, Object?>> _call(
    String method,
    Map<String, Object?> body,
  ) async {
    var response = await _paribase.send(
      http.Request(
          'POST',
          _paribase.url('/identitytoolkit.googleapis.com/v1/accounts:$method', {
            'key': _paribase.apiKey,
          }),
        )
        ..headers['content-type'] = 'application/json'
        ..body = jsonEncode(body),
    );
    var decoded = await _decode(response);
    if (response.statusCode != 200) throw _error(response.statusCode, decoded);
    return Map<String, Object?>.from(decoded as Map);
  }

  static Future<Object?> _decode(http.StreamedResponse response) async {
    var text = await response.stream.bytesToString();
    try {
      return jsonDecode(text);
    } on FormatException {
      return text;
    }
  }

  static AuthException _error(int statusCode, Object? body) {
    var error = body is Map ? body['error'] : null;
    var message = error is Map ? '${error['message']}' : '$body';
    return AuthException(statusCode, message);
  }

  /// Closes [userChanges]. [Paribase.close] calls it.
  Future<void> dispose() => _changes.close();
}
