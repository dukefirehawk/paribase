import 'dart:async';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import 'errors.dart';
import 'values.dart';
import 'values.dart' as values show shallow;

/// A write of [value] at the path of [keys], which has at least one key.
///
/// The value is normalised (see [normalize]), and the value of a path of one
/// key, a table, is an object or `null`.
class PathWrite {
  final List<String> keys;
  final Object? value;

  const PathWrite(this.keys, this.value);
}

/// The JSON tree of the database.
abstract class DatabaseStore {
  /// The value at the path of [keys], or `null`. With [shallow], each child
  /// that is an object is `true`.
  Future<Object?> read(List<String> keys, {bool shallow = false});

  /// Applies [writes], none of whose paths is the ancestor of another.
  ///
  /// Each document is written atomically, but the writes of several
  /// documents are not.
  Future<void> write(List<PathWrite> writes);
}

/// Stores the tree in RethinkDB: each child of the root is a table, and each
/// child of a table a document `{"id": <key>, "value": <value>}`.
class RethinkStore implements DatabaseStore {
  final Connection connection;
  final RethinkDb r;

  /// Whether a write under a table that does not exist creates it. If not,
  /// the write fails with a `404`.
  final bool autoCreateTables;

  /// How many times a document is read again and its write retried, when it
  /// was changed by another write in between.
  final int maxAttempts;

  RethinkStore(
    this.connection,
    this.r, {
    this.autoCreateTables = false,
    this.maxAttempts = 50,
  });

  static const _conflict = 'senangin:conflict';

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
      document = await r.table(keys[0]).get(keys[1]).run(connection) as Map?;
    } on ReqlOpFailedError catch (e) {
      if (_isMissingTable(e)) return null;
      rethrow;
    }
    var value = getAt(document?['value'], keys.sublist(2));
    return shallow ? values.shallow(value) : value;
  }

  @override
  Future<void> write(List<PathWrite> writes) async {
    var tables = <String, Object?>{};
    var documents = <String, Map<String, List<PathWrite>>>{};
    for (var write in writes) {
      var table = write.keys.first;
      if (write.keys.length == 1) {
        tables[table] = write.value;
      } else {
        documents
            .putIfAbsent(table, () => {})
            .putIfAbsent(write.keys[1], () => [])
            .add(PathWrite(write.keys.sublist(2), write.value));
      }
    }

    await Future.wait([
      for (var MapEntry(key: table, :value) in tables.entries)
        _withTable(
          table,
          () => _replaceTable(table, value as Map?),
          create: value != null,
        ),
      for (var MapEntry(key: table, value: byId) in documents.entries)
        for (var MapEntry(key: id, value: changes) in byId.entries)
          _withTable(
            table,
            () => _updateDocument(table, id, (old) {
              for (var change in changes) {
                old = setAt(old, change.keys, change.value);
              }
              return old;
            }),
            create: changes.any((c) => c.value != null),
          ),
    ]);
  }

  Future<List<String>> _tables() async {
    var tables = (await r.tableList().run(connection) as List).cast<String>();
    return tables.where((t) => !t.startsWith('_')).toList()..sort();
  }

  Future<bool> _isEmpty(String table) async =>
      await r.table(table).hasFields('value').isEmpty().run(connection) as bool;

  Future<Map<String, Object?>?> _readTable(
    String table, {
    bool shallow = false,
  }) async {
    var result = <String, Object?>{};
    try {
      if (shallow) {
        var rows =
            await r
                    .table(table)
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
        var cursor = await r.table(table).run(connection) as Cursor;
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
    await r.table(table).delete().run(connection);
    if (value == null) return;
    var documents = [
      for (var MapEntry(:key, :value) in value.entries)
        {'id': key, 'value': value},
    ];
    // Documents written by another request after the delete are replaced.
    for (var i = 0; i < documents.length; i += 1000) {
      var batch = documents.sublist(i, (i + 1000).clamp(0, documents.length));
      _check(
        await r
                .table(table)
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
    Object? Function(Object? old) transform,
  ) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      var old = await r.table(table).get(id).run(connection) as Map?;
      var value = transform(old?['value']);

      Map result;
      if (old == null) {
        if (value == null) return;
        result =
            await r
                    .table(table)
                    .insert({'id': id, 'value': value})
                    .run(connection)
                as Map;
        if (_isError(result, startsWith: 'Duplicate primary key')) continue;
      } else {
        var replacement = value == null ? null : {'id': id, 'value': value};
        result =
            await r
                    .table(table)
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
  /// as for a delete, a missing table is no error.
  Future<void> _withTable(
    String table,
    Future<void> Function() action, {
    required bool create,
  }) async {
    try {
      return await action();
    } on ReqlOpFailedError catch (e) {
      if (!_isMissingTable(e)) rethrow;
      if (!create) return;
      if (!autoCreateTables) {
        throw DatabaseException(404, 'The table "$table" does not exist.');
      }
    }
    try {
      await r.tableCreate(table).run(connection);
    } on ReqlOpFailedError catch (e) {
      if (!e.message.contains('already exists')) rethrow;
    }
    await r.table(table).wait().run(connection);
    await action();
  }

  static bool _isMissingTable(RqlError e) =>
      e.message.startsWith('Table `') && e.message.endsWith('does not exist.');

  static bool _isError(Map result, {required String startsWith}) =>
      (result['errors'] as int? ?? 0) > 0 &&
      (result['first_error'] as String? ?? '').startsWith(startsWith);

  static void _check(Map result) {
    if ((result['errors'] as int? ?? 0) > 0) {
      throw StateError('RethinkDB write failed: ${result['first_error']}');
    }
  }
}
