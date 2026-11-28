import 'dart:async';
import 'dart:convert';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:http_parser/http_parser.dart';
import 'package:logging/logging.dart';

import 'errors.dart';
import 'paths.dart';
import 'push_ids.dart';
import 'store.dart';
import 'values.dart';

/// Parameters of later phases of the API, answered with a `400` until they
/// are implemented.
const _unsupportedParameters = {
  'orderBy',
  'limitToFirst',
  'limitToLast',
  'startAt',
  'startAfter',
  'endAt',
  'endBefore',
  'equalTo',
};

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

  final PushIdGenerator _pushIds;
  final Logger _logger;

  DatabaseApi(
    this.store, {
    this.maxBodyBytes = 16 * 1024 * 1024,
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
      var response = await _handle(req, method, keys, query);
      await _send(res, response, method: method, query: query, pretty: pretty);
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
    String method,
    List<String> keys,
    Map<String, String> query,
  ) async {
    for (var name in _unsupportedParameters) {
      if (query.containsKey(name)) {
        throw DatabaseException.badRequest('"$name" is not supported yet.');
      }
    }
    if (req.headers?.value('if-match') != null) {
      throw const DatabaseException.badRequest(
        'Conditional requests (if-match) are not supported yet.',
      );
    }

    switch (method) {
      case 'GET':
        if ((req.headers?.value('accept') ?? '').contains(
          'text/event-stream',
        )) {
          throw const DatabaseException.badRequest(
            'Streaming is not supported yet.',
          );
        }
        var shallow = _flag(query, 'shallow');
        return present(await _store.read(keys, shallow: shallow));

      case 'PUT':
        _notAtRoot(keys, method);
        var value = _tableValue(
          keys,
          normalize(await _body(req), depth: keys.length),
        );
        await _store.write([PathWrite(keys, value)]);
        return present(value);

      case 'POST':
        _notAtRoot(keys, method);
        var id = _pushIds.next();
        var child = [...keys, id];
        var value = normalize(await _body(req), depth: child.length);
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
              _tableValue(childKeys, normalize(child, depth: childKeys.length)),
            ),
          );
        });
        _checkNoOverlap(writes);
        await _store.write(writes);
        return body;

      case 'DELETE':
        _notAtRoot(keys, method);
        await _store.write([PathWrite(keys, null)]);
        return null;

      default:
        throw DatabaseException(405, 'The method $method is not supported.');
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

  Future<void> _sendError(
    ResponseContext res,
    int statusCode,
    String message, {
    required bool pretty,
  }) async {
    if (!res.isOpen) return;
    res.statusCode = statusCode;
    res.contentType = MediaType('application', 'json', {'charset': 'utf-8'});
    res.write(_encode({'error': message}, pretty: pretty));
    await res.close();
  }

  static String _encode(Object? value, {required bool pretty}) => pretty
      ? const JsonEncoder.withIndent('  ').convert(value)
      : jsonEncode(value);
}
