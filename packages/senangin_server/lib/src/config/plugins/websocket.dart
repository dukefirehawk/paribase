import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_websocket/server.dart';

/// Serves WebSockets at `/ws`, which push the events of every service to the
/// clients connected, and let them call the services. There are no services
/// yet (see `services/services.dart`), so it has nothing to serve until one is
/// added.
///
/// With the changefeed of `RethinkService`, a client is told of every change
/// to a service's table, once, whoever made it: as `<path>::created`,
/// `::modified`, `::updated` or `::removed`.
///
/// The database API's live changes are not served here, but by server-sent
/// events and by the WebSocket of `/.streams`.
///
/// Read more here:
/// * https://pub.dev/packages/angel3_websocket
Future<void> configureServer(Angel app) async {
  var ws = AngelWebSocket(app);

  // Hooks the services, those mounted later too, to broadcast their events.
  await app.configure(ws.configureServer);
  app.all('/ws', ws.handleRequest);
}
