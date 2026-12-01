import 'dart:async';

import 'package:belatuk_rethinkdb/belatuk_rethinkdb.dart';

import 'values.dart';

/// A `put` event of a stream: [data] is the new value at [path], relative to
/// the path of the stream.
class PutEvent {
  final List<String> path;
  final Object? data;

  const PutEvent(this.path, this.data);

  @override
  String toString() => 'PutEvent(/${path.join('/')}, $data)';
}

/// Follows the value at the path of [keys] in RethinkDB, as `put` events: the
/// first with the whole value, then one for each change (see the
/// specification's "Streaming").
///
/// It follows `rethinkdb.table_config` to know the tables of [database] as
/// they are created and dropped, and opens a changefeed on each table it
/// follows, with `include_initial` so that the first value and the changes
/// after it are consistent.
class RethinkWatch {
  final Connection connection;
  final RethinkDb r;
  final String database;
  final List<String> keys;

  late final StreamController<PutEvent> _controller =
      StreamController<PutEvent>(onListen: _start, onCancel: _stop);

  Cursor? _config;
  var _configReady = false;
  final _feeds = <String, Cursor>{};
  var _stopped = false;

  /// Whether the first event was sent.
  var _ready = false;

  /// The tables whose feeds have not sent their `ready` state yet.
  final _pending = <String>{};

  /// The documents of the tables in [_pending], or of every table until the
  /// first event: id to value.
  final _initial = <String, Map<String, Object?>>{};

  /// The ids of the tables followed, by name. The table feed lags, and can
  /// tell of the drop of an earlier table of the same name after a new one
  /// was created, so tables are told apart by id.
  final _ids = <String, String>{};

  /// The ids of tables dropped while their feeds were being opened, before
  /// their ids were known.
  final _droppedIds = <String>{};

  /// Below a document: the value last sent.
  Object? _last;

  RethinkWatch(this.connection, this.r, this.database, this.keys);

  Stream<PutEvent> get stream => _controller.stream;

  /// [table] of [database].
  Table _table(String table) => r.db(database).table(table);

  bool get _atRoot => keys.isEmpty;
  bool get _inDocument => keys.length >= 2;

  Future<void> _start() async {
    try {
      // The feed of the tables is opened first, and the tables listed once it
      // is ready, so that no table created in between is missed. The list
      // comes from tableList(), as the feed's own initial results can lag
      // behind a table just created.
      var config =
          await r
                  .db('rethinkdb')
                  .table('table_config')
                  .filter({'db': database, if (!_atRoot) 'name': keys.first})
                  .pluck('name', 'id')
                  .changes({'include_states': true})
                  .run(connection)
              as Cursor;
      if (_stopped) {
        await config.close();
        return;
      }
      _config = config;
      config.listen(
        (event) => _onConfig(event as Map),
        onError: _fail,
        onDone: () {
          if (!_stopped) _fail(StateError('The table feed ended.'));
        },
      );
    } catch (e, st) {
      _fail(e, st);
    }
  }

  Future<void> _listTables() async {
    try {
      List<String> tables;
      try {
        tables = (await r.db(database).tableList().run(connection) as List)
            .cast<String>();
      } on ReqlOpFailedError catch (e) {
        // Without the database, there are no tables yet.
        if (!e.message.startsWith('Database `')) rethrow;
        tables = const [];
      }
      for (var table in tables) {
        if (_atRoot || table == keys.first) _addTable(table);
      }
      _configReady = true;
      _maybeReady();
    } catch (e, st) {
      _fail(e, st);
    }
  }

  void _onConfig(Map event) {
    if (event.containsKey('state')) {
      if (event['state'] == 'ready') _listTables();
      return;
    }
    var oldVal = event['old_val'] as Map?;
    var newVal = event['new_val'] as Map?;
    var oldName = oldVal?['name'] as String?;
    var newName = newVal?['name'] as String?;
    if (oldName == newName && oldVal != null && newVal != null) return;
    if (oldName != null) _onDropped(oldName, oldVal!['id'] as String);
    if (newName != null) _addTable(newName);
  }

  void _onDropped(String table, String id) {
    if (_ids[table] == id) {
      _removeTable(table);
      // A table of the same name created since, whose creation was told
      // first, is followed now.
      _addTable(table);
    } else if (_pending.contains(table) && !_ids.containsKey(table)) {
      _droppedIds.add(id);
    }
    // Otherwise, the drop of an earlier table of that name.
  }

  void _forget(String table) {
    if (_pending.remove(table)) {
      _initial.remove(table);
      _maybeReady();
    }
  }

  Future<void> _addTable(String table) async {
    if (table.startsWith('_') ||
        _feeds.containsKey(table) ||
        _pending.contains(table)) {
      return;
    }
    _pending.add(table);
    _initial[table] = {};
    try {
      // A table just created cannot be followed until it is ready.
      await _table(table).wait().run(connection);
      var info = await _table(table).info().run(connection) as Map;
      var id = info['id'] as String;
      if (!_pending.contains(table)) return;
      if (_droppedIds.remove(id)) return _forget(table);
      _ids[table] = id;
      RqlQuery query = _table(table);
      if (_inDocument) query = _table(table).get(keys[1]);
      var feed =
          await query
                  .changes({'include_initial': true, 'include_states': true})
                  .run(connection)
              as Cursor;
      if (_stopped || !_pending.contains(table)) {
        // Stopped, or the table was dropped while its feed was opened.
        await feed.close();
        return;
      }
      _feeds[table] = feed;
      feed.listen(
        (event) => _onChange(table, event as Map),
        onError: (Object e, StackTrace st) {
          // A dropped table aborts its feeds; the table feed then tells of
          // the drop.
          if (e is RqlError && e.message.startsWith('Changefeed aborted')) {
            return;
          }
          _fail(e, st);
        },
      );
    } on ReqlOpFailedError catch (e, st) {
      if (!e.message.contains('does not exist')) return _fail(e, st);
      // Dropped before its feed was opened.
      _forget(table);
    } catch (e, st) {
      _fail(e, st);
    }
  }

  void _removeTable(String table) {
    _ids.remove(table);
    _feeds.remove(table)?.close();
    var wasPending = _pending.remove(table);
    _initial.remove(table);
    if (!_ready) {
      _maybeReady();
    } else if (!wasPending) {
      _sendTable(table, null);
    }
  }

  void _onChange(String table, Map event) {
    if (event.containsKey('state')) {
      if (event['state'] == 'ready' && _pending.remove(table)) {
        if (_ready) {
          _sendTable(table, _initial.remove(table));
        } else {
          _maybeReady();
        }
      }
      return;
    }

    var oldDoc = event['old_val'] as Map?;
    var newDoc = event['new_val'] as Map?;
    var id = (newDoc ?? oldDoc)?['id'];
    if (id is! String) return;
    var value = newDoc?['value'];

    // Until it is sent, the change goes into the first value.
    var initial = _initial[table];
    if (initial != null) {
      if (value == null) {
        initial.remove(id);
      } else {
        initial[id] = value;
      }
      return;
    }

    if (_inDocument) {
      _sendDocument(getAt(value, keys.sublist(2)));
    } else if (value != null || oldDoc?['value'] != null) {
      _send(PutEvent([if (_atRoot) table, id], value));
    }
  }

  void _maybeReady() {
    if (_ready || !_configReady || _pending.isNotEmpty) return;
    _ready = true;
    Object? first;
    if (_atRoot) {
      var root = <String, Object?>{
        for (var MapEntry(key: table, value: documents) in _initial.entries)
          if (documents.isNotEmpty) table: documents,
      };
      first = root.isEmpty ? null : root;
    } else {
      var documents = _initial[keys.first];
      if (_inDocument) {
        first = getAt(documents?[keys[1]], keys.sublist(2));
        _last = first;
      } else {
        first = documents == null || documents.isEmpty ? null : documents;
      }
    }
    _initial.clear();
    _send(PutEvent(const [], first));
  }

  /// Sends the documents of [table], when it is created or dropped after the
  /// first event.
  void _sendTable(String table, Map<String, Object?>? documents) {
    if (documents != null && documents.isEmpty) documents = null;
    if (_inDocument) {
      _sendDocument(getAt(documents?[keys[1]], keys.sublist(2)));
    } else if (_atRoot) {
      _send(PutEvent([table], documents));
    } else {
      _send(PutEvent(const [], documents));
    }
  }

  void _sendDocument(Object? value) {
    if (canonicalJson(value) == canonicalJson(_last)) return;
    _last = value;
    _send(PutEvent(const [], value));
  }

  void _send(PutEvent event) {
    if (!_stopped) _controller.add(event);
  }

  void _fail(Object error, [StackTrace? stackTrace]) {
    if (_stopped) return;
    _controller.addError(error, stackTrace);
    _controller.close();
    _stop();
  }

  Future<void> _stop() async {
    if (_stopped) return;
    _stopped = true;
    var cursors = [?_config, ..._feeds.values];
    _feeds.clear();
    await Future.wait(cursors.map((c) => c.close()));
  }
}
