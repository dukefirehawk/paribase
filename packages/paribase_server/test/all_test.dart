import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_test/angel3_test.dart';
import 'package:paribase_server/paribase_server.dart';
import 'package:test/test.dart';

// Angel3 also includes facilities to make testing easier.
//
// `package:angel3_test` ships a client that can test
// both plain HTTP and WebSockets.
// Tests do not require your server to actually be mounted on a port,
// so they will run faster than they would in other frameworks, where you
// would have to first bind a socket, and then account for network latency.
void main() async {
  late TestClient client;

  setUp(() async {
    var app = Angel();
    await app.configure(configureServer);

    client = await connectTo(app);
  });

  tearDown(() async {
    await client.close();
  });

  test('index returns 200', () async {
    // Request a resource at the given path.
    var response = await client.get(Uri.parse('/'));

    // Expect a 200 response.
    expect(response, hasStatus(200));
  });

  test('the sample service of the template is not served', () async {
    for (var path in ['/api/sample', '/api/sample/1']) {
      var response = await client.get(Uri.parse(path));
      expect(response, hasStatus(404), reason: path);
    }
  });
}
