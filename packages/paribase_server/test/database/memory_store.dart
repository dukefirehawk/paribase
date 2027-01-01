import 'dart:async';

import 'package:paribase_server/src/database/database.dart';
import 'package:paribase_server/src/database/values.dart';

/// Users whose status cannot be read once [failing] is set.
class FailingUsers extends MemoryUserStatuses {
  var failing = false;

  @override
  Future<UserStatus?> status(String uid) async {
    if (failing) throw StateError('The database is away.');
    return super.status(uid);
  }
}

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
  Future<List<Object?>> write(
    List<PathWrite> writes, {
    DocumentCheck? check,
  }) async {
    var result = applyWrites(root, writes);
    if (check != null) {
      // Each document written, with the paths written in it; a table's
      // documents are written whole.
      var paths = <String, List<List<String>>>{};
      for (var write in writes) {
        if (write.keys.length == 1) {
          var table = getAt(result.value, write.keys);
          if (table is Map) {
            for (var id in table.keys) {
              paths['${write.keys.first}/$id'] = [const []];
            }
          }
        } else {
          paths
              .putIfAbsent('${write.keys[0]}/${write.keys[1]}', () => [])
              .add(write.keys.sublist(2));
        }
      }
      for (var MapEntry(:key, value: written) in paths.entries) {
        var document = key.split('/');
        await check(
          DocumentWrite(
            document,
            getAt(root, document),
            getAt(result.value, document),
            written,
          ),
        );
      }
    }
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
