part of 'handler.dart';

/// The modes of action links, by the request type of their codes.
const _modes = {
  'PASSWORD_RESET': 'resetPassword',
  'VERIFY_EMAIL': 'verifyEmail',
  'VERIFY_AND_CHANGE_EMAIL': 'verifyAndChangeEmail',
  'EMAIL_SIGNIN': 'signIn',
};

/// The email actions of `docs/auth-spec.md`, 5.8 and 5.9: codes sent by
/// email to reset a password, verify or change an email, or sign in, and the
/// page their links lead to.
extension _EmailActions on AuthApi {
  EmailConfig get _emailConfig =>
      config.email ?? (throw AuthException.operationNotAllowed);

  // ---------------------------------------------------------- Sending codes

  Future<Map<String, Object?>> _sendOobCode(
    RequestContext req,
    Map<String, Object?> body,
    String apiKey,
  ) async {
    _emailConfig;
    var continueUrl = _continueUrl(body['continueUrl']);
    var type = body['requestType'];
    String email;
    switch (type) {
      case 'PASSWORD_RESET':
        if (!config.enabledSignInMethods.contains('password')) {
          throw AuthException.operationNotAllowed;
        }
        email = _email(body['email']);
        await _oobLimits(req, email);
        var user = await _store.userByEmail(email);
        // Without an account, nothing is sent, and the response is the same.
        if (user != null && user.provider == 'password' && !user.disabled) {
          await _issueCode(
            type as String,
            uid: user.uid,
            revocations: user.revocations,
            email: email,
            sendTo: email,
            apiKey: apiKey,
            continueUrl: continueUrl,
          );
        }
      case 'VERIFY_EMAIL':
        var (user, _) = await _userOf(body);
        email = user.email ?? (throw AuthException.missingEmail);
        await _oobLimits(req, email);
        await _issueCode(
          type as String,
          uid: user.uid,
          revocations: user.revocations,
          email: email,
          sendTo: email,
          apiKey: apiKey,
          continueUrl: continueUrl,
        );
      case 'VERIFY_AND_CHANGE_EMAIL':
        var (user, _) = await _userOf(body);
        var newEmail = _email(body['newEmail']);
        await _oobLimits(req, newEmail);
        var owner = await _store.userByEmail(newEmail);
        if (owner != null && owner.uid != user.uid) {
          throw AuthException.emailExists;
        }
        email = user.email ?? newEmail;
        await _issueCode(
          type as String,
          uid: user.uid,
          revocations: user.revocations,
          email: email,
          newEmail: newEmail,
          sendTo: newEmail,
          apiKey: apiKey,
          continueUrl: continueUrl,
        );
      case 'EMAIL_SIGNIN':
        if (!config.enabledSignInMethods.contains('email_link')) {
          throw AuthException.operationNotAllowed;
        }
        email = _email(body['email']);
        if (continueUrl == null) {
          throw const AuthException('MISSING_CONTINUE_URI');
        }
        await _oobLimits(req, email);
        // Sent with or without an account: signing in makes one.
        await _issueCode(
          type as String,
          email: email,
          sendTo: email,
          apiKey: apiKey,
          continueUrl: continueUrl,
        );
      default:
        throw const AuthException('INVALID_REQ_TYPE');
    }
    return {
      'kind': 'identitytoolkit#GetOobConfirmationCodeResponse',
      'email': email,
    };
  }

  Future<void> _oobLimits(RequestContext req, String email) async {
    var limits = config.rateLimits;
    await _limit(
      'oob:ip:${_ip(req)}',
      limits.sendOobCodePerIpPerHour,
      const Duration(hours: 1),
    );
    await _limit(
      'oob:email:$email',
      limits.sendOobCodePerEmailPerHour,
      const Duration(hours: 1),
    );
  }

  /// A `continueUrl`, if it is of an allowed origin: one of
  /// `auth.allowed_origins`, or of the issuer or the action page. Others are
  /// refused, so that links cannot send users anywhere.
  String? _continueUrl(Object? value) {
    if (value == null) return null;
    if (value is! String || !_isAllowedUrl(value)) {
      throw const AuthException(
        'UNAUTHORIZED_DOMAIN : Domain not allowlisted by project',
      );
    }
    return value;
  }

  bool _isAllowedUrl(String url) {
    var origin = _originOf(Uri.tryParse(url));
    if (origin == null) return false;
    return config.allowedOrigins.contains(origin) ||
        _originOf(Uri.tryParse(config.issuer)) == origin ||
        _originOf(Uri.tryParse(_actionUrl)) == origin;
  }

  /// The origin of [uri], or `null` if it has none, as one of an app's own
  /// scheme (`myapp://…`), of which `Uri.origin` throws.
  static String? _originOf(Uri? uri) =>
      uri != null &&
          (uri.isScheme('http') || uri.isScheme('https')) &&
          uri.host.isNotEmpty
      ? uri.origin
      : null;

  /// How long codes are valid, and the page their links lead to, also
  /// without email settings, for the links of admin requests.
  Duration get _codeLifetime =>
      config.email?.codeLifetime ?? const Duration(hours: 1);
  String get _actionUrl =>
      config.email?.actionUrl ?? '${config.issuer}/auth/action';

  /// Makes and stores a code, and returns its link. With [send], the link is
  /// sent to [sendTo] in the background, so that the response takes as long
  /// whether an email is sent or not.
  Future<String> _issueCode(
    String type, {
    String? uid,
    int revocations = 0,
    required String email,
    String? newEmail,
    required String sendTo,
    required String apiKey,
    String? continueUrl,
    bool send = true,
  }) async {
    var now = _now();
    var code = randomToken();
    await _store.saveOobCode(
      hashToken(code),
      OobCode(
        requestType: type,
        uid: uid,
        email: email,
        newEmail: newEmail,
        createdAt: epochSeconds(now),
        revocations: revocations,
        expiresAt: now.add(_codeLifetime).millisecondsSinceEpoch,
      ),
    );
    if (Random().nextInt(100) == 0) {
      unawaited(_store.deleteExpiredOobCodes().catchError((_) {}));
    }

    var action = Uri.parse(_actionUrl);
    var link = action.replace(
      queryParameters: {
        ...action.queryParameters,
        'mode': _modes[type]!,
        'oobCode': code,
        'apiKey': apiKey,
        'continueUrl': ?continueUrl,
        'lang': 'en',
      },
    );
    if (!send) return '$link';
    unawaited(
      _emailOf(
        type,
        sendTo,
        email,
        newEmail,
        '$link',
      ).then(_emailConfig.sender.send).catchError((Object e, StackTrace st) {
        _logger.severe('Sending an email failed', e, st);
      }),
    );
    return '$link';
  }

  Future<Email> _emailOf(
    String type,
    String to,
    String email,
    String? newEmail,
    String link,
  ) async {
    var project = config.projectId;
    var (subject, intro, action, ignore) = switch (type) {
      'PASSWORD_RESET' => (
        'Reset your password for $project',
        'Follow this link to reset your $project password for your $email '
            'account.',
        'Reset your password',
        "If you didn't ask to reset your password, you can ignore this email.",
      ),
      'VERIFY_EMAIL' => (
        'Verify your email for $project',
        'Follow this link to verify your email address, $email.',
        'Verify your email',
        "If you didn't ask to verify this address, you can ignore this email.",
      ),
      'VERIFY_AND_CHANGE_EMAIL' => (
        'Verify your new email for $project',
        'Follow this link to change the email of your $project account to '
            '$newEmail.',
        'Change your email',
        "If you didn't ask to change your email, you can ignore this email.",
      ),
      _ => (
        'Sign in to $project',
        'Follow this link to sign in to $project as $email.',
        'Sign in',
        "If you didn't ask to sign in with this email, you can ignore this "
            'email.',
      ),
    };
    var data = {
      'subject': subject,
      'intro': intro,
      'action': action,
      'link': link,
      'ignore': ignore,
    };
    return Email(
      to: to,
      subject: subject,
      text: '$intro\n\n$link\n\n$ignore\n',
      html: await _render('auth/email', data),
    );
  }

  // --------------------------------------------------------- Using codes

  /// The code [value], if it is valid and of one of [types], and its user.
  /// It is not used: see [AuthStore.takeOobCode].
  Future<(OobCode, AuthUser?)> _codeOf(Object? value, Set<String> types) async {
    if (value is! String || value.isEmpty) {
      throw const AuthException('INVALID_OOB_CODE');
    }
    var code =
        await _store.oobCode(hashToken(value)) ??
        (throw const AuthException('INVALID_OOB_CODE'));
    if (!types.contains(code.requestType)) {
      throw const AuthException('INVALID_OOB_CODE');
    }
    if (code.expiresAt <= _now().millisecondsSinceEpoch) {
      await _store.takeOobCode(hashToken(value));
      throw const AuthException('EXPIRED_OOB_CODE');
    }
    if (code.requestType == 'EMAIL_SIGNIN') return (code, null);

    var user =
        await _store.user(code.uid!) ??
        (throw const AuthException('INVALID_OOB_CODE'));
    // A code of an email the user does not have any more is stale. So is one
    // that takes over the account, by its password or email, made before the
    // user's tokens were revoked, as by a change of password: whoever asked
    // for it may be who the user locked out.
    if (user.email != code.email && user.email != null) {
      throw const AuthException('INVALID_OOB_CODE');
    }
    if (code.requestType != 'VERIFY_EMAIL' &&
        (code.createdAt < user.validSince ||
            code.revocations < user.revocations)) {
      throw const AuthException('INVALID_OOB_CODE');
    }
    if (user.disabled) throw AuthException.userDisabled;
    return (code, user);
  }

  static const _staleCode = AuthException('INVALID_OOB_CODE');

  /// Uses the code [value], which [_codeOf] checked: only one request can.
  Future<void> _take(Object? value) async {
    if (await _store.takeOobCode(hashToken(value as String)) == null) {
      throw const AuthException('INVALID_OOB_CODE');
    }
  }

  /// Frees [identities], which were unlinked from the user [uid].
  Future<void> _releaseIdentities(
    String uid,
    List<ProviderIdentity> identities,
  ) async {
    for (var identity in identities) {
      await _store.releaseIdentity(identity.providerId, identity.rawId, uid);
    }
  }

  Future<Map<String, Object?>> _resetPassword(Map<String, Object?> body) async {
    var newPassword = body['newPassword'];
    if (newPassword == null) {
      // A check of a code of any type, as `checkActionCode` of the SDKs makes.
      var (code, _) = await _codeOf(body['oobCode'], _modes.keys.toSet());
      return {
        'kind': 'identitytoolkit#ResetPasswordResponse',
        'email': code.email,
        'requestType': code.requestType,
        'newEmail': ?code.newEmail,
      };
    }

    if (!config.enabledSignInMethods.contains('password')) {
      throw AuthException.operationNotAllowed;
    }
    _checkPassword(newPassword);
    var (code, user) = await _codeOf(body['oobCode'], {'PASSWORD_RESET'});
    var hash = await hashPassword(
      newPassword as String,
      security: config.passwordSecurity,
    );
    await _take(body['oobCode']);
    var now = _now();
    // Whoever made an account of an email that was never verified may not be
    // its owner, who resets the password now: the identity providers they
    // linked stop working, as their password and sessions do.
    var unlinked = const <ProviderIdentity>[];
    await _store.updateUser(
      user!.uid,
      (u) {
        unlinked = u.emailVerified ? const [] : u.identities;
        return u.copyWith(
          passwordHash: hash,
          passwordUpdatedAt: now.millisecondsSinceEpoch,
          // Following the link shows that the user has the email.
          emailVerified: u.email == code.email ? true : u.emailVerified,
          identities: u.emailVerified ? null : const [],
          provider: u.emailVerified ? null : 'password',
          validSince: epochSeconds(now),
        );
      },
      revocations: user.revocations,
      revoked: _staleCode,
    );
    await _store.deleteRefreshTokens(user.uid);
    await _releaseIdentities(user.uid, unlinked);
    return {
      'kind': 'identitytoolkit#ResetPasswordResponse',
      'email': code.email,
      'requestType': 'PASSWORD_RESET',
    };
  }

  /// `accounts:update` with an `oobCode`: verifies an email, or changes it.
  Future<Map<String, Object?>> _applyActionCode(
    Map<String, Object?> body,
  ) async {
    var (code, user) = await _codeOf(body['oobCode'], {
      'VERIFY_EMAIL',
      'VERIFY_AND_CHANGE_EMAIL',
    });
    await _take(body['oobCode']);
    var now = _now();
    AuthUser updated;
    if (code.requestType == 'VERIFY_EMAIL') {
      updated = await _store.updateUser(user!.uid, (u) {
        if (u.email != code.email) {
          throw const AuthException('INVALID_OOB_CODE');
        }
        return u.copyWith(emailVerified: true);
      });
    } else {
      var newEmail = code.newEmail!;
      await _store.reserveEmail(newEmail, user!.uid);
      try {
        updated = await _store.updateUser(
          user.uid,
          (u) => u.copyWith(
            email: newEmail,
            emailVerified: true,
            validSince: epochSeconds(now),
          ),
          revocations: user.revocations,
          revoked: _staleCode,
        );
      } catch (_) {
        await _store.unreserveEmail(newEmail, user.uid);
        rethrow;
      }
      if (user.email != null && user.email != newEmail) {
        await _store.releaseEmail(user.email!, user.uid);
      }
      await _store.deleteRefreshTokens(user.uid);
    }
    return {
      'kind': 'identitytoolkit#SetAccountInfoResponse',
      'localId': updated.uid,
      'email': updated.email,
      'emailVerified': true,
    };
  }

  Future<Map<String, Object?>> _signInWithEmailLink(
    RequestContext req,
    Map<String, Object?> body,
  ) async {
    if (!config.enabledSignInMethods.contains('email_link')) {
      throw AuthException.operationNotAllowed;
    }
    if (body['idToken'] != null) {
      // Linking an email link to a signed-in user is not supported yet.
      throw AuthException.operationNotAllowed;
    }
    await _signInLimit(req);
    var email = _email(body['email']);
    var (code, _) = await _codeOf(body['oobCode'], {'EMAIL_SIGNIN'});
    if (code.email != email) {
      throw const AuthException(
        'INVALID_EMAIL : The email provided does not match the sign-in email '
        'address.',
      );
    }
    var existing = await _store.userByEmail(email);
    if (existing != null && existing.disabled) {
      throw AuthException.userDisabled;
    }
    await _take(body['oobCode']);

    var now = _now();
    var isNewUser = false;
    AuthUser? user = existing;
    for (var attempt = 0; user == null && attempt < 3; attempt++) {
      try {
        user = await _store.createUser(
          AuthUser(
            uid: newUid(),
            email: email,
            emailVerified: true,
            provider: 'password',
            validSince: epochSeconds(now),
            createdAt: now.millisecondsSinceEpoch,
          ),
        );
        isNewUser = user != null;
      } on AuthException catch (e) {
        // Made by another sign-in at the same time.
        if (e.message != AuthException.emailExists.message) rethrow;
        user = await _store.userByEmail(email);
      }
    }
    if (user == null) throw AuthException.internalError;
    // Whoever made an account of an email that was never verified may not be
    // its owner, who signs in now: their password, identity providers and
    // sessions stop working.
    var takenOver = false;
    var unlinked = const <ProviderIdentity>[];
    user = await _store.updateUser(user.uid, (u) {
      takenOver = !u.emailVerified;
      var next = u.copyWith(
        emailVerified: true,
        lastLoginAt: now.millisecondsSinceEpoch,
      );
      if (!takenOver) return next;
      unlinked = u.identities;
      return next.copyWith(
        passwordHash: null,
        identities: const [],
        provider: 'password',
        validSince: epochSeconds(now),
      );
    });
    if (takenOver) {
      await _store.deleteRefreshTokens(user.uid);
      await _releaseIdentities(user.uid, unlinked);
    }
    return {
      'kind': 'identitytoolkit#EmailLinkSigninResponse',
      'localId': user.uid,
      'email': user.email,
      'isNewUser': isNewUser,
      // Always, as Firebase does: the SDKs do not ask for them here.
      ...await _tokens(
        user,
        authTime: epochSeconds(now),
        signInProvider: 'password',
      ),
    };
  }

  // ---------------------------------------------------------- Action page

  /// The page of action links, `/auth/action`, for apps without their own:
  /// it applies email verifications and changes, asks for a new password,
  /// and sends email links on to the app.
  Future<void> _actionPage(RequestContext req, ResponseContext res) async {
    var parameters = req.method == 'POST'
        ? Uri.splitQueryString(await _bodyText(req))
        : req.uri?.queryParameters ?? const <String, String>{};
    var mode = parameters['mode'];
    var code = parameters['oobCode'];
    var apiKey = parameters['apiKey'] ?? '';
    var continueUrl = parameters['continueUrl'];
    if (continueUrl != null && !_isAllowedUrl(continueUrl)) continueUrl = null;

    // The code is in the URL: it is kept out of caches and of the Referer
    // sent to the pages linked from here.
    res.headers
      ..['cache-control'] = 'no-store'
      ..['referrer-policy'] = 'no-referrer'
      ..['x-frame-options'] = 'DENY'
      ..['content-security-policy'] =
          "default-src 'self'; style-src 'self' https://fonts.googleapis.com; "
          "font-src https://fonts.gstatic.com; form-action 'self'; "
          "frame-ancestors 'none'";

    Future<void> page(
      String title, {
      String? message,
      bool form = false,
      int statusCode = 200,
    }) async {
      res.statusCode = statusCode;
      res.contentType = MediaType('text', 'html', {'charset': 'utf-8'});
      res.write(
        await _render('auth/action', {
          'title': title,
          'message': message,
          'form': form,
          'oobCode': code ?? '',
          'apiKey': apiKey,
          'continueUrl': continueUrl,
          'minLength': config.passwordMinLength,
        }),
      );
      await res.close();
    }

    String explain(AuthException e) => switch (e.message) {
      'INVALID_OOB_CODE' ||
      'EXPIRED_OOB_CODE' => 'This link has expired or has already been used.',
      'EMAIL_EXISTS' => 'Another account already has this email.',
      'USER_DISABLED' => 'This account is disabled.',
      var m when m.startsWith('WEAK_PASSWORD') =>
        'The password must have at least ${config.passwordMinLength} '
            'characters.',
      _ => 'Something went wrong. Try again.',
    };

    if (!config.apiKeys.contains(apiKey) || store == null) {
      return await page('This link is not valid', statusCode: 400);
    }
    try {
      switch ((req.method, mode)) {
        case ('GET', 'resetPassword'):
          await _codeOf(code, {'PASSWORD_RESET'});
          return await page('Reset your password', form: true);
        case ('POST', 'resetPassword'):
          try {
            await _resetPassword({
              'oobCode': code,
              'newPassword': parameters['newPassword'] ?? '',
            });
          } on AuthException catch (e) {
            if (e.message.startsWith('WEAK_PASSWORD') ||
                e.message == 'MISSING_PASSWORD') {
              return await page(
                'Reset your password',
                message: explain(AuthException.weakPassword('')),
                form: true,
                statusCode: 400,
              );
            }
            rethrow;
          }
          return await page(
            'Your password has been changed',
            message: 'You can now sign in with your new password.',
          );
        case ('GET', 'verifyEmail'):
          await _applyActionCode({'oobCode': code});
          return await page('Your email has been verified');
        case ('GET', 'verifyAndChangeEmail'):
          var result = await _applyActionCode({'oobCode': code});
          return await page(
            'Your email has been changed',
            message: 'You can now sign in with ${result['email']}.',
          );
        case ('GET', 'signIn'):
          if (continueUrl == null) {
            return await page(
              'Open this link in the app',
              message: 'This link signs you in from the app that sent it.',
              statusCode: 400,
            );
          }
          // The app completes the sign-in with the parameters of the link,
          // as signInWithEmailLink of the SDKs reads them.
          var target = Uri.parse(continueUrl);
          res.redirect(
            target
                .replace(
                  queryParameters: {
                    ...target.queryParameters,
                    'apiKey': apiKey,
                    'mode': 'signIn',
                    'oobCode': ?code,
                    'continueUrl': continueUrl,
                    'lang': 'en',
                  },
                )
                .toString(),
            code: 303,
          );
          await res.close();
          return;
        default:
          return await page('This link is not valid', statusCode: 400);
      }
    } on AuthException catch (e) {
      return await page(
        'This link cannot be used',
        message: explain(e),
        statusCode: 400,
      );
    }
  }

  /// Renders the template [view] of `views/`, or, without a view engine, a
  /// plain page of its data.
  Future<String> _render(String view, Map<String, dynamic> data) async {
    var render = this.render;
    if (render != null) return await render(view, data);
    var escape = const HtmlEscape();
    var title = escape.convert('${data['title'] ?? data['subject'] ?? ''}');
    var body = [
      for (var name in ['message', 'intro'])
        if (data[name] != null) '<p>${escape.convert('${data[name]}')}</p>',
      if (data['link'] != null)
        '<p><a href="${escape.convert('${data['link']}')}">'
            '${escape.convert('${data['action']}')}</a></p>',
    ].join();
    return '<!DOCTYPE html><html><head><title>$title</title></head>'
        '<body><h1>$title</h1>$body</body></html>';
  }
}
