import 'dart:async';

import 'package:angel3_client/angel3_client.dart';
import 'package:angel3_client/io.dart' as rest;
import 'package:http/http.dart' as http;

import 'auth.dart';
import 'database.dart';

/// A client of a PariBase server: its [auth] API and its [database].
///
/// ```dart
/// var paribase = Paribase.connect('https://paribase.example.com', apiKey: '…');
/// await paribase.auth.signInWithPassword('alice@example.com', 'secret');
/// var name = await paribase.database.ref('users/alice/name').get();
/// ```
class Paribase {
  /// The HTTP client of `angel3_client`, of the server's base URL. Streams of
  /// the database need one that streams responses, as on the Dart VM and in
  /// Flutter: a browser's buffers them.
  final Angel client;

  /// The API key of the Auth API, of `auth.api_keys` on the server.
  final String apiKey;

  /// An admin key, of `auth.admin_keys`, for a backend: requests are made as
  /// an admin, which the database's rules do not limit, rather than as the
  /// signed-in user. Keep it out of client apps.
  final String? adminKey;

  /// The Firebase Auth–compatible API: sign-in, and the signed-in user.
  late final ParibaseAuth auth;

  /// The Firebase Realtime Database–compatible API, as the user that [auth]
  /// signed in, or as an admin with [adminKey].
  late final ParibaseDatabase database;

  /// A client of the server that [client] connects to, with the [apiKey] of
  /// its Auth API.
  ///
  /// [sessionStorage] keeps the signed-in user's session across restarts
  /// (see [ParibaseAuth.restore]); it is kept in memory without one. An ID
  /// token is refreshed [refreshMargin] before it expires.
  Paribase(
    this.client, {
    required this.apiKey,
    this.adminKey,
    SessionStorage? sessionStorage,
    Duration refreshMargin = const Duration(minutes: 5),
  }) {
    auth = ParibaseAuth(
      this,
      storage: sessionStorage,
      refreshMargin: refreshMargin,
    );
    database = ParibaseDatabase(this);
  }

  /// A client of the server at [baseUrl], over `angel3_client`'s REST client.
  /// See [Paribase.new] for the others.
  factory Paribase.connect(
    String baseUrl, {
    required String apiKey,
    String? adminKey,
    SessionStorage? sessionStorage,
    Duration refreshMargin = const Duration(minutes: 5),
  }) => Paribase(
    rest.Rest(baseUrl),
    apiKey: apiKey,
    adminKey: adminKey,
    sessionStorage: sessionStorage,
    refreshMargin: refreshMargin,
  );

  /// The URL of [path] on the server, with [query].
  Uri url(String path, [Map<String, String>? query]) {
    var base = client.baseUrl;
    var resolved = base.replace(
      path: '${base.path.replaceAll(RegExp(r'/+$'), '')}$path',
    );
    return query == null || query.isEmpty
        ? resolved
        : resolved.replace(queryParameters: query);
  }

  /// Sends [request] with [client], as is: the caller adds the headers of
  /// authorization.
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      client.send(request);

  /// Closes the streams of [database], [ParibaseAuth.userChanges], and
  /// [client]. The client cannot be used afterwards.
  Future<void> close() async {
    await database.dispose();
    await auth.dispose();
    await client.close();
  }
}
