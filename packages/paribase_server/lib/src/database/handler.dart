import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart' show HttpResponseContext;
import 'package:http_parser/http_parser.dart';
import 'package:logging/logging.dart';

import 'backlog.dart';
import 'errors.dart';
import 'paths.dart';
import 'push_ids.dart';
import 'query.dart';
import 'rules.dart';
import 'security.dart';
import 'socket.dart';
import 'store.dart';
import 'values.dart';
import 'values.dart' as values show shallow;

/// Returned by [DatabaseApi._handle] for a stream, which is already sent.
const _streamed = Object();

/// How long a stream that ends waits for its client to read what was sent.
const _endTimeout = Duration(seconds: 5);

final _callbackName = RegExp(
  r'^[A-Za-z_$][A-Za-z0-9_$]*(\.[A-Za-z_$][A-Za-z0-9_$]*)*$',
);

/// Serves the Firebase Realtime Database REST API: every request whose path
/// ends in `.json` reads or writes the JSON tree of [store].
///
/// See `docs/api-spec.md` at the root of the repository.
class DatabaseApi {
  /// The tree, or `null` if the server is not connected to the database, when
  /// every request is a `503`.
  final DatabaseStore? store;

  /// Who makes requests, and what the rules let them do.
  final DatabaseSecurity security;

  /// The largest request body, in bytes.
  final int maxBodyBytes;

  /// The origins whose pages may call the API from a browser, by CORS:
  /// `auth.allowed_origins`, which the Auth API answers too.
  final Set<String> allowedOrigins;

  /// How long a stream can be without events before a `keep-alive` event is
  /// sent.
  final Duration keepAliveInterval;

  final PushIdGenerator _pushIds;
  final Logger _logger;

  /// The streams over a WebSocket, at `/.streams` (see `docs/api-spec.md`,
  /// 7.2).
  late final StreamSockets sockets;

  DatabaseApi(
    this.store, {
    required this.security,
    this.maxBodyBytes = 16 * 1024 * 1024,
    this.allowedOrigins = const {},
    this.keepAliveInterval = const Duration(seconds: 30),
    PushIdGenerator? pushIds,
    Logger? logger,
    Duration socketPingInterval = const Duration(seconds: 30),
    Duration socketReauthenticationTimeout = const Duration(seconds: 60),
    int socketMaxQueuedBytes = 1024 * 1024,
    Duration socketStallTimeout = const Duration(seconds: 10),
  }) : _pushIds = pushIds ?? PushIdGenerator(),
       _logger = logger ?? Logger('paribase.database') {
    sockets = StreamSockets(
      store,
      security,
      logger: _logger,
      pingInterval: socketPingInterval,
      reauthenticationTimeout: socketReauthenticationTimeout,
      maxQueuedBytes: socketMaxQueuedBytes,
      stallTimeout: socketStallTimeout,
    );
  }

  /// A request handler, for `app.fallback`. Requests whose path does not end
  /// in `.json` are left to the next handlers.
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    var path = req.uri?.path ?? '';
    if (path == streamsPath) {
      try {
        await sockets.handle(req, res);
      } on DatabaseException catch (e) {
        await _sendError(res, e.statusCode, e.message, pretty: false);
      }
      return false;
    }
    if (!path.endsWith('.json')) return true;

    if (_cors(req, res)) {
      res.statusCode = 204;
      await res.close();
      return false;
    }

    var query = req.uri?.queryParameters ?? const {};
    var pretty = false;
    try {
      pretty = _print(query) == 'pretty';
      if (path == '/.settings/rules.json') {
        _store;
        var requester = await security.authenticate(req, query);
        await _send(
          res,
          await _rules(req, _method(req, query), requester),
          method: 'GET',
          query: query,
          pretty: pretty,
        );
        return false;
      }
      var keys = parseRequestPath(path)!;
      var method = _method(req, query);
      // Without the database, a request is a 503 before its token is checked.
      _store;
      var requester = await security.authenticate(req, query);
      var response = await _handle(req, res, method, keys, query, requester);
      if (identical(response, _streamed)) return false;
      await _send(res, response, method: method, query: query, pretty: pretty);
    } on PreconditionFailed catch (e) {
      res.headers['etag'] = etagOf(e.current);
      await _sendError(res, 412, '', pretty: pretty, body: present(e.current));
    } on DatabaseException catch (e) {
      await _sendError(res, e.statusCode, e.message, pretty: pretty);
    } catch (e, st) {
      _logger.severe('Database request failed: ${req.method} $path', e, st);
      await _sendError(res, 500, 'Internal server error.', pretty: pretty);
    }
    return false;
  }

  Future<Object?> _handle(
    RequestContext req,
    ResponseContext res,
    String method,
    List<String> keys,
    Map<String, String> query,
    Requester requester,
  ) async {
    var wantsETag = req.headers?.value('x-firebase-etag') == 'true';
    var ifMatch = _ifMatch(req, method, keys);
    // One time for every server timestamp of the request.
    var now = DateTime.now().millisecondsSinceEpoch;

    if (method != 'GET' && DatabaseQuery.parse(query) != null) {
      throw const DatabaseException.badRequest(
        'Query parameters are only supported on a GET.',
      );
    }

    switch (method) {
      case 'GET':
        if ((req.headers?.value('accept') ?? '').contains(
          'text/event-stream',
        )) {
          await _stream(req, res, keys, query, requester);
          return _streamed;
        }
        var shallow = _flag(query, 'shallow');
        var filter = DatabaseQuery.parse(query);
        if (shallow && filter != null) {
          throw const DatabaseException.badRequest(
            'shallow cannot be used with query parameters.',
          );
        }
        var read = await security.checkRead(
          requester,
          keys,
          now: now,
          reader: _readDocument,
        );
        // The ETag is of the whole value, so the value is read whole for it.
        Object? value;
        if (read.hasDocument) {
          // The copy the rules were checked with.
          value = getAt(read.document, keys.sublist(2));
          if (shallow && !wantsETag) value = values.shallow(value);
        } else {
          value = await _store.read(keys, shallow: shallow && !wantsETag);
        }
        if (wantsETag) {
          res.headers['etag'] = etagOf(value);
          if (shallow) value = values.shallow(value);
        }
        if (filter != null) value = filter.apply(value);
        return present(value);

      case 'PUT':
        _notAtRoot(keys, method);
        var check = security.checkWrite(
          requester,
          [keys],
          now: now,
          root: _readDocument,
        );
        var value = _tableValue(
          keys,
          normalize(await _body(req), depth: keys.length, now: now),
        );
        var written = await _store.write([
          PathWrite(keys, value, ifMatch: ifMatch),
        ], check: check);
        if (wantsETag || ifMatch != null) {
          res.headers['etag'] = etagOf(written.single);
        }
        return present(written.single);

      case 'POST':
        _notAtRoot(keys, method);
        var id = _pushIds.next();
        var child = [...keys, id];
        checkPath(child);
        var check = security.checkWrite(
          requester,
          [child],
          now: now,
          root: _readDocument,
        );
        var value = normalize(await _body(req), depth: child.length, now: now);
        await _store.write([PathWrite(child, value)], check: check);
        return {'name': id};

      case 'PATCH':
        var body = await _body(req);
        if (body is! Map || body.isEmpty) {
          throw const DatabaseException.badRequest(
            'The data of a PATCH must be an object with at least one child.',
          );
        }
        var writes = <PathWrite>[];
        body.forEach((key, child) {
          var childKeys = [...keys, ...splitPath(key as String)];
          checkPath(childKeys);
          if (childKeys.length == keys.length) {
            throw const DatabaseException.badRequest(
              'The keys of a PATCH must not be empty.',
            );
          }
          writes.add(
            PathWrite(
              childKeys,
              _tableValue(
                childKeys,
                normalize(child, depth: childKeys.length, now: now),
              ),
            ),
          );
        });
        _checkNoOverlap(writes);
        // Every path must be allowed, or nothing is written.
        var check = security.checkWrite(
          requester,
          [for (var write in writes) write.keys],
          now: now,
          root: _readDocument,
        );
        var written = await _store.write(writes, check: check);
        // The body, with its server values replaced by what they wrote.
        var keysOfBody = body.keys.toList();
        return {
          for (var i = 0; i < writes.length; i++)
            keysOfBody[i]: present(written[i]),
        };

      case 'DELETE':
        _notAtRoot(keys, method);
        var check = security.checkWrite(
          requester,
          [keys],
          now: now,
          root: _readDocument,
        );
        await _store.write([
          PathWrite(keys, null, ifMatch: ifMatch),
        ], check: check);
        if (wantsETag || ifMatch != null) res.headers['etag'] = etagOf(null);
        return null;

      default:
        throw DatabaseException(405, 'The method $method is not supported.');
    }
  }

  /// How much of an event is written at once.
  static const _partBytes = 64 * 1024;

  /// Streams the changes at [keys] as server-sent events, until the client
  /// disconnects or the stream fails.
  Future<void> _stream(
    RequestContext req,
    ResponseContext res,
    List<String> keys,
    Map<String, String> query,
    Requester requester,
  ) async {
    await security.checkRead(
      requester,
      keys,
      now: DateTime.now().millisecondsSinceEpoch,
      reader: _readDocument,
    );
    if (DatabaseQuery.parse(query) != null) {
      throw const DatabaseException.badRequest(
        'Query parameters are not supported on streams yet.',
      );
    }
    if (_flag(query, 'shallow')) {
      throw const DatabaseException.badRequest(
        'shallow is not supported on streams.',
      );
    }
    if (res is! HttpResponseContext) {
      throw const DatabaseException.badRequest(
        'Streams are only served over HTTP/1.1.',
      );
    }

    // The first event is awaited before the response starts, so that an
    // error before it is an ordinary error response.
    var events = StreamIterator(_store.watch(keys));
    if (!await events.moveNext()) {
      throw StateError('The stream ended before its first event.');
    }

    // Written to the socket itself: dart:io does not tell a response that its
    // client disconnected, but the socket ends when it does. Without a length
    // or chunks, the body is all that comes until the connection closes.
    var raw = res.detach();
    raw
      ..statusCode = 200
      ..persistentConnection = false;
    // The headers set so far, such as those of CORS, which the detached
    // response does not send by itself.
    res.headers.forEach(raw.headers.set);
    raw.headers
      ..contentType = ContentType('text', 'event-stream', charset: 'utf-8')
      ..chunkedTransferEncoding = false
      ..set('cache-control', 'no-cache');
    Socket socket;
    try {
      socket = await raw.detachSocket(writeHeaders: true);
    } catch (_) {
      await events.cancel();
      await req.close();
      rethrow;
    }

    var closed = false;
    late Backlog backlog;
    void close() {
      if (closed) return;
      closed = true;
      backlog.end();
      events.cancel();
    }

    socket.listen((_) {}, onDone: close, onError: (Object _) => close());

    // A client that stopped reading is cut off: what is being written to it
    // would never complete.
    var cutOff = false;
    void cut() {
      cutOff = true;
      close();
      socket.destroy();
    }

    backlog = Backlog(
      maxBytes: sockets.maxQueuedBytes,
      stallTimeout: sockets.stallTimeout,
      onStalled: () {
        _logger.info('A stream was cut off: its client stopped reading.');
        cut();
      },
    );

    // Writes one at a time, as a socket cannot be written to while it is
    // flushed.
    Future<void> writing = Future.value();
    var lastWrite = DateTime.now();
    // The events not sent yet: those after the first wait, in the backlog. A
    // client that stops reading is cut off, as over a WebSocket, rather than
    // its events kept in memory without bound.
    var unsent = 0;
    void send(String event, Object? data) {
      if (closed) return;
      lastWrite = DateTime.now();
      var text = 'event: $event\ndata: ${jsonEncode(data)}\n\n';
      var waits = unsent++ > 0;
      if (waits) backlog.add(text.length);
      if (closed) return;
      writing = writing
          .then<void>((_) async {
            if (waits) backlog.remove(text.length);
            if (closed) return;
            // In parts, so that a client that takes long for a large event is
            // not taken for one that stopped reading.
            var bytes = utf8.encode(text);
            for (var i = 0; i < bytes.length; i += _partBytes) {
              socket.add(
                Uint8List.sublistView(
                  bytes,
                  i,
                  min(i + _partBytes, bytes.length),
                ),
              );
              await socket.flush();
              if (closed) return;
              backlog.progress();
            }
            unsent--;
          })
          .catchError((Object _) => close());
    }

    var ending = false;
    void put(PutEvent event) {
      if (ending) return;
      send('put', {
        'path': formatPath(event.path),
        'data': present(event.data),
      });
    }

    var keepAlive = Timer.periodic(keepAliveInterval ~/ 2, (_) {
      if (DateTime.now().difference(lastWrite) >= keepAliveInterval) {
        send('keep-alive', null);
      }
    });

    // The stream ends when the rules stop allowing the read (`cancel`), or
    // when its token expires or is revoked (`auth_revoked`).
    void end(String event, Object? data) {
      if (closed || ending) return;
      ending = true;
      send(event, data);
      // Closed once the event is written, which close would drop, or at once
      // if the client does not read it: it must get nothing more.
      writing = writing
          .timeout(_endTimeout, onTimeout: cut)
          .whenComplete(close);
    }

    // A check that fails, as the database does, ends the stream: the client
    // opens it again, and is checked then.
    Future<void> recheck(Future<void> Function() check) async {
      try {
        await check();
      } catch (e, st) {
        if (closed) return;
        _logger.warning('A stream could not be checked again.', e, st);
        close();
      }
    }

    var rulesChanged = security.rules.changes.listen(
      (_) => recheck(() async {
        if (!await security.canRead(requester, keys, reader: _readDocument)) {
          end('cancel', null);
        }
      }),
    );
    Timer? expiry;
    StreamSubscription<String>? userChanged;
    if (requester.uid case var uid?) {
      var left =
          requester.expiresAt! * 1000 - DateTime.now().millisecondsSinceEpoch;
      expiry = Timer(Duration(milliseconds: left.clamp(0, 1 << 31)), () {
        end('auth_revoked', 'The credential has expired.');
      });
      userChanged = security.users?.changes
          .where(
            (changed) => changed == uid || changed == UserStatuses.everyone,
          )
          .listen(
            (_) => recheck(() async {
              if (!await security.isValid(requester)) {
                end('auth_revoked', 'The credential was revoked.');
              }
            }),
          );
    }

    try {
      // What changed while the stream was opening, before it followed the
      // rules and the user.
      if (!await security.isValid(requester)) {
        end('auth_revoked', 'The credential was revoked.');
      } else if (!await security.canRead(
        requester,
        keys,
        reader: _readDocument,
      )) {
        end('cancel', null);
      }
      put(events.current);
      while (!ending && await events.moveNext()) {
        // Rules that read the data are checked again before each event: the
        // event that makes them stop allowing the read is not sent.
        if (security.readNeedsData(requester, keys) &&
            !await security.canRead(requester, keys, reader: _readDocument)) {
          end('cancel', null);
          break;
        }
        put(events.current);
      }
    } catch (e, st) {
      if (!closed) {
        _logger.warning('Database stream failed: ${formatPath(keys)}', e, st);
      }
    } finally {
      keepAlive.cancel();
      expiry?.cancel();
      await rulesChanged.cancel();
      await userChanged?.cancel();
      // The last event, as `cancel`, which close would drop.
      if (ending && !cutOff) await writing;
      close();
      if (!cutOff) await writing.timeout(_endTimeout, onTimeout: cut);
      socket.destroy();
      // The framework leaves the request of a detached response open, as it
      // cannot tell when the stream ends.
      await req.close();
    }
  }

  /// Reads or writes the rules, at `/.settings/rules.json`, for admin
  /// requests only.
  Future<Object?> _rules(
    RequestContext req,
    String method,
    Requester requester,
  ) async {
    if (!requester.admin) throw DatabaseSecurity.permissionDenied;
    switch (method) {
      case 'GET':
        await security.rules.ready;
        return jsonDecode(security.rules.current.source);
      case 'PUT':
        RuleSet rules;
        try {
          rules = RuleSet.parse(utf8.decode(await _bodyBytes(req)));
        } on RulesException catch (e) {
          throw DatabaseException.badRequest(e.message);
        } on FormatException {
          throw const DatabaseException.badRequest('The rules are not UTF-8.');
        }
        await security.rules.save(rules);
        return {'status': 'ok'};
      default:
        throw DatabaseException(
          405,
          'The rules can only be read (GET) and written (PUT).',
        );
    }
  }

  /// Reads a document, `[table, id]`, for the rules.
  Future<Object?> _readDocument(List<String> keys) => _store.read(keys);

  DatabaseStore get _store =>
      store ??
      (throw const DatabaseException(503, 'The database is not available.'));

  /// Answers CORS for the origins of [allowedOrigins], and returns whether
  /// the request is a preflight (`OPTIONS`), which the caller then answers
  /// with a `204`.
  ///
  /// Tokens are sent in the `Authorization` header or the `auth` parameter,
  /// not in cookies, so credentials are not allowed.
  bool _cors(RequestContext req, ResponseContext res) {
    var origin = req.headers?.value('origin');
    if (origin != null) res.headers['vary'] = 'Origin';
    var allowed = origin != null && allowedOrigins.contains(origin);
    if (allowed) {
      res.headers
        ..['access-control-allow-origin'] = origin
        // For conditional requests (`X-Firebase-ETag`, `if-match`).
        ..['access-control-expose-headers'] = 'ETag';
    }
    if (req.method != 'OPTIONS') return false;
    if (allowed) {
      res.headers
        ..['access-control-allow-methods'] =
            'GET, PUT, POST, PATCH, DELETE, OPTIONS'
        ..['access-control-max-age'] = '3600';
      var requested = req.headers?.value('access-control-request-headers');
      if (requested != null) {
        res.headers['access-control-allow-headers'] = requested;
      }
    }
    return true;
  }

  /// The method of the request, which a `POST` can override with the
  /// `X-HTTP-Method-Override` header or the `x-http-method-override`
  /// parameter.
  static String _method(RequestContext req, Map<String, String> query) {
    var method = req.originalMethod.toUpperCase();
    if (method != 'POST') return method;
    var override =
        req.headers?.value('x-http-method-override') ??
        query['x-http-method-override'];
    if (override == null) return method;
    override = override.toUpperCase();
    if (!const {'PUT', 'PATCH', 'DELETE'}.contains(override)) {
      throw DatabaseException.badRequest('Invalid method override: $override.');
    }
    return override;
  }

  /// The `if-match` header, which only a `PUT` or a `DELETE` of a path of at
  /// least two keys can have.
  static String? _ifMatch(
    RequestContext req,
    String method,
    List<String> keys,
  ) {
    var ifMatch = req.headers?.value('if-match')?.trim();
    if (ifMatch == null) return null;
    if (method != 'PUT' && method != 'DELETE') {
      throw const DatabaseException.badRequest(
        'if-match is only supported on a PUT or a DELETE.',
      );
    }
    if (keys.length < 2) {
      throw const DatabaseException.badRequest(
        'if-match is not supported on the root or a top-level key.',
      );
    }
    // ETags are sent unquoted, but a quoted one is accepted too.
    if (ifMatch.length >= 2 &&
        ifMatch.startsWith('"') &&
        ifMatch.endsWith('"')) {
      ifMatch = ifMatch.substring(1, ifMatch.length - 1);
    }
    return ifMatch;
  }

  static String? _print(Map<String, String> query) {
    var print = query['print'];
    if (print != null && print != 'pretty' && print != 'silent') {
      throw DatabaseException.badRequest('Invalid print parameter: $print.');
    }
    return print;
  }

  static bool _flag(Map<String, String> query, String name) {
    var value = query[name];
    if (value == null || value == 'false') return false;
    if (value == 'true') return true;
    throw DatabaseException.badRequest('Invalid $name parameter: $value.');
  }

  static void _notAtRoot(List<String> keys, String method) {
    if (keys.isEmpty) {
      throw DatabaseException(405, 'A $method at the root is not supported.');
    }
  }

  /// Checks that the value of a table, a path of one key, is an object.
  static Object? _tableValue(List<String> keys, Object? value) {
    if (keys.length == 1 && value != null && value is! Map) {
      throw DatabaseException.badRequest(
        'The value of a top-level key (${formatPath(keys)}) must be an '
        'object.',
      );
    }
    return value;
  }

  /// Checks that no path of [writes] is another one, or an ancestor of it.
  ///
  /// Sorted, a path comes right before those below it, so each is compared
  /// with the next only. It runs before the rules are checked, for anyone's
  /// request: the time and the memory it takes must not grow with the square
  /// of the number of paths, nor with the number of their keys.
  static void _checkNoOverlap(List<PathWrite> writes) {
    // Keys have no control characters, so the separator sorts before them.
    var paths = [for (var write in writes) '${write.keys.join('\u0000')}\u0000']
      ..sort();
    for (var i = 1; i < paths.length; i++) {
      if (paths[i].startsWith(paths[i - 1])) {
        _overlap(_keysOf(paths[i - 1]), _keysOf(paths[i]));
      }
    }
  }

  static List<String> _keysOf(String path) =>
      path.substring(0, path.length - 1).split('\u0000');

  static Never _overlap(List<String> ancestor, List<String> path) =>
      throw DatabaseException.badRequest(
        'Path ${formatPath(ancestor)} is an ancestor of ${formatPath(path)} '
        'in the same update.',
      );

  Future<Object?> _body(RequestContext req) async {
    var bytes = await _bodyBytes(req);
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const DatabaseException.badRequest(
        "Invalid data; couldn't parse JSON object, array, or value.",
      );
    }
  }

  Future<List<int>> _bodyBytes(RequestContext req) async {
    var bytes = <int>[];
    await for (var chunk in req.body ?? const Stream<List<int>>.empty()) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) {
        throw DatabaseException(
          413,
          'The data is larger than $maxBodyBytes bytes.',
        );
      }
    }
    return bytes;
  }

  Future<void> _send(
    ResponseContext res,
    Object? response, {
    required String method,
    required Map<String, String> query,
    required bool pretty,
  }) async {
    if (method != 'GET' && query['print'] == 'silent') {
      res.statusCode = 204;
      await res.close();
      return;
    }

    var json = _encode(response, pretty: pretty);
    var callback = method == 'GET' ? query['callback'] : null;
    var download = method == 'GET' ? query['download'] : null;
    if (callback != null && !_callbackName.hasMatch(callback)) {
      throw DatabaseException.badRequest('Invalid callback: $callback.');
    }

    res.statusCode = 200;
    if (download != null) {
      var name = download.replaceAll(RegExp(r'["\\\r\n]'), '_');
      res.headers['content-disposition'] = 'attachment; filename="$name"';
    }
    if (callback != null) {
      res.contentType = MediaType('application', 'javascript', {
        'charset': 'utf-8',
      });
      res.write('$callback($json);');
    } else {
      res.contentType = MediaType('application', 'json', {'charset': 'utf-8'});
      res.write(json);
    }
    await res.close();
  }

  /// Sends `{"error": message}`, or [body] if it is given.
  Future<void> _sendError(
    ResponseContext res,
    int statusCode,
    String message, {
    required bool pretty,
    Object? body,
  }) async {
    if (!res.isOpen) return;
    res.statusCode = statusCode;
    res.contentType = MediaType('application', 'json', {'charset': 'utf-8'});
    res.write(
      _encode(statusCode == 412 ? body : {'error': message}, pretty: pretty),
    );
    await res.close();
  }

  static String _encode(Object? value, {required bool pretty}) => pretty
      ? const JsonEncoder.withIndent('  ').convert(value)
      : jsonEncode(value);
}
