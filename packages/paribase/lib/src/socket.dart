part of 'database.dart';

/// How [DatabaseReference.onEvent] and [DatabaseReference.onValue] follow
/// the server.
enum StreamTransport {
  /// A server-sent events response per stream (the server's
  /// `docs/api-spec.md`, 7): the default on the Dart VM and in Flutter.
  serverSentEvents,

  /// One WebSocket for every stream (the server's `docs/api-spec.md`, 7.2):
  /// the default in browsers, whose HTTP clients do not stream responses.
  webSocket,
}

/// Whether the code runs in a browser.
const _inBrowser = bool.fromEnvironment('dart.library.js_interop');

/// A stream of a [_StreamSocket].
class _SocketStream {
  final String path;
  final StreamController<DatabaseEvent> controller;

  /// How often the server could not serve it since its last event, and the
  /// next try.
  var failures = 0;
  Timer? retry;

  _SocketStream(this.path, this.controller);
}

/// The WebSocket that carries the streams of a [ParibaseDatabase], opened
/// with the first stream and closed a while after the last.
class _StreamSocket {
  final ParibaseDatabase _database;

  /// The streams, by the id of their subscription, and their paths.
  final _streams = <String, _SocketStream>{};
  var _next = 0;

  WebSocketChannel? _channel;

  /// Whether [_channel] is open and its credential was sent, so that
  /// subscriptions can be sent: until then, [_connect] sends them.
  var _ready = false;
  StreamSubscription<Object?>? _messages;
  StreamSubscription<ParibaseUser?>? _userChanges;
  Timer? _idle, _refresh, _retry;
  var _failures = 0;
  var _authFailures = 0;
  var _disposed = false;

  /// How many connections were opened, for tests.
  var connectionsOpened = 0;

  _StreamSocket(this._database);

  Paribase get _paribase => _database._paribase;

  /// Follows [path] with [controller], and returns the subscription's id.
  String subscribe(String path, StreamController<DatabaseEvent> controller) {
    var id = 's${_next++}';
    _streams[id] = _SocketStream(path, controller);
    _idle?.cancel();
    if (_channel == null) {
      _connect();
    } else if (_ready) {
      _send({'type': 'subscribe', 'id': id, 'path': path});
    }
    return id;
  }

  void unsubscribe(String id) {
    var stream = _streams.remove(id);
    if (stream == null) return;
    stream.retry?.cancel();
    if (_ready) _send({'type': 'unsubscribe', 'id': id});
    if (_streams.isEmpty) {
      _idle?.cancel();
      _idle = Timer(_database.socketIdleTimeout, _close);
    }
  }

  void _send(Map<String, Object?> message) {
    try {
      _channel?.sink.add(jsonEncode(message));
    } catch (_) {
      // Closed: the reconnection subscribes again.
    }
  }

  Future<void> _connect() async {
    if (_disposed || _channel != null || _streams.isEmpty) return;
    _retry?.cancel();
    var url = _paribase.url('/.streams');
    url = url.replace(scheme: url.scheme == 'https' ? 'wss' : 'ws');
    var channel = WebSocketChannel.connect(url, protocols: ['paribase.v1']);
    _channel = channel;
    try {
      await channel.ready;
    } catch (_) {
      _channel = null;
      return _reconnect();
    }
    if (_disposed || _channel != channel) {
      unawaited(channel.sink.close());
      return;
    }
    connectionsOpened++;
    _messages = channel.stream.listen(
      _receive,
      onDone: _lost,
      onError: (Object _) => _lost(),
    );
    _userChanges ??= _paribase.auth.userChanges.listen((_) => _authenticate());
    if (!await _authenticate() || _channel != channel) return;
    // The server handles messages in order: these come after the credential.
    _ready = true;
    for (var MapEntry(key: id, value: stream) in _streams.entries) {
      stream.retry?.cancel();
      _send({'type': 'subscribe', 'id': id, 'path': stream.path});
    }
  }

  /// Sends the token of the signed-in user, or the admin key, and plans the
  /// next one before the token expires. Returns whether it was sent.
  ///
  /// It never throws, as it is called from timers and listeners.
  Future<bool> _authenticate({bool forceRefresh = false}) async {
    _refresh?.cancel();
    var channel = _channel;
    // Without a connection, the next one sends a token when it opens.
    if (channel == null) return false;
    String? token;
    try {
      token =
          _paribase.adminKey ??
          await _paribase.auth.getIdToken(forceRefresh: forceRefresh);
    } catch (e) {
      if (e is ParibaseException && !e.isTransient) {
        // The session is over: no stream can go on as its user.
        _failAll(e);
        return false;
      }
      // No token could be had, as the network or the server failed: connect
      // again later, which tries again.
      if (_channel == channel) _drop();
      return false;
    }
    if (_channel != channel) return false;
    _send({'type': 'auth', 'token': token});
    var session = _paribase.auth.session;
    if (_paribase.adminKey == null && session != null) {
      var refreshAt = session.expiresAt.subtract(_paribase.auth.refreshMargin);
      var wait = refreshAt.difference(DateTime.now());
      _refresh = Timer(wait.isNegative ? Duration.zero : wait, () {
        _authenticate();
      });
    }
    return true;
  }

  void _receive(Object? message) {
    Map<String, Object?> json;
    try {
      json = Map<String, Object?>.from(jsonDecode(message as String) as Map);
    } catch (_) {
      return;
    }
    var id = json['id'] as String?;
    var stream = id == null ? null : _streams[id];
    switch (json['type']) {
      case 'put' || 'patch':
        _failures = 0;
        stream?.failures = 0;
        stream?.controller.add(
          DatabaseEvent(
            json['type'] as String,
            json['path'] as String,
            json['data'],
          ),
        );
      case 'cancel':
        _end(id, const PermissionDeniedException());
      case 'error':
        var status = json['status'] as int? ?? 400;
        var text = json['message'] as String? ?? '';
        var error = status == 401 && text == 'Permission denied'
            ? const PermissionDeniedException()
            : DatabaseException(status, text);
        if (stream != null && error.isTransient) {
          _resubscribe(id!, stream);
        } else if (id != null) {
          _end(id, error);
        } else {
          _failAll(error);
        }
      case 'auth':
        if (json['ok'] == true) {
          _authFailures = 0;
        } else if (_authFailures++ == 0) {
          // Once with a new token, as one that just expired.
          _authenticate(forceRefresh: true);
        } else {
          _failAll(AuthException(401, '${json['message']}'));
        }
      case 'auth_revoked':
        _authenticate(forceRefresh: true);
    }
  }

  /// Subscribes [stream] again after a while, as the server could not serve it
  /// now: its database restarts, for example.
  void _resubscribe(String id, _SocketStream stream) {
    stream.retry?.cancel();
    stream.retry = Timer(
      reconnectDelay(stream.failures++, _database.maxReconnectDelay),
      () {
        // Without a connection, the next one subscribes every stream.
        if (!_ready || _streams[id] != stream) return;
        _send({'type': 'subscribe', 'id': id, 'path': stream.path});
      },
    );
  }

  /// Ends the stream [id] with [error].
  void _end(String? id, Object error) {
    var stream = _streams.remove(id);
    if (stream == null) return;
    stream.retry?.cancel();
    stream.controller.addError(error);
    stream.controller.close();
  }

  void _failAll(Object error) {
    for (var id in _streams.keys.toList()) {
      _end(id, error);
    }
    _close();
  }

  void _lost() {
    _messages?.cancel();
    _messages = null;
    _channel = null;
    _ready = false;
    _refresh?.cancel();
    _reconnect();
  }

  /// Closes the connection, and makes it again after a while.
  void _drop() {
    var channel = _channel;
    _lost();
    if (channel != null) unawaited(channel.sink.close(1000));
  }

  void _reconnect() {
    if (_disposed || _streams.isEmpty) return;
    _retry?.cancel();
    _retry = Timer(
      reconnectDelay(_failures++, _database.maxReconnectDelay),
      _connect,
    );
  }

  void _close() {
    _idle?.cancel();
    _refresh?.cancel();
    _retry?.cancel();
    unawaited(_messages?.cancel());
    _messages = null;
    // Without a connection, changes of the user need no new token.
    unawaited(_userChanges?.cancel());
    _userChanges = null;
    var channel = _channel;
    _channel = null;
    _ready = false;
    if (channel != null) unawaited(channel.sink.close(1000));
  }

  Future<void> dispose() async {
    _disposed = true;
    _close();
  }
}
