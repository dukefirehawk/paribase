import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'auth.dart' show ParibaseUser;
import 'errors.dart';
import 'paribase.dart';
import 'values.dart';

part 'socket.dart';

/// Values the server writes, in a value given to [DatabaseReference.set],
/// [DatabaseReference.update] or [DatabaseReference.push].
abstract final class ServerValue {
  /// The server's time, in milliseconds since the epoch.
  static const timestamp = {'.sv': 'timestamp'};

  /// The current number plus [by], added atomically by the server.
  static Map<String, Object> increment(num by) => {
    '.sv': {'increment': by},
  };
}

/// Returned by the handler of [DatabaseReference.runTransaction] to leave the
/// value as it is.
abstract final class Transaction {
  /// Returned by the handler to end the transaction without writing.
  static const abort = _Abort();
}

final class _Abort {
  const _Abort();
}

/// A value, and its ETag, as [DatabaseReference.getWithETag] returns it.
typedef ValueWithETag = ({Object? value, String etag});

/// A `put` or `patch` event of a stream: [data] at [path], relative to the
/// path of the stream.
class DatabaseEvent {
  /// `put`, or `patch`.
  final String type;

  /// Where [data] is, relative to the path of the stream: `/` for the whole
  /// value.
  final String path;

  /// For a `put`, the value at [path], or `null` if it was deleted. For a
  /// `patch`, a map of the children of [path] it replaces, by path.
  final Object? data;

  /// An event of [type], of [data] at [path].
  const DatabaseEvent(this.type, this.path, this.data);

  @override
  String toString() => 'DatabaseEvent($type, $path, $data)';
}

/// The Firebase Realtime Database–compatible API of the server (its
/// `docs/api-spec.md`), as the signed-in user, or as an admin with
/// [Paribase.adminKey].
class ParibaseDatabase {
  final Paribase _paribase;

  /// How long a stream waits before it reconnects, at most, after its
  /// connection failed: it doubles from a second up to this.
  Duration maxReconnectDelay = const Duration(seconds: 30);

  /// How streams follow the server: one WebSocket for all of them in
  /// browsers, and a server-sent events response per stream elsewhere, by
  /// default.
  StreamTransport transport = _inBrowser
      ? StreamTransport.webSocket
      : StreamTransport.serverSentEvents;

  /// How long the WebSocket of [StreamTransport.webSocket] stays open after
  /// its last stream ends.
  Duration socketIdleTimeout = const Duration(seconds: 30);

  late final _socket = _StreamSocket(this);

  /// How many WebSocket connections the streams opened, for tests.
  int get socketConnectionsOpened => _socket.connectionsOpened;

  /// The database API of [Paribase.database]: use that one rather than
  /// another.
  ParibaseDatabase(this._paribase);

  /// Closes the WebSocket of the streams. [Paribase.close] calls it.
  Future<void> dispose() => _socket.dispose();

  /// The reference of [path], as `users/alice`, or of the root.
  DatabaseReference ref([String path = '']) =>
      DatabaseReference._(this, keysOf(path));

  Future<Map<String, String>> _authorization({
    bool forceRefresh = false,
  }) async {
    var adminKey = _paribase.adminKey;
    if (adminKey != null) return {'authorization': 'Bearer $adminKey'};
    var token = await _paribase.auth.getIdToken(forceRefresh: forceRefresh);
    return {'authorization': ?(token == null ? null : 'Bearer $token')};
  }

  Uri _url(List<String> keys, [Map<String, String>? query]) =>
      _paribase.url('/${keys.map(Uri.encodeComponent).join('/')}.json', query);

  Future<http.Response> _request(
    String method,
    List<String> keys, {
    Map<String, String>? query,
    Object? body = _none,
    Map<String, String> headers = const {},
  }) async {
    var request = http.Request(method, _url(keys, query))
      ..headers.addAll({...await _authorization(), ...headers});
    if (!identical(body, _none)) request.body = jsonEncode(body);
    var response = await http.Response.fromStream(
      await _paribase.send(request),
    );
    if (response.statusCode == 200) return response;
    Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      decoded = response.body;
    }
    if (response.statusCode == 412) {
      throw PreconditionFailedException(
        decoded,
        response.headers['etag'] ?? 'null_etag',
      );
    }
    var message = decoded is Map ? '${decoded['error']}' : '$decoded';
    if (response.statusCode == 401 && message == 'Permission denied') {
      throw const PermissionDeniedException();
    }
    throw DatabaseException(response.statusCode, message);
  }
}

const _none = Object();

/// How long to wait before reconnecting after [failures] failed attempts: it
/// doubles from a second up to [max].
Duration reconnectDelay(int failures, Duration max) {
  // Bounded, as a power of two of more failures would overflow, to no wait.
  var delay = Duration(seconds: 1 << min(failures, 20));
  return delay < max ? delay : max;
}

/// A query of the children of a path (see the server's `docs/api-spec.md`,
/// 4.2). Its children are returned as an object, whose order is not
/// significant.
class Query {
  final ParibaseDatabase _database;
  final List<String> _keys;
  final Map<String, String> _parameters;

  const Query._(this._database, this._keys, [this._parameters = const {}]);

  Query _with(String name, Object? value) =>
      Query._(_database, _keys, {..._parameters, name: jsonEncode(value)});

  /// Orders the children by their value at [path], as `age` or
  /// `address/city`. Unlike Firebase, it needs no `.indexOn` rule.
  Query orderByChild(String path) => _with('orderBy', path);

  /// Orders the children by their keys.
  Query orderByKey() => _with('orderBy', r'$key');

  /// Orders the children by their values.
  Query orderByValue() => _with('orderBy', r'$value');

  /// Keeps the children from [value] on, in the order of the query.
  Query startAt(Object? value) => _with('startAt', value);

  /// Keeps the children after [value], in the order of the query.
  Query startAfter(Object? value) => _with('startAfter', value);

  /// Keeps the children up to [value], in the order of the query.
  Query endAt(Object? value) => _with('endAt', value);

  /// Keeps the children before [value], in the order of the query.
  Query endBefore(Object? value) => _with('endBefore', value);

  /// Keeps the children equal to [value], in the order of the query.
  Query equalTo(Object? value) => _with('equalTo', value);

  /// Keeps the first [limit] children, in the order of the query.
  Query limitToFirst(int limit) =>
      Query._(_database, _keys, {..._parameters, 'limitToFirst': '$limit'});

  /// Keeps the last [limit] children, in the order of the query.
  Query limitToLast(int limit) =>
      Query._(_database, _keys, {..._parameters, 'limitToLast': '$limit'});

  /// The children the query keeps, or `null`.
  Future<Object?> get() async => jsonDecode(
    (await _database._request('GET', _keys, query: _parameters)).body,
  );
}

/// The value at a path of the database.
class DatabaseReference extends Query {
  const DatabaseReference._(super.database, super.keys) : super._();

  /// The last key of the path, or `null` at the root.
  String? get key => _keys.isEmpty ? null : _keys.last;

  /// The path, as `/users/alice`.
  String get path => '/${_keys.join('/')}';

  /// The reference of the parent, or `null` at the root.
  DatabaseReference? get parent => _keys.isEmpty
      ? null
      : DatabaseReference._(_database, _keys.sublist(0, _keys.length - 1));

  /// The reference of the root of the database.
  DatabaseReference get root => DatabaseReference._(_database, const []);

  /// The reference of [path] below this one, as `name` or `address/city`.
  DatabaseReference child(String path) =>
      DatabaseReference._(_database, [..._keys, ...keysOf(path)]);

  /// The value, or `null`. With [shallow], each child that is an object is
  /// `true`.
  @override
  Future<Object?> get({bool shallow = false}) async => jsonDecode(
    (await _database._request(
      'GET',
      _keys,
      query: {if (shallow) 'shallow': 'true'},
    )).body,
  );

  /// The value, and its ETag, for [set] or [remove] with `ifMatch`.
  Future<ValueWithETag> getWithETag() async {
    var response = await _database._request(
      'GET',
      _keys,
      headers: {'x-firebase-etag': 'true'},
    );
    return (
      value: jsonDecode(response.body),
      etag: response.headers['etag'] ?? 'null_etag',
    );
  }

  /// Replaces the value by [value], and returns it as written, with its
  /// [ServerValue]s replaced. With [ifMatch], only if the value's ETag is
  /// still it: throws a [PreconditionFailedException] otherwise.
  Future<Object?> set(Object? value, {String? ifMatch}) async => jsonDecode(
    (await _database._request(
      'PUT',
      _keys,
      body: value,
      headers: {'if-match': ?ifMatch},
    )).body,
  );

  /// Replaces the children that [values] names, by path (`'a/b': 1`), and
  /// keeps the others. Every path is written, or none is.
  Future<Map<String, Object?>> update(Map<String, Object?> values) async =>
      Map<String, Object?>.from(
        jsonDecode(
          (await _database._request('PATCH', _keys, body: values)).body,
        ) as Map,
      );

  /// Adds [value] as a new child, under a key the server makes, which sorts
  /// by time, and returns its reference.
  Future<DatabaseReference> push([Object? value]) async {
    var response = await _database._request('POST', _keys, body: value);
    return child((jsonDecode(response.body) as Map)['name'] as String);
  }

  /// Deletes the value. With [ifMatch], only if its ETag is still it.
  Future<void> remove({String? ifMatch}) async {
    await _database._request('DELETE', _keys, headers: {'if-match': ?ifMatch});
  }

  /// Replaces the value by `update(current value)` atomically: if the value
  /// changed meanwhile, [update] runs again with the new value, up to
  /// [maxAttempts] times. Returns the value written, or the current one if
  /// [update] returns [Transaction.abort].
  ///
  /// It uses ETags, so it works at the paths that support them: below a
  /// top-level key.
  Future<Object?> runTransaction(
    Object? Function(Object? current) update, {
    int maxAttempts = 25,
  }) async {
    var (:value, :etag) = await getWithETag();
    var random = Random();
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      var next = update(value);
      if (identical(next, Transaction.abort)) return value;
      try {
        return await set(next, ifMatch: etag);
      } on PreconditionFailedException catch (e) {
        (value, etag) = (e.current, e.etag);
        // A little wait, so that concurrent transactions spread out.
        await Future<void>.delayed(
          Duration(milliseconds: random.nextInt(10 * (attempt + 1))),
        );
      }
    }
    throw const DatabaseException(
      409,
      'The transaction failed: the value kept changing.',
    );
  }

  /// The value, then the value after each change, while listened to.
  ///
  /// It follows the server's stream of the path, and reconnects when the
  /// connection fails. It fails with a [PermissionDeniedException] if the
  /// rules do not allow the read, or stop allowing it.
  Stream<Object?> get onValue {
    Object? tree;
    return onEvent.map((event) {
      var path = keysOf(event.path);
      if (event.type == 'put') {
        tree = setAt(tree, path, event.data);
      } else {
        for (var MapEntry(:key, :value) in (event.data as Map).entries) {
          tree = setAt(tree, [...path, ...keysOf('$key')], value);
        }
      }
      return present(tree);
    });
  }

  /// The events of the server's stream of the path: a `put` of the whole
  /// value, then one of each change. After a reconnection, a `put` of the
  /// whole value comes again.
  Stream<DatabaseEvent> get onEvent =>
      _database.transport == StreamTransport.webSocket
      ? _socketEvents()
      : _serverSentEvents();

  Stream<DatabaseEvent> _socketEvents() {
    late StreamController<DatabaseEvent> controller;
    String? id;
    controller = StreamController<DatabaseEvent>(
      onListen: () => id = _database._socket.subscribe(path, controller),
      onCancel: () {
        if (id != null) _database._socket.unsubscribe(id!);
      },
    );
    return controller.stream;
  }

  Stream<DatabaseEvent> _serverSentEvents() {
    late StreamController<DatabaseEvent> controller;
    StreamSubscription<String>? lines;
    var cancelled = false;
    var failures = 0;
    // Whether a token the server refused was replaced by a new one, since
    // the last event: it is done once.
    var tokenRetried = false;
    var refreshToken = false;
    // Declared first, as connect and reconnect call each other.
    late Future<void> Function() reconnect;

    Future<void> connect() async {
      if (cancelled) return;
      http.StreamedResponse response;
      try {
        var request = http.Request('GET', _database._url(_keys))
          ..headers.addAll({
            'accept': 'text/event-stream',
            ...await _database._authorization(forceRefresh: refreshToken),
          });
        refreshToken = false;
        response = await _database._paribase.send(request);
      } catch (e) {
        if (e is ParibaseException && !e.isTransient) {
          // No token can be had, as the session is over: the stream cannot
          // go on.
          controller.addError(e);
          await controller.close();
          return;
        }
        // The network or the server failed: again later.
        return reconnect();
      }
      if (cancelled) {
        response.stream.listen(null).cancel();
        return;
      }
      if (response.statusCode != 200) {
        String body;
        try {
          body = await response.stream.bytesToString();
        } catch (_) {
          // The connection was lost.
          return reconnect();
        }
        String? message;
        try {
          message = '${(jsonDecode(body) as Map)['error']}';
        } catch (_) {
          message = body;
        }
        if (response.statusCode == 401 && message != 'Permission denied') {
          // The token expired or was revoked: once with a new one.
          if (!tokenRetried) {
            tokenRetried = true;
            refreshToken = true;
            return connect();
          }
        }
        var error = response.statusCode == 401 && message == 'Permission denied'
            ? const PermissionDeniedException()
            : DatabaseException(response.statusCode, message);
        // The server, or a proxy in front of it, failed: again later.
        if (error.isTransient) return reconnect();
        controller.addError(error);
        await controller.close();
        return;
      }

      String? event;
      var data = StringBuffer();
      lines = response.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (line.startsWith('event:')) {
                event = line.substring(6).trim();
              } else if (line.startsWith('data:')) {
                if (data.isNotEmpty) data.write('\n');
                data.write(line.substring(5).trimLeft());
              } else if (line.isEmpty && event != null) {
                var name = event!, payload = jsonDecode('$data');
                event = null;
                data.clear();
                switch (name) {
                  case 'put' || 'patch':
                    failures = 0;
                    tokenRetried = false;
                    payload as Map;
                    controller.add(
                      DatabaseEvent(
                        name,
                        payload['path'] as String,
                        payload['data'],
                      ),
                    );
                  case 'cancel':
                    cancelled = true;
                    lines?.cancel();
                    controller.addError(const PermissionDeniedException());
                    controller.close();
                  case 'auth_revoked':
                    // Reconnected with a new token.
                    refreshToken = true;
                    lines?.cancel();
                    connect();
                }
              }
            },
            onError: (Object _) => reconnect(),
            onDone: reconnect,
            cancelOnError: true,
          );
    }

    reconnect = () async {
      if (cancelled) return;
      await Future<void>.delayed(
        reconnectDelay(failures++, _database.maxReconnectDelay),
      );
      await connect();
    };

    controller = StreamController<DatabaseEvent>(
      onListen: connect,
      onCancel: () async {
        cancelled = true;
        await lines?.cancel();
      },
    );
    return controller.stream;
  }

  @override
  String toString() => 'DatabaseReference($path)';
}
