import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';

import 'backlog.dart';
import 'errors.dart';
import 'paths.dart';
import 'security.dart';
import 'store.dart';
import 'values.dart';

/// The path of streams over a WebSocket.
const streamsPath = '/.streams';

/// The subprotocol of the protocol of `docs/api-spec.md`, 7.2.
const streamsProtocol = 'paribase.v1';

/// The GUID of RFC 6455, of the `Sec-WebSocket-Accept` of the handshake.
const _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/// Serves streams over a WebSocket at [streamsPath] (see
/// `docs/api-spec.md`, 7.2): one connection, many subscriptions.
class StreamSockets {
  final DatabaseStore? store;
  final DatabaseSecurity security;
  final Logger logger;

  /// How often the server pings each connection: one that does not answer
  /// a ping within as long is closed.
  final Duration pingInterval;

  /// How long a connection whose token stopped working waits for a new one
  /// before it is closed.
  final Duration reauthenticationTimeout;
  final int maxSubscriptions;
  final int maxMessageBytes;

  /// How much can wait to be sent to a client that takes nothing for
  /// [stallTimeout] before the connection is closed: see [Backlog].
  final int maxQueuedBytes;
  final Duration stallTimeout;

  final _sessions = <_Session>{};

  StreamSockets(
    this.store,
    this.security, {
    required this.logger,
    this.pingInterval = const Duration(seconds: 30),
    this.reauthenticationTimeout = const Duration(seconds: 60),
    this.maxSubscriptions = 100,
    this.maxMessageBytes = 64 * 1024,
    this.maxQueuedBytes = 1024 * 1024,
    this.stallTimeout = const Duration(seconds: 10),
  });

  /// The number of open connections.
  int get connections => _sessions.length;

  /// Upgrades [req] to a WebSocket of the protocol, and serves it until it
  /// closes. Throws a [DatabaseException] for a request that cannot be
  /// upgraded, before anything is sent.
  Future<void> handle(RequestContext req, ResponseContext res) async {
    var raw = req is HttpRequestContext ? req.rawRequest : null;
    if (raw == null ||
        res is! HttpResponseContext ||
        !WebSocketTransformer.isUpgradeRequest(raw)) {
      throw const DatabaseException.badRequest(
        'Streams at /.streams are served over a WebSocket.',
      );
    }
    var protocols = [
      for (var header in raw.headers['sec-websocket-protocol'] ?? const [])
        ...header.split(',').map((p) => p.trim()),
    ];
    if (!protocols.contains(streamsProtocol)) {
      throw const DatabaseException.badRequest(
        'A WebSocket of /.streams needs the subprotocol "$streamsProtocol".',
      );
    }
    var store = this.store;
    if (store == null) {
      throw const DatabaseException(503, 'The database is not available.');
    }
    // A 503 until the rules are read, for the client to try again.
    await security.rules.ready;

    // The handshake, as dart:io's WebSocketTransformer makes it, so that the
    // socket is kept: a client that does not read can then be cut off.
    var key = raw.headers.value('sec-websocket-key')!;
    var response = res.detach();
    // The framework leaves the request of a detached response open, as it
    // cannot tell when the connection ends.
    try {
      response
        ..statusCode = HttpStatus.switchingProtocols
        ..headers.add(HttpHeaders.connectionHeader, 'Upgrade')
        ..headers.add(HttpHeaders.upgradeHeader, 'websocket')
        ..headers.add(
          'Sec-WebSocket-Accept',
          base64.encode(sha1.convert(utf8.encode('$key$_webSocketGuid')).bytes),
        )
        ..headers.add('Sec-WebSocket-Protocol', streamsProtocol)
        ..headers.contentLength = 0;
      var socket = await response.detachSocket();
      var webSocket = WebSocket.fromUpgradedSocket(
        socket,
        protocol: streamsProtocol,
        serverSide: true,
        // dart:io refuses larger frames as it reads them, with 1002; the
        // limit of messages (1009) is checked as each one comes.
        maxPayloadLength: maxMessageBytes * 16,
      )..pingInterval = pingInterval;

      var session = _Session(this, store, webSocket, socket);
      _sessions.add(session);
      try {
        await session.run();
      } finally {
        _sessions.remove(session);
      }
    } finally {
      await req.close();
    }
  }

  /// Closes every connection with `1001`, as the server stops.
  Future<void> close() => Future.wait([
    for (var session in _sessions.toList())
      session.close(WebSocketStatus.goingAway, 'The server is stopping.'),
  ]);
}

/// What waits to be sent to a client, so that one that reads too slowly can
/// be told apart: the socket stops taking messages, which pauses [_messages].
///
/// The socket pauses only once it was given a message, in a later turn of the
/// event loop. So it is given little at a time, and the rest waits in
/// [_queue], where the [Backlog] counts it.
class _Outbox {
  final WebSocket _webSocket;
  final Backlog _backlog;
  final _messages = StreamController<String>();
  final _queue = Queue<String>();
  Timer? _settling;
  var _closed = false;
  late final Future<void> _sent;

  /// How much the socket is given at once, or one message that is larger.
  static const _batch = 64 * 1024;

  _Outbox(this._webSocket, this._backlog) {
    _messages
      ..onListen = _settle
      ..onResume = _settle;
    _sent = _webSocket.addStream(_messages.stream).catchError((Object _) {});
  }

  void send(Map<String, Object?> message) {
    if (_closed) return;
    var text = jsonEncode(message);
    if (_messages.isPaused || _settling != null || _queue.isNotEmpty) {
      _queue.add(text);
      _backlog.add(text.length);
      return;
    }
    _give(text);
  }

  void _give(String text) {
    _backlog.sending += text.length;
    _messages.add(text);
    _settle();
  }

  /// Goes on in the next turn of the event loop, if the socket is not paused
  /// then: it took what it was given.
  void _settle() => _settling ??= Timer(Duration.zero, _settled);

  void _settled() {
    _settling = null;
    if (_closed || _messages.isPaused) return;
    _backlog.sending = 0;
    while (_queue.isNotEmpty &&
        (_backlog.sending == 0 ||
            _backlog.sending + _queue.first.length <= _batch)) {
      var text = _queue.removeFirst();
      _backlog.remove(text.length);
      _give(text);
    }
    _backlog.progress();
  }

  /// Sends what waits, then closes the WebSocket with [code].
  Future<void> close(int code, String reason) async {
    if (_closed) return;
    _closed = true;
    _backlog.end();
    _settling?.cancel();
    _queue
      ..forEach(_messages.add)
      ..clear();
    await _messages.close();
    await _sent.timeout(const Duration(seconds: 5), onTimeout: () {});
    await _webSocket
        .close(code, reason)
        .timeout(const Duration(seconds: 5), onTimeout: () {});
  }

  /// Drops what waits, as the connection is cut off.
  void abandon() {
    _closed = true;
    _backlog.end();
    _settling?.cancel();
    _queue.clear();
  }
}

/// A connection, and its subscriptions.
class _Session {
  final StreamSockets server;
  final DatabaseStore store;
  final WebSocket webSocket;
  final Socket socket;
  late final _Outbox outbox;

  var requester = Requester.anonymous;
  final subscriptions = <String, _Subscription>{};

  /// Whether the token stopped working, until a new `auth` comes.
  var paused = false;
  Timer? _reauthentication, _expiry;
  StreamSubscription<String>? _userChanges;
  late final StreamSubscription<void> _rulesChanges;
  var _closed = false;

  _Session(this.server, this.store, this.webSocket, this.socket) {
    outbox = _Outbox(
      webSocket,
      Backlog(
        maxBytes: server.maxQueuedBytes,
        stallTimeout: server.stallTimeout,
        onStalled: _cutOff,
      ),
    );
  }

  DatabaseSecurity get security => server.security;

  Future<Object?> readDocument(List<String> keys) => store.read(keys);

  int get now => DateTime.now().millisecondsSinceEpoch;

  Future<void> run() async {
    _rulesChanges = security.rules.changes.listen(
      (_) => _checkAll().catchError(_failed),
    );
    try {
      await for (var message in webSocket) {
        if (_closed) break;
        await _receive(message);
      }
    } on WebSocketException {
      await close(WebSocketStatus.protocolError, 'Invalid frame.');
    } catch (e, st) {
      await _failed(e, st);
    } finally {
      await _stop();
    }
  }

  /// Closes the connection after an error, as of a check that the database
  /// failed: the client connects again, and is checked then.
  Future<void> _failed(Object e, StackTrace st) async {
    if (_closed) return;
    server.logger.warning('Stream socket failed', e, st);
    await close(WebSocketStatus.internalServerError, 'Internal error.');
  }

  Future<void> close(int code, String reason) async {
    if (_closed) return;
    await _stop();
    await outbox.close(code, reason);
  }

  /// Cuts off a client that stopped reading: the close frame would wait
  /// behind what it does not read.
  void _cutOff() {
    if (_closed) return;
    server.logger.info('A stream socket stopped reading, and was cut off.');
    outbox.abandon();
    unawaited(_stop());
    socket.destroy();
  }

  Future<void> _stop() async {
    if (_closed) return;
    _closed = true;
    _reauthentication?.cancel();
    _expiry?.cancel();
    await _rulesChanges.cancel();
    await _userChanges?.cancel();
    for (var subscription in subscriptions.values) {
      subscription.stop();
    }
    subscriptions.clear();
  }

  void send(Map<String, Object?> message) => outbox.send(message);

  void _error(String? id, DatabaseException e) => send({
    'type': 'error',
    'id': ?id,
    'status': e.statusCode,
    'message': e.message,
  });

  Future<void> _receive(Object? message) async {
    if (message is String && message.length > server.maxMessageBytes) {
      return close(WebSocketStatus.messageTooBig, 'The message is too large.');
    }
    Object? json;
    if (message is String) {
      try {
        json = jsonDecode(message);
      } on FormatException {
        json = null;
      }
    }
    if (json is! Map || json['type'] is! String) {
      return close(WebSocketStatus.protocolError, 'Invalid message.');
    }
    switch (json['type']) {
      case 'ping':
        send({'type': 'pong'});
      case 'auth':
        var token = json['token'];
        if (token != null && token is! String) {
          return close(WebSocketStatus.protocolError, 'Invalid token.');
        }
        await _authenticate(token as String?);
      case 'subscribe':
        await _subscribe(json['id'], json['path']);
      case 'unsubscribe':
        subscriptions.remove(json['id'])?.stop();
      default:
        await close(WebSocketStatus.protocolError, 'Unknown message type.');
    }
  }

  Future<void> _authenticate(String? token) async {
    Requester next;
    try {
      next = await security.authenticateToken(token);
    } on DatabaseException catch (e) {
      // The token is not at fault: the client is to connect again later.
      if (e.statusCode == 503) {
        return close(WebSocketStatus.internalServerError, e.message);
      }
      send({'type': 'auth', 'ok': false, 'message': e.message});
      return;
    }
    if (_closed) return;
    requester = next;
    _watchToken();
    send({'type': 'auth', 'ok': true});
    if (paused) {
      paused = false;
      _reauthentication?.cancel();
      // Each subscription starts again with the whole value, if it may.
      for (var subscription in subscriptions.values.toList()) {
        if (await _mayRead(subscription)) {
          _start(subscription);
        } else {
          _cancel(subscription);
        }
      }
    } else {
      await _checkAll();
    }
  }

  /// Follows the expiry and revocation of the requester's token.
  void _watchToken() {
    _expiry?.cancel();
    unawaited(_userChanges?.cancel());
    _userChanges = null;
    var uid = requester.uid;
    if (uid == null) return;
    var left = requester.expiresAt! * 1000 - now;
    _expiry = Timer(Duration(milliseconds: left.clamp(0, 1 << 31)), () {
      _revoke('The credential has expired.');
    });
    _userChanges = security.users?.changes
        .where((changed) => changed == uid || changed == UserStatuses.everyone)
        .listen((_) => _checkUser().catchError(_failed));
  }

  Future<void> _checkUser() async {
    if (!await security.isValid(requester)) {
      _revoke('The credential was revoked.');
    }
  }

  /// Pauses the subscriptions until a new token comes.
  void _revoke(String message) {
    if (paused || _closed) return;
    paused = true;
    _expiry?.cancel();
    for (var subscription in subscriptions.values) {
      subscription.stop();
    }
    send({'type': 'auth_revoked', 'message': message});
    _reauthentication = Timer(server.reauthenticationTimeout, () {
      close(WebSocketStatus.policyViolation, 'No new credential came.');
    });
  }

  Future<void> _subscribe(Object? id, Object? path) async {
    if (id is! String || id.isEmpty || id.length > 64) {
      return _error(
        null,
        const DatabaseException.badRequest(
          'A subscription needs an id of 1 to 64 characters.',
        ),
      );
    }
    if (subscriptions.containsKey(id)) {
      return _error(
        id,
        const DatabaseException.badRequest('The id is already used.'),
      );
    }
    if (subscriptions.length >= server.maxSubscriptions) {
      return _error(
        id,
        DatabaseException.badRequest(
          'A connection has at most ${server.maxSubscriptions} '
          'subscriptions.',
        ),
      );
    }
    List<String> keys;
    try {
      if (path is! String) {
        throw const DatabaseException.badRequest('A path is required.');
      }
      keys = splitPath(path, decode: false);
      checkPath(keys);
    } on DatabaseException catch (e) {
      return _error(id, e);
    }

    bool valid;
    try {
      await security.rules.ready;
      valid = await security.isValid(requester);
    } on DatabaseException catch (e) {
      return _error(id, e);
    }
    if (_closed) return;

    var subscription = _Subscription(this, id, keys);
    subscriptions[id] = subscription;
    // It starts once a new token comes.
    if (!valid) return _revoke('The credential was revoked.');
    if (!await _mayRead(subscription)) return _cancel(subscription);
    _start(subscription);
  }

  /// Starts [subscription], unless it was stopped while it was checked.
  void _start(_Subscription subscription) {
    if (!paused && subscriptions[subscription.id] == subscription) {
      subscription.start();
    }
  }

  Future<bool> _mayRead(_Subscription subscription) =>
      security.canRead(requester, subscription.keys, reader: readDocument);

  /// Cancels the subscriptions the rules do not allow now.
  Future<void> _checkAll() async {
    if (paused || _closed) return;
    for (var subscription in subscriptions.values.toList()) {
      if (!await _mayRead(subscription)) _cancel(subscription);
    }
  }

  void _cancel(_Subscription subscription) {
    subscription.stop();
    if (subscriptions[subscription.id] == subscription) {
      subscriptions.remove(subscription.id);
      send({'type': 'cancel', 'id': subscription.id});
    }
  }
}

/// A subscription of a connection: the changes at [keys], tagged with [id].
class _Subscription {
  final _Session session;
  final String id;
  final List<String> keys;
  StreamSubscription<PutEvent>? _watch;

  /// The events, sent one at a time, as some are checked against the data.
  Future<void> _sending = Future.value();
  var _generation = 0;

  _Subscription(this.session, this.id, this.keys);

  /// Starts following the path, with a `put` of the whole value first.
  void start() {
    stop();
    var generation = ++_generation;
    _watch = session.store
        .watch(keys)
        .listen(
          (event) {
            _sending = _sending
                .then((_) => _deliver(event, generation))
                .catchError(session._failed);
          },
          onError: (Object e, StackTrace st) {
            session.server.logger.warning(
              'Stream socket subscription failed: ${formatPath(keys)}',
              e,
              st,
            );
            stop();
            if (session.subscriptions.remove(id) != null) {
              session._error(
                id,
                const DatabaseException(503, 'The stream failed.'),
              );
            }
          },
        );
  }

  Future<void> _deliver(PutEvent event, int generation) async {
    if (generation != _generation || session._closed || session.paused) return;
    var security = session.security;
    // Rules that read the data are checked again before each event.
    if (security.readNeedsData(session.requester, keys) &&
        !await session._mayRead(this)) {
      session._cancel(this);
      return;
    }
    if (generation != _generation) return;
    session.send({
      'type': 'put',
      'id': id,
      'path': formatPath(event.path),
      'data': present(event.data),
    });
  }

  void stop() {
    _generation++;
    unawaited(_watch?.cancel());
    _watch = null;
  }
}
