/// An error of the Auth API, answered in Google's format, whose [message] the
/// Firebase SDKs map to their error codes (see `docs/auth-spec.md`, 1.3).
class AuthException implements Exception {
  final String message;
  final int statusCode;

  /// Google's `status`, which some errors have, as `INVALID_ARGUMENT`.
  final String? status;

  const AuthException(this.message, {this.statusCode = 400, this.status});

  static const invalidApiKey = AuthException(
    'API key not valid. Please pass a valid API key.',
    status: 'INVALID_ARGUMENT',
  );
  static const invalidJson = AuthException(
    'Invalid JSON payload received.',
    status: 'INVALID_ARGUMENT',
  );
  static const invalidEmail = AuthException('INVALID_EMAIL');
  static const missingEmail = AuthException('MISSING_EMAIL');
  static const missingPassword = AuthException('MISSING_PASSWORD');
  static const emailExists = AuthException('EMAIL_EXISTS');
  static const invalidLoginCredentials = AuthException(
    'INVALID_LOGIN_CREDENTIALS',
  );
  static const userDisabled = AuthException('USER_DISABLED');
  static const userNotFound = AuthException('USER_NOT_FOUND');
  static const invalidIdToken = AuthException('INVALID_ID_TOKEN');
  static const tokenExpired = AuthException('TOKEN_EXPIRED');
  static const missingIdToken = AuthException('MISSING_ID_TOKEN');
  static const invalidRefreshToken = AuthException('INVALID_REFRESH_TOKEN');
  static const missingRefreshToken = AuthException('MISSING_REFRESH_TOKEN');
  static const invalidGrantType = AuthException('INVALID_GRANT_TYPE');
  static const invalidCustomToken = AuthException('INVALID_CUSTOM_TOKEN');
  static const credentialMismatch = AuthException('CREDENTIAL_MISMATCH');
  static const operationNotAllowed = AuthException('OPERATION_NOT_ALLOWED');
  static const tooManyAttempts = AuthException('TOO_MANY_ATTEMPTS_TRY_LATER');
  static const internalError = AuthException('INTERNAL_ERROR', statusCode: 500);
  static const unavailable = AuthException(
    'The authentication service is not available.',
    statusCode: 503,
    status: 'UNAVAILABLE',
  );
  static const httpsRequired = AuthException(
    'Requests must use HTTPS.',
    statusCode: 403,
    status: 'PERMISSION_DENIED',
  );
  static const notFound = AuthException('Not Found', statusCode: 404);
  static const invalidCredentials = AuthException(
    'Request had invalid authentication credentials.',
    statusCode: 401,
    status: 'UNAUTHENTICATED',
  );
  static const insufficientPermission = AuthException(
    'INSUFFICIENT_PERMISSION',
    statusCode: 403,
    status: 'PERMISSION_DENIED',
  );

  /// `WEAK_PASSWORD`, with Firebase's explanation.
  static AuthException weakPassword(String reason) =>
      AuthException('WEAK_PASSWORD : $reason');

  Map<String, Object?> toJson() => {
    'error': {
      'code': statusCode,
      'message': message,
      'errors': [
        {'message': message, 'domain': 'global', 'reason': 'invalid'},
      ],
      'status': ?status,
    },
  };

  @override
  String toString() => 'AuthException($statusCode): $message';
}
