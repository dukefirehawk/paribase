import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:async/async.dart';
import 'package:senangin_server/src/database/database.dart';
import 'package:senangin_server/src/database/paths.dart';
import 'package:senangin_server/src/database/values.dart';
import 'package:test/test.dart';

/// An event of a stream.
typedef Event = ({String event, Object? data});

/// A client of a stream, which reads its events, and keeps the value they
/// build, as a Firebase client does.
class StreamClient {
  final HttpClient _http;
  final HttpClientResponse response;
  final StreamQueue<Event> _events;

  /// The value at the path of the stream, built from its `put` events.
  Object? value;

  StreamClient._(this._http, this.response, this._events);

  static Future<StreamClient> connect(
    Uri uri, {
    Map<String, String>? headers,
  }) async {
    var http = HttpClient();
    var request = await http.getUrl(uri);
    request.headers.set('accept', 'text/event-stream');
    headers?.forEach(request.headers.set);
    var response = await request.close();
    return StreamClient._(http, response, StreamQueue(_parse(response)));
  }

  static Stream<Event> _parse(Stream<List<int>> body) async* {
    String? event;
    Object? data;
    await for (var line
        in body.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith('event: ')) {
        event = line.substring(7);
      } else if (line.startsWith('data: ')) {
        data = jsonDecode(line.substring(6));
      } else if (line.isEmpty && event != null) {
        yield (event: event, data: data);
        event = null;
        data = null;
      }
    }
  }

  /// The next event.
  Future<Event> next() => _events.next.timeout(const Duration(seconds: 10));

  /// The next `put` event, which is applied to [value].
  Future<Map> nextPut() async {
    var event = await next();
    expect(event.event, 'put');
    var data = event.data as Map;
    value = setAt(value, splitPath(data['path'] as String), data['data']);
    return data;
  }

  /// Reads `put` events until [value] is [expected].
  Future<void> until(Object? expected) async {
    while (canonicalJson(value) != canonicalJson(expected)) {
      await nextPut();
    }
  }

  /// Whether the stream has no event in [time].
  Future<bool> isQuiet([
    Duration time = const Duration(milliseconds: 500),
  ]) async {
    try {
      await _events.peek.timeout(time);
      return false;
    } on TimeoutException {
      return true;
    }
  }

  /// Whether the server ended the stream, after the events read so far.
  Future<bool> get ended async =>
      !await _events.hasNext.timeout(const Duration(seconds: 10));

  void close() => _http.close(force: true);
}

/// Serves [store], and writes with a plain client.
class Server {
  final AngelHttp _http;
  final Uri base;
  final HttpClient _client = HttpClient();

  Server._(this._http, this.base);

  static Future<Server> start(
    DatabaseStore? store, {
    Duration keepAliveInterval = const Duration(seconds: 30),
    DatabaseSecurity? security,
    Set<String> allowedOrigins = const {},
  }) async {
    var app = Angel();
    app.fallback(
      DatabaseApi(
        store,
        security: security ?? DatabaseSecurity.allowAll(),
        keepAliveInterval: keepAliveInterval,
        allowedOrigins: allowedOrigins,
      ).handleRequest,
    );
    var http = AngelHttp(app);
    var server = await http.startServer('127.0.0.1', 0);
    return Server._(http, Uri.parse('http://127.0.0.1:${server.port}'));
  }

  Future<StreamClient> watch(String path, {Map<String, String>? headers}) =>
      StreamClient.connect(base.resolve(path), headers: headers);

  Future<int> send(
    String method,
    String path, [
    Object? body,
    Map<String, String>? headers,
  ]) async {
    var request = await _client.openUrl(method, base.resolve(path));
    headers?.forEach(request.headers.set);
    if (body != null) request.write(jsonEncode(body));
    var response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<void> close() async {
    _client.close(force: true);
    await _http.close();
  }
}
