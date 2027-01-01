part of 'handler.dart';

/// How long a redirect sign-in can take, from `createAuthUri` to
/// `signInWithIdp`.
const _idpSessionLifetime = Duration(minutes: 10);

/// Sign-in with identity providers (see `docs/auth-spec.md`, 5.13): with a
/// credential the client has, or with a redirect to the provider that the
/// server completes.
extension _IdentityProviders on AuthApi {
  IdentityProvider _provider(Object? id) =>
      config.providers[id] ??
      (throw const AuthException('INVALID_PROVIDER_ID'));

  /// `createAuthUri` of a `providerId`: starts a redirect sign-in, and
  /// returns the provider's page to send the user to.
  Future<Map<String, Object?>> _startRedirect(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    var provider = _provider(body['providerId']);
    await _signInLimit(req);
    var continueUri = body['continueUri'];
    if (continueUri == null) throw const AuthException('MISSING_CONTINUE_URI');
    var redirectUri = _continueUrl(continueUri)!;
    var scopes = '${body['oauthScope'] ?? ''}'
        .split(RegExp(r'[\s,]+'))
        .where((s) => s.isNotEmpty)
        .toList();

    var sessionId = randomToken();
    var request = AuthorizationRequest(
      state: randomToken(),
      nonce: randomToken(),
      codeVerifier: randomToken(48),
      redirectUri: redirectUri,
    );
    await _store.saveIdpSession(hashToken(sessionId), {
      'providerId': provider.id,
      'state': request.state,
      'nonce': request.nonce,
      'codeVerifier': request.codeVerifier,
      'redirectUri': redirectUri,
      'expiresAt': _now().add(_idpSessionLifetime).millisecondsSinceEpoch,
    });
    // Now and then, those of sign-ins that were never completed are deleted.
    if (Random().nextInt(100) == 0) {
      unawaited(_store.deleteExpiredIdpSessions().catchError((_) {}));
    }
    return {
      'kind': 'identitytoolkit#CreateAuthUriResponse',
      'authUri': '${await provider.authorizationUrl(request, scopes: scopes)}',
      'providerId': provider.id,
      'sessionId': sessionId,
    };
  }

  /// The profile of a `signInWithIdp`: of its `postBody` credential, or of
  /// the code its `requestUri` came back with from a redirect.
  Future<ProviderProfile> _profileOf(Map<String, Object?> body) async {
    var postBody = body['postBody'];
    if (postBody is String && postBody.isNotEmpty) {
      Map<String, String> credential;
      try {
        credential = Uri.splitQueryString(postBody);
      } on ArgumentError {
        throw invalidIdpResponse('invalid postBody');
      }
      return _provider(credential['providerId']).verifyCredential(credential);
    }

    var requestUri = Uri.tryParse('${body['requestUri'] ?? ''}');
    if (requestUri == null) throw const AuthException('MISSING_REQUEST_URI');
    var parameters = requestUri.queryParameters;
    if (parameters['error'] != null) {
      throw invalidIdpResponse('${parameters['error']}');
    }
    var code = parameters['code'], state = parameters['state'];
    var sessionId = body['sessionId'];
    if (code == null || state == null || sessionId is! String) {
      throw invalidIdpResponse('missing code, state or sessionId');
    }
    var session = await _store.takeIdpSession(hashToken(sessionId));
    if (session == null) throw invalidIdpResponse('unknown or used session');
    if ((session['expiresAt'] as num) <= _now().millisecondsSinceEpoch) {
      throw invalidIdpResponse('the sign-in took too long');
    }
    if (!constantTimeEquals(session['state'] as String, state)) {
      throw invalidIdpResponse('state mismatch');
    }
    var redirectUri = session['redirectUri'] as String;
    var expected = Uri.parse(redirectUri);
    if (_EmailActions._originOf(requestUri) != expected.origin ||
        requestUri.path != expected.path) {
      throw invalidIdpResponse('requestUri is not the continueUri');
    }
    return _provider(session['providerId']).exchangeCode(
      code,
      AuthorizationRequest(
        state: state,
        nonce: session['nonce'] as String,
        codeVerifier: session['codeVerifier'] as String,
        redirectUri: redirectUri,
      ),
    );
  }

  Future<Map<String, Object?>> _signInWithIdp(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    await _signInLimit(req);
    var profile = await _profileOf(body);
    var identity = ProviderIdentity(
      providerId: profile.providerId,
      rawId: profile.rawId,
      email: profile.email,
      displayName: profile.displayName,
      photoUrl: profile.photoUrl,
    );
    var now = _now();
    var linkedUser = await _store.userByIdentity(
      profile.providerId,
      profile.rawId,
    );

    AuthUser user;
    var isNewUser = false;
    if (body['idToken'] != null) {
      // Linking the identity to the signed-in user.
      var (current, _) = await _userOf(body);
      if (linkedUser != null && linkedUser.uid != current.uid) {
        throw const AuthException('FEDERATED_USER_ID_ALREADY_LINKED');
      }
      if (linkedUser == null) {
        if (current.identityOf(profile.providerId) != null) {
          throw const AuthException('PROVIDER_ALREADY_LINKED');
        }
        user = await _linkIdentity(current, identity, now);
      } else {
        user = linkedUser;
      }
    } else if (linkedUser != null) {
      if (linkedUser.disabled) throw AuthException.userDisabled;
      user = await _store.updateUser(
        linkedUser.uid,
        (u) => u.copyWith(
          lastLoginAt: now.millisecondsSinceEpoch,
          identities: [
            for (var i in u.identities)
              i.providerId == identity.providerId ? identity : i,
          ],
        ),
        revocations: linkedUser.revocations,
      );
    } else {
      // A new user, unless the provider's email is another account's: that
      // account must sign in and link the provider, as accounts are not
      // linked by email alone.
      var email = profile.emailVerified && profile.email != null
          ? normalizeEmail(profile.email!)
          : null;
      if (email != null && await _store.userByEmail(email) != null) {
        return _needConfirmation(profile, email);
      }
      var created = await _createIdpUser(identity, email, profile, now);
      if (created == null) return _needConfirmation(profile, email!);
      (user, isNewUser) = created;
      if (user.disabled) throw AuthException.userDisabled;
    }

    return {
      'kind': 'identitytoolkit#VerifyAssertionResponse',
      'providerId': profile.providerId,
      'federatedId': profile.rawId,
      'localId': user.uid,
      'email': user.email ?? profile.email,
      'emailVerified': user.email != null ? user.emailVerified : false,
      'displayName': ?(profile.displayName ?? user.displayName),
      'fullName': ?profile.displayName,
      'firstName': ?profile.firstName,
      'lastName': ?profile.lastName,
      'photoUrl': ?(profile.photoUrl ?? user.photoUrl),
      'rawUserInfo': jsonEncode(profile.raw),
      'isNewUser': isNewUser,
      if (body['returnIdpCredential'] == true) ...{
        'oauthIdToken': ?profile.idToken,
        'oauthAccessToken': ?profile.accessToken,
      },
      // Always, as Firebase does.
      ...await _tokens(
        user,
        authTime: epochSeconds(now),
        signInProvider: profile.providerId,
      ),
    };
  }

  /// The response of a sign-in whose email is another account's, which the
  /// SDKs throw as `account-exists-with-different-credential`.
  Map<String, Object?> _needConfirmation(
    ProviderProfile profile,
    String email,
  ) => {
    'kind': 'identitytoolkit#VerifyAssertionResponse',
    'providerId': profile.providerId,
    'federatedId': profile.rawId,
    'email': email,
    'needConfirmation': true,
    'rawUserInfo': jsonEncode(profile.raw),
  };

  /// Makes a user of [identity], or returns the user another sign-in made of
  /// it at the same time. Returns `null` if [email] was taken meanwhile.
  Future<(AuthUser, bool)?> _createIdpUser(
    ProviderIdentity identity,
    String? email,
    ProviderProfile profile,
    DateTime now,
  ) async {
    var uid = newUid();
    try {
      await _store.reserveIdentity(identity.providerId, identity.rawId, uid);
    } on AuthException catch (e) {
      if (e.message != 'FEDERATED_USER_ID_ALREADY_LINKED') rethrow;
      var other = await _store.userByIdentity(
        identity.providerId,
        identity.rawId,
      );
      if (other == null) rethrow;
      return (other, false);
    }
    try {
      var user = await _store.createUser(
        AuthUser(
          uid: uid,
          email: email,
          emailVerified: email != null,
          displayName: profile.displayName,
          photoUrl: profile.photoUrl,
          provider: identity.providerId,
          identities: [identity],
          validSince: epochSeconds(now),
          createdAt: now.millisecondsSinceEpoch,
          lastLoginAt: now.millisecondsSinceEpoch,
        ),
      );
      if (user == null) throw AuthException.internalError;
      return (user, true);
    } on AuthException catch (e) {
      await _store.releaseIdentity(identity.providerId, identity.rawId, uid);
      if (e.message == AuthException.emailExists.message) return null;
      rethrow;
    }
  }

  Future<AuthUser> _linkIdentity(
    AuthUser user,
    ProviderIdentity identity,
    DateTime now,
  ) async {
    var uid = user.uid;
    await _store.reserveIdentity(identity.providerId, identity.rawId, uid);
    try {
      return await _store.updateUser(uid, (u) {
        if (u.identityOf(identity.providerId) != null) {
          throw const AuthException('PROVIDER_ALREADY_LINKED');
        }
        return u.copyWith(
          identities: [...u.identities, identity],
          // An anonymous user given an identity is anonymous no more.
          provider: u.provider == 'anonymous' ? identity.providerId : null,
          displayName: u.displayName ?? identity.displayName,
          photoUrl: u.photoUrl ?? identity.photoUrl,
          lastLoginAt: now.millisecondsSinceEpoch,
        );
      }, revocations: user.revocations);
    } catch (_) {
      await _store.unreserveIdentity(identity.providerId, identity.rawId, uid);
      rethrow;
    }
  }
}
