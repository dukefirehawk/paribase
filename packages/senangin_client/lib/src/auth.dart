import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'errors.dart';
import 'senangin.dart';

/// A signed-in user, as the Auth API's `accounts:lookup` returns it.
class SenanginUser {
  final String uid;
  final String? email;
  final bool emailVerified;
  final String? displayName;
  final String? photoUrl;
  final bool disabled;

  /// The providers the user signs in with: `password`, `google.com`, …
  final List<String> providerIds;

  /// The custom claims an admin set.
  final Map<String, Object?> customClaims;

  const SenanginUser({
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

  factory SenanginUser.fromLookup(Map json) {
    var attributes = json['customAttributes'];
    return SenanginUser(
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
  String toString() => 'SenanginUser($uid, ${email ?? 'anonymous'})';
}

/// The tokens of a signed-in user.
class Session {
  final String uid;
  final String idToken;
  final String refreshToken;
  final DateTime expiresAt;

  const Session({
    required this.uid,
    required this.idToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  Map<String, Object?> toJson() => {
    'uid': uid,
    'idToken': idToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
  };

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
  Future<String?> load();

  /// Saves [session], or deletes it for `null`.
  Future<void> save(String? session);
}

/// A [SessionStorage] in memory.
class MemorySessionStorage implements SessionStorage {
  String? session;

  @override
  Future<String?> load() async => session;

  @override
  Future<void> save(String? session) async => this.session = session;
}

/// What an email action code is for, as [SenanginAuth.checkActionCode]
/// returns it.
class ActionCodeInfo {
  /// `PASSWORD_RESET`, `VERIFY_EMAIL`, `VERIFY_AND_CHANGE_EMAIL` or
  /// `EMAIL_SIGNIN`.
  final String operation;
  final String email;
  final String? newEmail;

  const ActionCodeInfo(this.operation, this.email, [this.newEmail]);
}

/// The result of a sign-in with an identity provider.
class ProviderSignIn {
  /// Whether a new user was made.
  final bool isNewUser;

  /// What the provider returned of the user.
  final Map<String, Object?> rawUserInfo;

  const ProviderSignIn({required this.isNewUser, required this.rawUserInfo});
}

/// The Firebase Auth–compatible API of the server (its
/// `docs/auth-spec.md`): sign-up and sign-in, the signed-in user's ID token,
/// which it refreshes before it expires, and the user's account.
class SenanginAuth {
  final Senangin _senangin;
  final SessionStorage _storage;

  /// How long before it expires an ID token is refreshed.
  final Duration refreshMargin;

  Session? _session;
  SenanginUser? _user;

  /// The refresh under way, of [Session], shared by the calls that need it.
  ({Session session, Future<void> done})? _refreshing;
  final _changes = StreamController<SenanginUser?>.broadcast();

  SenanginAuth(
    this._senangin, {
    SessionStorage? storage,
    this.refreshMargin = const Duration(minutes: 5),
  }) : _storage = storage ?? MemorySessionStorage();

  /// The signed-in user, or `null`.
  SenanginUser? get currentUser => _user;

  /// The tokens of the signed-in user, or `null`.
  Session? get session => _session;

  /// The user each time it signs in, changes, or signs out (`null`).
  Stream<SenanginUser?> get userChanges => _changes.stream;

  /// Signs the user of the stored session back in, and returns it, or `null`
  /// if there is none, or if it was revoked.
  ///
  /// If the server cannot be reached, or fails, it throws, and keeps the
  /// stored session, so that it can be tried again.
  Future<SenanginUser?> restore() async {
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

  Future<SenanginUser> signUp(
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

  Future<SenanginUser> signInAnonymously() async =>
      _signedIn(await _call('signUp', {'returnSecureToken': true}));

  Future<SenanginUser> signInWithPassword(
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
  Future<SenanginUser> signInWithCustomToken(String token) async => _signedIn(
    await _call('signInWithCustomToken', {
      'token': token,
      'returnSecureToken': true,
    }),
  );

  /// Signs in with the link of an email of [sendSignInLinkToEmail].
  Future<SenanginUser> signInWithEmailLink(String email, String link) async {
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

  Future<void> sendPasswordResetEmail(String email, {String? continueUrl}) =>
      _call('sendOobCode', {
        'requestType': 'PASSWORD_RESET',
        'email': email,
        'continueUrl': ?continueUrl,
      });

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

  Future<void> sendSignInLinkToEmail(String email, String continueUrl) => _call(
    'sendOobCode',
    {'requestType': 'EMAIL_SIGNIN', 'email': email, 'continueUrl': continueUrl},
  );

  Future<ActionCodeInfo> checkActionCode(String code) async {
    var response = await _call('resetPassword', {'oobCode': code});
    return ActionCodeInfo(
      response['requestType'] as String,
      response['email'] as String,
      response['newEmail'] as String?,
    );
  }

  Future<void> confirmPasswordReset(String code, String newPassword) =>
      _call('resetPassword', {'oobCode': code, 'newPassword': newPassword});

  /// Applies an email verification or email change code.
  Future<void> applyActionCode(String code) async {
    await _call('update', {'oobCode': code});
    if (_session != null) await reload();
  }

  // ------------------------------------------------------------- Account

  /// Reads the signed-in user again from the server.
  Future<SenanginUser> reload() async {
    var response = await _call('lookup', {'idToken': await _requireIdToken()});
    var users = response['users'] as List? ?? const [];
    if (users.isEmpty) throw AuthException(400, 'USER_NOT_FOUND');
    return _setUser(SenanginUser.fromLookup(users.single as Map));
  }

  Future<SenanginUser> updateProfile({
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
  Future<SenanginUser> updatePassword(String password) =>
      _update({'password': password});

  /// Gives an anonymous user an email and a password.
  Future<SenanginUser> linkWithPassword(String email, String password) async =>
      _signedIn(
        await _call('signUp', {
          'idToken': await _requireIdToken(),
          'email': email,
          'password': password,
          'returnSecureToken': true,
        }),
      );

  /// Unlinks a provider, or `password`, from the user.
  Future<SenanginUser> unlink(String providerId) => _update({
    'deleteProvider': [providerId],
  });

  /// Deletes the user, and signs it out.
  Future<void> delete() async {
    await _call('delete', {'idToken': await _requireIdToken()});
    await signOut();
  }

  Future<SenanginUser> _update(Map<String, Object?> changes) async {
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
    var response = await _senangin.send(
      http.Request(
          'POST',
          _senangin.url('/securetoken.googleapis.com/v1/token', {
            'key': _senangin.apiKey,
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

  Future<SenanginUser> _signedIn(Map<String, Object?> response) async {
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

  Future<SenanginUser> _setUser(SenanginUser user) async {
    _user = user;
    await _save();
    _emit(user);
    return user;
  }

  /// Tells [userChanges] of [user], unless the client was closed.
  void _emit(SenanginUser? user) {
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
    var response = await _senangin.send(
      http.Request(
          'POST',
          _senangin.url('/identitytoolkit.googleapis.com/v1/accounts:$method', {
            'key': _senangin.apiKey,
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

  Future<void> dispose() => _changes.close();
}
