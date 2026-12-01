/// An error of a database request, answered as `{"error": message}` with
/// [statusCode], as the Firebase Realtime Database does.
class DatabaseException implements Exception {
  final int statusCode;
  final String message;

  const DatabaseException(this.statusCode, this.message);

  const DatabaseException.badRequest(String message) : this(400, message);

  @override
  String toString() => 'DatabaseException($statusCode): $message';
}
