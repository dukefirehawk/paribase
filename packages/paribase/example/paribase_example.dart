// A tour of the PariBase client: it signs in, writes and reads the database,
// queries it, runs a transaction, and follows a stream.
//
// It needs a server with the Auth API and the database API turned on, and
// anonymous sign-in allowed, as the server's `contrib/deployment` runs it with
// these in its `.env`:
//
//   PARIBASE__AUTH__ENABLED=true
//   PARIBASE__AUTH__API_KEYS=[example-key]
//   PARIBASE__AUTH__SIGN_IN_METHODS=[password, anonymous]
//   PARIBASE__DATABASE__DEFAULT_RULES=authenticated
//
// and a signing key (see its README). Compose creates the database's tables;
// for a server run with `dart run bin/dev.dart`, create them first with
// `dart run bin/migrate.dart up`. Then, from this package:
//
//   dart run example/paribase_example.dart
//
// PARIBASE_URL and PARIBASE_API_KEY override the server's URL and API key.
import 'dart:async';
import 'dart:io';

import 'package:paribase/paribase.dart';

Future<void> main() async {
  var paribase = Paribase.connect(
    Platform.environment['PARIBASE_URL'] ?? 'http://localhost:3000',
    apiKey: Platform.environment['PARIBASE_API_KEY'] ?? 'example-key',
  );

  try {
    // Sign in. Requests to the database then carry the user's ID token, which
    // the client refreshes before it expires.
    var user = await paribase.auth.signInAnonymously();
    print('Signed in as ${user.uid}');

    // Write and read the user's own data.
    var profile = paribase.database.ref('users/${user.uid}');
    await profile.set({
      'name': 'Alice',
      'created': ServerValue.timestamp,
      'scores': {'monday': 12, 'tuesday': 30, 'wednesday': 21},
    });
    await profile.update({'name': 'Alice Tan', 'address/city': 'Ipoh'});
    print('Name: ${await profile.child('name').get()}');

    // Add children under keys the server makes, which sort by time.
    var notes = profile.child('notes');
    var first = await notes.push({'text': 'Buy milk'});
    await notes.push({'text': 'Call Bob'});
    print('Added note ${first.key}');

    // Query the children: the two best scores.
    var best = await profile
        .child('scores')
        .orderByValue()
        .limitToLast(2)
        .get();
    print('Best scores: $best');

    // Increment a counter atomically, even with other clients doing so.
    var visits = profile.child('visits');
    for (var i = 0; i < 3; i++) {
      await visits.runTransaction((current) => (current as int? ?? 0) + 1);
    }
    print('Visits: ${await visits.get()}');

    // Follow the notes: the value now, then after each change, whoever makes
    // it.
    var changes = 0;
    var done = Completer<void>();
    var subscription = notes.onValue.listen((value) {
      print('Notes: ${(value as Map?)?.length ?? 0}');
      if (++changes == 2) done.complete();
    }, onError: (Object e) => done.completeError(e));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await first.remove();
    await done.future.timeout(const Duration(seconds: 10));
    await subscription.cancel();

    // Clean up.
    await profile.remove();
    await paribase.auth.delete();
  } on AuthException catch (e) {
    // As OPERATION_NOT_ALLOWED if anonymous sign-in is not allowed.
    print('The Auth API refused: ${e.code}');
    exitCode = 1;
  } on PermissionDeniedException {
    print('The database rules do not let signed-in users in.');
    exitCode = 1;
  } finally {
    await paribase.close();
  }
}
