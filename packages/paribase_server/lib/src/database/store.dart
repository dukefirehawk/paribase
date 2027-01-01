import 'dart:async';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import '../config/plugins/rethinkdb.dart' show ConnectionKeeper;
import 'errors.dart';
import 'rules.dart' show DocumentWrite;
import 'values.dart';
import 'values.dart' as values show shallow;
import 'watch.dart';

export 'watch.dart' show PutEvent;

/// A write of [value] at the path of [keys], which has at least one key.
///
/// The value is normalised (see [normalize]), so it can contain [Increment]s,
/// and the value of a path of one key, a table, is an object or `null`.
///
/// With [ifMatch], the write is made only if the ETag of the value it
/// replaces is [ifMatch], or fails with [PreconditionFailed].
class PathWrite {
  final List<String> keys;
  final Object? value;
  final String? ifMatch;

  const PathWrite(this.keys, this.value, {this.ifMatch});
}

/// Thrown by a write whose [PathWrite.ifMatch] is not the ETag of [current],
/// the value at its path.
class PreconditionFailed implements Exception {
  final Object? current;

  const PreconditionFailed(this.current);
}

/// Applies [writes], whose paths are relative to [value], to [value]: checks
/// their [PathWrite.ifMatch], and resolves their [Increment]s against the
/// value they replace.
///
/// Returns the new value, and the value each write wrote at its path.
({Object? value, List<Object?> written}) applyWrites(
  Object? value,
  List<PathWrite> writes,
) {
  var written = <Object?>[];
  var copies = Set<Object>.identity();
  for (var write in writes) {
    var current = getAt(value, write.keys);
    if (write.ifMatch != null && etagOf(current) != write.ifMatch) {
      throw PreconditionFailed(current);
    }
    var resolved = resolveIncrements(write.value, current);
    written.add(resolved);
    value = setAt(value, write.keys, resolved, copies: copies);
  }
  return (value: value, written: written);
}

/// Checks a write of a document against the rules, with its value before
/// and after, and throws if they do not allow it (see `docs/api-spec.md`,
/// 8.3).
typedef DocumentCheck = FutureOr<void> Function(DocumentWrite write);

/// The JSON tree of the database.
abstract class DatabaseStore {
  /// The value at the path of [keys], or `null`. With [shallow], each child
  /// that is an object is `true`.
  Future<Object?> read(List<String> keys, {bool shallow = false});

  /// Applies [writes], none of whose paths is the ancestor of another, and
  /// returns the value each wrote at its path, with its [Increment]s
  /// resolved.
  ///
  /// Each document is written atomically, its [PathWrite.ifMatch] checked and
  /// its increments resolved in the same operation, but the writes of several
  /// documents are not. [PathWrite.ifMatch] is not supported on a table.
  ///
  /// With [check], each document written is checked, in the same atomic
  /// operation as its write. Writes of several documents are first checked
  /// against every document as it is, so that a write [check] refuses writes
  /// nothing.
  Future<List<Object?>> write(List<PathWrite> writes, {DocumentCheck? check});

  /// Follows the value at the path of [keys]: the first event is a `put` at
  /// `/` with the whole value, and each after it a `put` of a change. The
  /// stream ends only with an error, or when its subscription is cancelled.
  Stream<PutEvent> watch(List<String> keys);
}

/// Stores the tree in RethinkDB: each child of the root is a table, and each
/// child of a table a document `{"id": <key>, "value": <value>}`.
class RethinkStore implements DatabaseStore {
  final Connection _connection;

  /// The connection given, or the one that replaced it.
  Connection get connection => ConnectionKeeper.currentOf(_connection);
  final RethinkDb r;

  /// The database of [connection], whose tables [watch] follows.
  final String database;

  /// Whether a write under a table that does not exist creates it. If not,
  /// the write fails with a `404`.
  final bool autoCreateTables;

  /// How many times a document is read again and its write retried, when it
  /// was changed by another write in between.
  final int maxAttempts;

  RethinkStore(
    this._connection,
    this.r, {
    required this.database,
    this.autoCreateTables = false,
    this.maxAttempts = 50,
  });

  static const _conflict = 'paribase:conflict';

  /// [table] of [database].
  Table _table(String table) => r.db(database).table(table);

  /// The tables being created, by name: RethinkDB lets concurrent
  /// `tableCreate`s of one name make several tables, so the writes of this
  /// store that find a table missing wait for one creation.
  final _creating = <String, Future<void>>{};

  @override
  Future<Object?> read(List<String> keys, {bool shallow = false}) async {
    if (keys.isEmpty) {
      var result = <String, Object?>{};
      for (var table in await _tables()) {
        var value = shallow
            ? (await _isEmpty(table) ? null : true)
            : await _readTable(table);
        if (value != null) result[table] = value;
      }
      return result.isEmpty ? null : result;
    }

    if (keys.length == 1) return _readTable(keys.first, shallow: shallow);

    Map? document;
    try {
      document = await _table(keys[0]).get(keys[1]).run(connection) as Map?;
    } on ReqlOpFailedError catch (e) {
      if (_isMissingTable(e)) return null;
      rethrow;
    }
    var value = getAt(document?['value'], keys.sublist(2));
    return shallow ? values.shallow(value) : value;
  }

  @override
  Stream<PutEvent> watch(List<String> keys) =>
      RethinkWatch(connection, r, database, keys).stream;

  @override
  Future<List<Object?>> write(
    List<PathWrite> writes, {
    DocumentCheck? check,
  }) async {
    var written = List<Object?>.filled(writes.length, null);
    var tables = <String, int>{};
    var documents = <String, Map<String, List<int>>>{};
    for (var i = 0; i < writes.length; i++) {
      var keys = writes[i].keys;
      if (keys.length == 1) {
        if (writes[i].ifMatch != null) {
          throw ArgumentError('ifMatch is not supported on a table.');
        }
        tables[keys.first] = i;
      } else {
        documents
            .putIfAbsent(keys.first, () => {})
            .putIfAbsent(keys[1], () => [])
            .add(i);
      }
    }

    List<PathWrite> changesOf(List<int> indices, {bool deleting = false}) => [
      for (var i in indices)
        PathWrite(
          writes[i].keys.sublist(2),
          deleting ? null : writes[i].value,
          ifMatch: writes[i].ifMatch,
        ),
    ];

    var documentCount = documents.values.fold(0, (n, ids) => n + ids.length);
    if (check != null && (tables.isNotEmpty || documentCount > 1)) {
      // Every document is checked before any is written.
      for (var MapEntry(key: table, value: i) in tables.entries) {
        var old = await _readTable(table);
        await _checkTable(
          check,
          table,
          old,
          resolveIncrements(writes[i].value, old),
        );
      }
      for (var MapEntry(key: table, value: byId) in documents.entries) {
        for (var MapEntry(key: id, value: indices) in byId.entries) {
          var old = await _readDocument(table, id);
          var changes = changesOf(indices);
          await check(
            DocumentWrite(
              [table, id],
              old,
              applyWrites(old, changes).value,
              [for (var change in changes) change.keys],
            ),
          );
        }
      }
    }

    await Future.wait([
      for (var MapEntry(key: table, value: i) in tables.entries)
        _withTable(table, () async {
          var value = writes[i].value;
          if (containsIncrement(value) || check != null) {
            var old = await _readTable(table);
            value = resolveIncrements(value, old);
            if (check != null) await _checkTable(check, table, old, value);
          }
          written[i] = value;
          await _replaceTable(table, value as Map?);
        }, create: writes[i].value != null),
      for (var MapEntry(key: table, value: byId) in documents.entries)
        for (var MapEntry(key: id, value: indices) in byId.entries)
          _withTable(
            table,
            () => _updateDocument(table, id, (old) async {
              var changes = changesOf(indices);
              var result = applyWrites(old, changes);
              // Checked with the document as read, in the update that writes
              // it only if the document has not changed since.
              await check?.call(
                DocumentWrite(
                  [table, id],
                  old,
                  result.value,
                  [for (var change in changes) change.keys],
                ),
              );
              for (var j = 0; j < indices.length; j++) {
                written[indices[j]] = result.written[j];
              }
              return result.value;
            }),
            create: indices.any((i) => writes[i].value != null),
            // Without the table, a delete's precondition is checked against
            // null.
            ifMissing: () async {
              var changes = changesOf(indices, deleting: true);
              applyWrites(null, changes);
              await check?.call(
                DocumentWrite(
                  [table, id],
                  null,
                  null,
                  [for (var change in changes) change.keys],
                ),
              );
            },
          ),
    ]);
    return written;
  }

  /// Checks each document of [value], a new value of [table].
  static Future<void> _checkTable(
    DocumentCheck check,
    String table,
    Map<String, Object?>? old,
    Object? value,
  ) async {
    if (value is! Map) return;
    for (var MapEntry(:key, value: document) in value.entries) {
      await check(
        DocumentWrite([table, key as String], old?[key], document, const [[]]),
      );
    }
  }

  /// The value of the document [id] of [table], or `null`.
  Future<Object?> _readDocument(String table, String id) async {
    try {
      var document = await _table(table).get(id).run(connection) as Map?;
      return document?['value'];
    } on ReqlOpFailedError catch (e) {
      if (_isMissingTable(e)) return null;
      rethrow;
    }
  }

  Future<List<String>> _tables() async {
    List tables;
    try {
      tables = await r.db(database).tableList().run(connection) as List;
    } on ReqlOpFailedError catch (e) {
      if (_isMissingTable(e)) return const [];
      rethrow;
    }
    return tables.cast<String>().where((t) => !t.startsWith('_')).toList()
      ..sort();
  }

  Future<bool> _isEmpty(String table) async =>
      await _table(table).hasFields('value').isEmpty().run(connection) as bool;

  Future<Map<String, Object?>?> _readTable(
    String table, {
    bool shallow = false,
  }) async {
    var result = <String, Object?>{};
    try {
      if (shallow) {
        var rows =
            await _table(table)
                    .hasFields('value')
                    .map(
                      (doc) => [
                        doc('id'),
                        r.branch(
                          doc('value').typeOf().eq('OBJECT'),
                          true,
                          doc('value'),
                        ),
                      ],
                    )
                    .coerceTo('array')
                    .run(connection)
                as List;
        for (var row in rows) {
          if (row[1] != null) result[row[0] as String] = row[1];
        }
      } else {
        var cursor = await _table(table).run(connection) as Cursor;
        await for (var document in cursor) {
          document as Map;
          // Documents without a value, as those written by other means than
          // this API, are not part of the tree.
          var value = document['value'];
          if (value != null) result[document['id'] as String] = value;
        }
      }
    } on ReqlOpFailedError catch (e) {
      if (_isMissingTable(e)) return null;
      rethrow;
    }
    return result.isEmpty ? null : result;
  }

  /// Replaces every document of [table] by the children of [value].
  Future<void> _replaceTable(String table, Map? value) async {
    await _table(table).delete().run(connection);
    if (value == null) return;
    var documents = [
      for (var MapEntry(:key, :value) in value.entries)
        // Made a query by itself, as the driver counts the list as one more
        // level of nesting, of which there are only so many (maxPathDepth).
        r.expr({'id': key, 'value': value}),
    ];
    // Documents written by another request after the delete are replaced.
    for (var i = 0; i < documents.length; i += 1000) {
      var batch = documents.sublist(i, (i + 1000).clamp(0, documents.length));
      _check(
        await _table(table)
                .insert(batch, {'conflict': 'replace'})
                .run(connection)
            as Map,
      );
    }
  }

  /// Replaces the value of the document [id] by `transform(old value)`,
  /// atomically: if the document was changed after it was read, it is read
  /// again and [transform] run again.
  Future<void> _updateDocument(
    String table,
    String id,
    FutureOr<Object?> Function(Object? old) transform,
  ) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      var old = await _table(table).get(id).run(connection) as Map?;
      var value = await transform(old?['value']);

      Map result;
      if (old == null) {
        if (value == null) return;
        result = await _table(
          table,
        ).insert({'id': id, 'value': value}).run(connection) as Map;
        if (_isError(result, startsWith: 'Duplicate primary key')) continue;
      } else {
        var replacement = value == null ? null : {'id': id, 'value': value};
        result =
            await _table(table)
                    .get(id)
                    .replace(
                      (row) => r.branch(
                        row.eq(old),
                        r.expr(replacement),
                        r.error(_conflict),
                      ),
                    )
                    .run(connection)
                as Map;
        if (_isError(result, startsWith: _conflict)) continue;
      }
      _check(result);
      return;
    }
    throw const DatabaseException(
      503,
      'The data was changed by too many other writes at once. Try again.',
    );
  }

  /// Runs [action], creating [table] and running it again if the table does
  /// not exist and [create] and [autoCreateTables] are set. Without [create],
  /// as for a delete, a missing table is no error: [ifMissing] is run instead
  /// of [action].
  Future<void> _withTable(
    String table,
    Future<void> Function() action, {
    required bool create,
    FutureOr<void> Function()? ifMissing,
  }) async {
    try {
      return await action();
    } on ReqlOpFailedError catch (e) {
      if (!_isMissingTable(e)) rethrow;
      if (!create) {
        await ifMissing?.call();
        return;
      }
      if (!autoCreateTables) {
        throw DatabaseException(404, 'The table "$table" does not exist.');
      }
    }
    // The callback must not return the removed future, which whenComplete
    // would wait for: the future it completes.
    await (_creating[table] ??= _createTable(table).whenComplete(() {
      _creating.remove(table);
    }));
    await action();
  }

  Future<void> _createTable(String table) async {
    try {
      await r.dbCreate(database).run(connection);
    } on ReqlOpFailedError catch (e) {
      if (!e.message.contains('already exists')) rethrow;
    }
    try {
      await r.db(database).tableCreate(table).run(connection);
    } on ReqlOpFailedError catch (e) {
      if (!e.message.contains('already exists')) rethrow;
    }
    await _table(table).wait().run(connection);
  }

  /// Whether [e] is of a table, or of the database, that does not exist.
  static bool _isMissingTable(RqlError e) =>
      (e.message.startsWith('Table `') || e.message.startsWith('Database `')) &&
      e.message.endsWith('does not exist.');

  static bool _isError(Map result, {required String startsWith}) =>
      (result['errors'] as int? ?? 0) > 0 &&
      (result['first_error'] as String? ?? '').startsWith(startsWith);

  static void _check(Map result) {
    if ((result['errors'] as int? ?? 0) > 0) {
      throw StateError('RethinkDB write failed: ${result['first_error']}');
    }
  }
}
