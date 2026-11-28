import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart' show HttpResponseContext;
import 'package:http_parser/http_parser.dart';
import 'package:logging/logging.dart';

import 'errors.dart';
import 'paths.dart';
import 'push_ids.dart';
import 'query.dart';
import 'store.dart';
import 'values.dart';
import 'values.dart' as values show shallow;

/// Returned by [DatabaseApi._handle] for a stream, which is already sent.
const _streamed = Object();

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

  /// The largest request body, in bytes.
  final int maxBodyBytes;

  /// How long a stream can be without events before a `keep-alive` event is
  /// sent.
  final Duration keepAliveInterval;

  final PushIdGenerator _pushIds;
  final Logger _logger;

  DatabaseApi(
    this.store, {
    this.maxBodyBytes = 16 * 1024 * 1024,
    this.keepAliveInterval = const Duration(seconds: 30),
    PushIdGenerator? pushIds,
    Logger? logger,
  }) : _pushIds = pushIds ?? PushIdGenerator(),
       _logger = logger ?? Logger('senangin.database');

  /// A request handler, for `app.fallback`. Requests whose path does not end
  /// in `.json` are left to the next handlers.
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    var path = req.uri?.path ?? '';
    if (!path.endsWith('.json')) return true;

    var query = req.uri?.queryParameters ?? const {};
    var pretty = false;
    try {
      pretty = _print(query) == 'pretty';
      var keys = parseRequestPath(path)!;
      var method = _method(req, query);
      var response = await _handle(req, res, method, keys, query);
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
          await _stream(req, res, keys, query);
          return _streamed;
        }
        var shallow = _flag(query, 'shallow');
        var filter = DatabaseQuery.parse(query);
        if (shallow && filter != null) {
          throw const DatabaseException.badRequest(
            'shallow cannot be used with query parameters.',
          );
        }
        // The ETag is of the whole value, so the value is read whole for it.
        var value = await _store.read(keys, shallow: shallow && !wantsETag);
        if (wantsETag) {
          res.headers['etag'] = etagOf(value);
          if (shallow) value = values.shallow(value);
        }
        if (filter != null) value = filter.apply(value);
        return present(value);

      case 'PUT':
        _notAtRoot(keys, method);
        var value = _tableValue(
          keys,
          normalize(await _body(req), depth: keys.length, now: now),
        );
        var written = await _store.write([
          PathWrite(keys, value, ifMatch: ifMatch),
        ]);
        if (wantsETag || ifMatch != null) {
          res.headers['etag'] = etagOf(written.single);
        }
        return present(written.single);

      case 'POST':
        _notAtRoot(keys, method);
        var id = _pushIds.next();
        var child = [...keys, id];
        var value = normalize(await _body(req), depth: child.length, now: now);
        await _store.write([PathWrite(child, value)]);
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
        var written = await _store.write(writes);
        // The body, with its server values replaced by what they wrote.
        var keysOfBody = body.keys.toList();
        return {
          for (var i = 0; i < writes.length; i++)
            keysOfBody[i]: present(written[i]),
        };

      case 'DELETE':
        _notAtRoot(keys, method);
        await _store.write([PathWrite(keys, null, ifMatch: ifMatch)]);
        if (wantsETag || ifMatch != null) res.headers['etag'] = etagOf(null);
        return null;

      default:
        throw DatabaseException(405, 'The method $method is not supported.');
    }
  }

  /// Streams the changes at [keys] as server-sent events, until the client
  /// disconnects or the stream fails.
  Future<void> _stream(
    RequestContext req,
    ResponseContext res,
    List<String> keys,
    Map<String, String> query,
  ) async {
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
    raw.headers
      ..contentType = ContentType('text', 'event-stream', charset: 'utf-8')
      ..chunkedTransferEncoding = false
      ..set('cache-control', 'no-cache');
    Socket socket;
    try {
      socket = await raw.detachSocket(writeHeaders: true);
    } catch (_) {
      await events.cancel();
      rethrow;
    }

    var closed = false;
    void close() {
      if (closed) return;
      closed = true;
      events.cancel();
    }

    socket.listen((_) {}, onDone: close, onError: (Object _) => close());

    // Writes one at a time, as a socket cannot be written to while it is
    // flushed.
    Future<void> writing = Future.value();
    var lastWrite = DateTime.now();
    void send(String event, Object? data) {
      lastWrite = DateTime.now();
      var text = 'event: $event\ndata: ${jsonEncode(data)}\n\n';
      writing = writing
          .then((_) async {
            if (closed) return;
            socket.write(text);
            await socket.flush();
          })
          .catchError((Object _) => close());
    }

    void put(PutEvent event) => send('put', {
      'path': formatPath(event.path),
      'data': present(event.data),
    });

    var keepAlive = Timer.periodic(keepAliveInterval ~/ 2, (_) {
      if (DateTime.now().difference(lastWrite) >= keepAliveInterval) {
        send('keep-alive', null);
      }
    });

    try {
      put(events.current);
      while (await events.moveNext()) {
        put(events.current);
      }
    } catch (e, st) {
      if (!closed) {
        _logger.warning('Database stream failed: ${formatPath(keys)}', e, st);
      }
    } finally {
      keepAlive.cancel();
      close();
      await writing;
      socket.destroy();
    }
  }

  DatabaseStore get _store =>
      store ??
      (throw const DatabaseException(503, 'The database is not available.'));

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

  static void _checkNoOverlap(List<PathWrite> writes) {
    for (var a in writes) {
      for (var b in writes) {
        if (!identical(a, b) && isPrefixOf(a.keys, b.keys)) {
          throw DatabaseException.badRequest(
            'Path ${formatPath(a.keys)} is an ancestor of '
            '${formatPath(b.keys)} in the same update.',
          );
        }
      }
    }
  }

  Future<Object?> _body(RequestContext req) async {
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
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const DatabaseException.badRequest(
        "Invalid data; couldn't parse JSON object, array, or value.",
      );
    }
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
