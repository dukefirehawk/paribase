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

/// The WebSocket that carries the streams of a [SenanginDatabase], opened
/// with the first stream and closed a while after the last.
class _StreamSocket {
  final SenanginDatabase _database;

  /// The streams, by the id of their subscription, and their paths.
  final _streams =
      <String, ({String path, StreamController<DatabaseEvent> controller})>{};
  var _next = 0;

  WebSocketChannel? _channel;

  /// Whether [_channel] is open and its credential was sent, so that
  /// subscriptions can be sent: until then, [_connect] sends them.
  var _ready = false;
  StreamSubscription<Object?>? _messages;
  StreamSubscription<SenanginUser?>? _userChanges;
  Timer? _idle, _refresh, _retry;
  var _failures = 0;
  var _authFailures = 0;
  var _disposed = false;

  /// How many connections were opened, for tests.
  var connectionsOpened = 0;

  _StreamSocket(this._database);

  Senangin get _senangin => _database._senangin;

  /// Follows [path] with [controller], and returns the subscription's id.
  String subscribe(String path, StreamController<DatabaseEvent> controller) {
    var id = 's${_next++}';
    _streams[id] = (path: path, controller: controller);
    _idle?.cancel();
    if (_channel == null) {
      _connect();
    } else if (_ready) {
      _send({'type': 'subscribe', 'id': id, 'path': path});
    }
    return id;
  }

  void unsubscribe(String id) {
    if (_streams.remove(id) == null) return;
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
    var url = _senangin.url('/.streams');
    url = url.replace(scheme: url.scheme == 'https' ? 'wss' : 'ws');
    var channel = WebSocketChannel.connect(url, protocols: ['senangin.v1']);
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
    _userChanges ??= _senangin.auth.userChanges.listen((_) => _authenticate());
    if (!await _authenticate() || _channel != channel) return;
    // The server handles messages in order: these come after the credential.
    _ready = true;
    for (var MapEntry(key: id, value: stream) in _streams.entries) {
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
          _senangin.adminKey ??
          await _senangin.auth.getIdToken(forceRefresh: forceRefresh);
    } catch (e) {
      if (e is SenanginException && !e.isTransient) {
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
    var session = _senangin.auth.session;
    if (_senangin.adminKey == null && session != null) {
      var refreshAt = session.expiresAt.subtract(_senangin.auth.refreshMargin);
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
        if (id != null) {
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

  /// Ends the stream [id] with [error].
  void _end(String? id, Object error) {
    var stream = _streams.remove(id);
    if (stream == null) return;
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
    var delay = Duration(
      milliseconds: min(
        1000 * pow(2, _failures++).toInt(),
        _database.maxReconnectDelay.inMilliseconds,
      ),
    );
    _retry?.cancel();
    _retry = Timer(delay, _connect);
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
