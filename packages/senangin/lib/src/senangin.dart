import 'dart:async';

import 'package:angel3_client/angel3_client.dart';
import 'package:angel3_client/io.dart' as rest;
import 'package:http/http.dart' as http;

import 'auth.dart';
import 'database.dart';

/// A client of a Senangin server: its [auth] API and its [database].
///
/// ```dart
/// var senangin = Senangin.connect('https://senangin.example.com', apiKey: '…');
/// await senangin.auth.signInWithPassword('alice@example.com', 'secret');
/// var name = await senangin.database.ref('users/alice/name').get();
/// ```
class Senangin {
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

  late final SenanginAuth auth;
  late final SenanginDatabase database;

  Senangin(
    this.client, {
    required this.apiKey,
    this.adminKey,
    SessionStorage? sessionStorage,
    Duration refreshMargin = const Duration(minutes: 5),
  }) {
    auth = SenanginAuth(
      this,
      storage: sessionStorage,
      refreshMargin: refreshMargin,
    );
    database = SenanginDatabase(this);
  }

  /// A client of the server at [baseUrl], over `angel3_client`'s REST client.
  factory Senangin.connect(
    String baseUrl, {
    required String apiKey,
    String? adminKey,
    SessionStorage? sessionStorage,
    Duration refreshMargin = const Duration(minutes: 5),
  }) => Senangin(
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

  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      client.send(request);

  Future<void> close() async {
    await database.dispose();
    await auth.dispose();
    await client.close();
  }
}
