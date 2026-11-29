/// An error of the Senangin server.
class SenanginException implements Exception {
  /// The HTTP status of the response.
  final int statusCode;
  final String message;

  const SenanginException(this.statusCode, this.message);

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
class AuthException extends SenanginException {
  final String code;

  AuthException(super.statusCode, super.message)
    : code = message.split(' : ').first.trim();
}

/// An error of the database API.
class DatabaseException extends SenanginException {
  const DatabaseException(super.statusCode, super.message);
}

/// A request that the rules do not allow, or a stream they stopped allowing.
class PermissionDeniedException extends DatabaseException {
  const PermissionDeniedException([String message = 'Permission denied'])
    : super(401, message);
}

/// A conditional write whose ETag did not match: the value changed since it
/// was read. [current] is the value now, and [etag] its ETag.
class PreconditionFailedException extends DatabaseException {
  final Object? current;
  final String etag;

  const PreconditionFailedException(this.current, this.etag)
    : super(412, 'The value changed since it was read.');
}
