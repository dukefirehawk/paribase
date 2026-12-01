/// An error of the PariBase server.
class ParibaseException implements Exception {
  /// The HTTP status of the response.
  final int statusCode;

  /// What the server said of the error, or the body of its response.
  final String message;

  /// An error of [statusCode], explained by [message].
  const ParibaseException(this.statusCode, this.message);

  /// Whether the request may succeed if made again later: the server failed
  /// (5xx), as a proxy in front of it does while it restarts, or asked for
  /// fewer requests (429).
  bool get isTransient => statusCode >= 500 || statusCode == 429;

  @override
  String toString() => '$runtimeType($statusCode): $message';
}

/// An error of the Auth API, of the Firebase Auth error [code], such as
/// `EMAIL_EXISTS` or `INVALID_LOGIN_CREDENTIALS`, and its explanation if it
/// has one (`WEAK_PASSWORD : Password should be at least 6 characters`).
class AuthException extends ParibaseException {
  /// The Firebase Auth error code: the [message] up to its explanation.
  final String code;

  /// An error of [statusCode], whose [message] starts with its [code].
  AuthException(super.statusCode, super.message)
    : code = message.split(' : ').first.trim();
}

/// An error of the database API.
class DatabaseException extends ParibaseException {
  /// An error of [statusCode], explained by [message].
  const DatabaseException(super.statusCode, super.message);
}

/// A request that the rules do not allow, or a stream they stopped allowing.
class PermissionDeniedException extends DatabaseException {
  /// A 401 error, of [message].
  const PermissionDeniedException([String message = 'Permission denied'])
    : super(401, message);
}

/// A conditional write whose ETag did not match: the value changed since it
/// was read. [current] is the value now, and [etag] its ETag.
class PreconditionFailedException extends DatabaseException {
  /// The value now, which the server returned.
  final Object? current;

  /// The ETag of [current], for another write with `ifMatch`.
  final String etag;

  /// A 412 error, of the [current] value and its [etag].
  const PreconditionFailedException(this.current, this.etag)
    : super(412, 'The value changed since it was read.');
}
