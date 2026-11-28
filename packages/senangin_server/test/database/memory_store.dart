import 'dart:async';

import 'package:senangin_server/src/database/database.dart';
import 'package:senangin_server/src/database/values.dart';

/// The tree in memory, to test the API without a database.
///
/// Its streams send a `put` of the whole value at their path whenever it
/// changes.
class MemoryStore implements DatabaseStore {
  Object? root;

  /// The number of streams being followed.
  var watchers = 0;

  final _changes = StreamController<void>.broadcast(sync: true);

  @override
  Future<Object?> read(List<String> keys, {bool shallow = false}) async {
    var value = getAt(root, keys);
    return shallow ? _shallow(value) : value;
  }

  @override
  Future<List<Object?>> write(List<PathWrite> writes) async {
    var result = applyWrites(root, writes);
    root = result.value;
    _changes.add(null);
    return result.written;
  }

  @override
  Stream<PutEvent> watch(List<String> keys) {
    StreamSubscription<void>? changes;
    late StreamController<PutEvent> controller;
    Object? last;
    controller = StreamController<PutEvent>(
      onListen: () {
        watchers++;
        last = getAt(root, keys);
        controller.add(PutEvent(const [], last));
        changes = _changes.stream.listen((_) {
          var value = getAt(root, keys);
          if (canonicalJson(value) == canonicalJson(last)) return;
          last = value;
          controller.add(PutEvent(const [], value));
        });
      },
      onCancel: () {
        watchers--;
        return changes?.cancel();
      },
    );
    return controller.stream;
  }
}

Object? _shallow(Object? value) => shallow(value);
