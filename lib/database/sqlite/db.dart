import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:sqlite3/common.dart' show CommonDatabase, SqliteUpdate;
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// Rows changed by one committed [Db.write], by table name. Posted to the main
/// isolate as `IsolateEvent.dbChanged` (db_change_events.dart) so it re-reads
/// those ids.
class DbChanges {
  DbChanges(this.tables);

  /// The [toMap] payload back, or null when [map] holds no change.
  static DbChanges? tryFromMap(Object? map) {
    final tables = map is Map ? map['tables'] : null;
    if (tables is! Map) return null;
    final parsed = <String, Set<int>>{
      for (final MapEntry(:key, :value) in tables.entries)
        if (key is String && value is Iterable && value.isNotEmpty) key: value.whereType<int>().toSet(),
    };
    return parsed.isEmpty ? null : DbChanges(parsed);
  }

  factory DbChanges.fromMap(Map map) => tryFromMap(map) ?? DbChanges({});

  final Map<String, Set<int>> tables;

  /// Sendable between isolates: `{'tables': {table: [ids]}}`.
  Map<String, dynamic> toMap() => {
    'tables': {for (final MapEntry(:key, :value) in tables.entries) key: value.toList()},
  };

  bool get isEmpty => tables.isEmpty;

  @override
  String toString() => 'DbChanges(${tables.map((t, ids) => MapEntry(t, ids.length))})';
}

/// Runs SQL reads. [Db] reads outside any transaction (each statement on its
/// own); [Db.read] and [Db.write] hand out readers bound to their transaction.
abstract class DbReader {
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]);

  /// Runs [fn] so that all of its reads see one snapshot of the file.
  Future<T> snapshot<T>(Future<T> Function(DbReader reader) fn);
}

/// The SQLite file as one isolate sees it: one connection ([AppDatabase]) per
/// isolate, reads at any time, writes serialised by SQLite's write lock.
///
/// Every write goes through [write]: `BEGIN IMMEDIATE` takes the write lock up
/// front, so a second connection waits on `busy_timeout` instead of failing
/// with SQLITE_BUSY when its read turns into a write (drift's `transaction()`
/// sends a deferred `BEGIN`; see test/database/sqlite/write_contention_test.dart).
class Db implements DbReader {
  Db._(this.database, this._collector, [this._fileUri]);

  /// Opens [file] on this isolate, with no background isolate of its own.
  factory Db.file(File file) {
    final collector = _ChangeCollector();
    final uri = Uri.file(file.absolute.path).toString();
    return Db._(
      AppDatabase(
        LazyDatabase(() {
          file.parent.createSync(recursive: true);
          // URI support is connection-scoped, including later read-only ATTACH.
          // Encode the main filename too, so literal ?/#/% remain path data.
          return NativeDatabase.opened(sqlite.sqlite3.open(uri, uri: true), setup: collector.setup);
        }),
      ),
      collector,
      uri,
    );
  }

  factory Db.memory() {
    final collector = _ChangeCollector();
    return Db._(
      AppDatabase(
        LazyDatabase(() => NativeDatabase.opened(sqlite.sqlite3.open(':memory:', uri: true), setup: collector.setup)),
      ),
      collector,
    );
  }

  /// How long a write waits for another isolate's write (AppDatabase sets the
  /// same value again when it opens).
  static const busyTimeoutMs = 5000;

  final AppDatabase database;
  final String? _fileUri;
  final _ChangeCollector _collector;
  final _changes = StreamController<DbChanges>.broadcast(sync: true);
  List<(String, List<Object?>)>? _recorded;

  /// One event per committed [write] that changed rows; nothing for rollbacks.
  Stream<DbChanges> get changes => _changes.stream;

  static const _zoneKey = #bluebubblesDbTransaction;

  _Tx? get _currentTx {
    final tx = Zone.current[_zoneKey];
    return tx is _Tx && tx.db == this ? tx : null;
  }

  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) {
    final tx = _currentTx;
    if (tx != null) return tx.select(sql, args);
    return _select(sql, args);
  }

  Future<List<Map<String, Object?>>> _select(String sql, List<Object?> args) async {
    _recorded?.add((sql, args));
    final rows = await database.customSelect(sql, variables: args.map(_variable).toList()).get();
    return [for (final row in rows) row.data];
  }

  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader reader) fn) => read(fn);

  /// Runs a read-only snapshot on a separate isolate for file-backed stores.
  /// Pass a top-level/static callback and sendable arguments/results, not a
  /// closure that captures the store. A private in-memory DB cannot be shared.
  Future<T> readOffIsolate<A, T>(A args, Future<T> Function(DbReader, A) fn) {
    final uri = _fileUri;
    if (uri == null) return snapshot((reader) => fn(reader, args));
    return _runReadOnlySnapshot(uri, args, fn);
  }

  /// Runs [fn] in a read transaction: one consistent snapshot, never blocks the
  /// writer. Inside a [write], runs in that write's transaction.
  Future<T> read<T>(Future<T> Function(DbReader reader) fn) async {
    final tx = _currentTx;
    if (tx != null) return fn(tx);
    return database.transaction(() {
      final reader = _Tx(this);
      return runZoned(() => fn(reader), zoneValues: {_zoneKey: reader});
    });
  }

  /// Runs [fn] in one write transaction: `BEGIN IMMEDIATE`, then `COMMIT`, or
  /// `ROLLBACK` if [fn] throws. If the write lock stays busy past `busy_timeout`,
  /// tries once more. A nested [write] joins the outer one.
  Future<T> write<T>(Future<T> Function(WriteTx tx) fn) async {
    final tx = _currentTx;
    if (tx is WriteTx) return fn(tx);
    if (tx != null) throw StateError('Db.write inside Db.read: start the write first');
    return _writeWithRetry(fn);
  }

  /// Runs a synchronous preservation check after all async finalization and
  /// immediately before COMMIT is dispatched. A thrown check rolls back.
  Future<T> writeWithCommitGuard<T>(Future<T> Function(WriteTx tx) fn, {
    required void Function() beforeCommit,
  }) {
    if (_currentTx != null) throw StateError('Commit guard requires its own transaction');
    return _writeWithRetry(fn, beforeCommit: beforeCommit);
  }

  /// A status-only write must neither run nor clear queued thread regrouping.
  /// Hold the writer lock for both checks; a trigger could queue it mid-write.
  /// Returns null if regrouping is pending; the whole write is rolled back.
  Future<T?> writeUnlessRegroupPending<T extends Object>(Future<T> Function(WriteTx tx) fn) async {
    if (_currentTx != null) throw StateError('Status-only write requires its own transaction');
    try {
      return await _writeWithRetry(fn, rejectPendingRegroup: true);
    } on _PendingRegroup {
      return null;
    }
  }

  /// Persist a send outcome or notification reply claim without consuming
  /// existing chat regroup work. Only for writes that cannot change filing.
  Future<T> writeSendOutcome<T>(Future<T> Function(WriteTx tx) fn) {
    if (_currentTx != null) throw StateError('Send outcome requires its own transaction');
    return _writeWithRetry(fn, leaveRegroupPending: true);
  }

  Future<T> _writeWithRetry<T>(Future<T> Function(WriteTx tx) fn, {
    bool rejectPendingRegroup = false,
    bool leaveRegroupPending = false,
    void Function()? beforeCommit,
  }) async {
    Future<T> attempt() => _writeOnce(fn, rejectPendingRegroup: rejectPendingRegroup,
        leaveRegroupPending: leaveRegroupPending, beforeCommit: beforeCommit);
    try {
      return await attempt();
    } on SqliteException catch (e) {
      if (!isBusy(e)) rethrow;
      return await attempt();
    }
  }

  /// Recovery-only read-only comparison source, attached exclusively to this
  /// connection and detached after COMMIT/ROLLBACK. Never merges backup rows.
  Future<T> recoveryWrite<T>(File backup, Future<T> Function(WriteTx tx) fn) => _writeOnce(fn, recoveryBackup: backup);

  Future<T> _writeOnce<T>(
    Future<T> Function(WriteTx tx) fn, {
    File? recoveryBackup,
    bool rejectPendingRegroup = false,
    bool leaveRegroupPending = false,
    void Function()? beforeCommit,
  }) {
    return database.exclusively(() async {
      if (recoveryBackup != null) {
        final uri = Uri.file(recoveryBackup.absolute.path).replace(queryParameters: {'mode': 'ro'});
        await database.customStatement('ATTACH DATABASE ? AS recovery_before', [uri.toString()]);
      }
      try {
        await database.customStatement('BEGIN IMMEDIATE');
        final tx = WriteTx._(this);
        _collector.begin();
        try {
          final result = await runZoned(() async {
            if (rejectPendingRegroup) await _requireNoPendingRegroup(tx);
            final result = await fn(tx);
            if (rejectPendingRegroup) {
              await _requireNoPendingRegroup(tx);
            } else if (!leaveRegroupPending) {
              final chats = ChatRepo(tx);
              await chats.regroupIfPending(tx);
              // SQLite's update hook includes messages displaced by filing
              // triggers. Scope this check to changed rows, not all authority.
              final messageIds = _collector.changedRows('messages');
              if (recoveryBackup == null && messageIds.isNotEmpty) {
                await chats.retireDisplacedUnread(tx, messageIds);
              }
            }
            return result;
          }, zoneValues: {_zoneKey: tx});
          beforeCommit?.call();
          await database.customStatement('COMMIT');
          final changes = _collector.commit(tx._marked);
          if (!changes.isEmpty) _changes.add(changes);
          return result;
        } catch (_) {
          _collector.discard();
          try {
            await database.customStatement('ROLLBACK');
          } on SqliteException {
            // SQLite already rolled back (some errors end the transaction themselves).
          }
          rethrow;
        }
      } finally {
        if (recoveryBackup != null) await database.customStatement('DETACH DATABASE recovery_before');
      }
    });
  }

  /// The statements [fn] ran through this Db, in order (for EXPLAIN tests).
  @visibleForTesting
  Future<List<(String, List<Object?>)>> recordStatements(Future<void> Function() fn) async {
    final recorded = _recorded = [];
    try {
      await fn();
    } finally {
      _recorded = null;
    }
    return recorded;
  }

  /// Rewrites the file without its free pages when the v4 migration left
  /// `vacuum_pending` (VACUUM can't run in a transaction). A kill midway
  /// leaves the flag and the next open runs it again.
  Future<void> vacuumIfPending() async {
    if ((await select("SELECT 1 FROM storage_meta WHERE key = 'vacuum_pending'")).isEmpty) return;
    await database.customStatement('VACUUM');
    await database.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    await database.customStatement("DELETE FROM storage_meta WHERE key = 'vacuum_pending'");
  }

  /// Consistent WAL-aware recovery snapshot. VACUUM cannot run inside a
  /// transaction; serialize this connection and retain FULL synchronous mode
  /// for the later journal/association commit. Callers must validate the backup
  /// and revalidate their review generation under [write] before restoring.
  Future<void> backupForRecovery(File target) async {
    if (_currentTx != null) throw StateError('Recovery backup inside transaction');
    await database.exclusively(() async {
      await database.customStatement('PRAGMA synchronous = FULL');
      await database.customStatement('VACUUM INTO ?', [target.path]);
    });
  }

  Future<void> close() async {
    await _changes.close();
    await database.close();
  }

  /// SQLITE_BUSY, including BUSY_SNAPSHOT (a stale read that tried to write).
  static bool isBusy(Object e) => e is SqliteException && e.resultCode == 5;
}

class _PendingRegroup implements Exception {}

Future<void> _requireNoPendingRegroup(DbReader reader) async {
  if ((await reader.select("SELECT 1 FROM storage_meta WHERE key = 'regroup_pending'")).isNotEmpty) {
    throw _PendingRegroup();
  }
}

// Keeping the closure here ensures it captures no Db or UI-isolate objects.
Future<T> _runReadOnlySnapshot<A, T>(String uri, A args, Future<T> Function(DbReader, A) fn) => Isolate.run(() async {
  final raw = sqlite.sqlite3.open(uri, mode: sqlite.OpenMode.readOnly, uri: true);
  try {
    raw.execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');
    raw.execute('PRAGMA query_only = ON');
    raw.execute('BEGIN');
    return await fn(_ReadOnlySnapshot(raw), args);
  } finally {
    // Disposing closes the read transaction even when the query failed.
    raw.dispose();
  }
}, debugName: 'SQLite read snapshot');

class _ReadOnlySnapshot implements DbReader {
  _ReadOnlySnapshot(this.raw);
  final sqlite.Database raw;

  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) async => [
    for (final row in raw.select(sql, args)) Map<String, Object?>.of(row),
  ];

  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader reader) fn) => fn(this);
}

class _Tx implements DbReader {
  _Tx(this.db);

  final Db db;

  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => db._select(sql, args);

  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader reader) fn) => fn(this);
}

/// The open write transaction of [Db.write].
class WriteTx extends _Tx {
  WriteTx._(super.db);

  final Map<String, Set<int>> _marked = {};

  Future<void> execute(String sql, [List<Object?> args = const []]) {
    db._recorded?.add((sql, args));
    return db.database.customStatement(sql, args);
  }

  /// Inserts [row] and returns its id. A null `id` is left to SQLite.
  Future<int> insert(String table, Map<String, Object?> row) async {
    final columns = [
      for (final e in row.entries)
        if (e.key != 'id' || e.value != null) e.key,
    ];
    final rows = await select(
      'INSERT INTO $table (${columns.join(', ')}) VALUES (${List.filled(columns.length, '?').join(', ')}) RETURNING id',
      [for (final c in columns) row[c]],
    );
    return rows.single['id'] as int;
  }

  /// Writes every column of [row] over the stored row with the same `id`.
  Future<void> update(String table, Map<String, Object?> row) {
    final columns = row.keys.where((c) => c != 'id').toList();
    return execute('UPDATE $table SET ${columns.map((c) => '$c = ?').join(', ')} WHERE id = ?', [
      for (final c in columns) row[c],
      row['id'],
    ]);
  }

  /// Reports rows the update hook cannot see: tables WITHOUT ROWID (the join
  /// tables, reported by their parent id) and `DELETE FROM t` with no WHERE.
  void markChanged(String table, Iterable<int> ids) => _marked.putIfAbsent(table, () => {}).addAll(ids);
}

/// Collects SQLite's update hook (table, rowid) while a write is open.
class _ChangeCollector {
  Map<String, Set<int>>? _pending;

  /// Runs right after sqlite3_open, before drift's first statement. The busy
  /// timeout must be set here: drift reads `user_version` before `beforeOpen`,
  /// and a connection opened while another isolate opens or recovers the WAL
  /// otherwise fails at once (SQLITE_BUSY_RECOVERY, 261) and stays failed.
  void setup(CommonDatabase raw) {
    raw.execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');
    raw.updatesSync.listen(_add);
  }

  // storage_meta is the store's own bookkeeping (search state, pending
  // regroup), never a row a screen shows.
  void _add(SqliteUpdate update) {
    if (update.tableName == 'storage_meta') return;
    _pending?.putIfAbsent(update.tableName, () => {}).add(update.rowId);
  }

  Set<int> changedRows(String table) => _pending?[table] ?? const {};

  void begin() => _pending = {};

  DbChanges commit(Map<String, Set<int>> marked) {
    final tables = _pending ?? {};
    _pending = null;
    marked.forEach((table, ids) => tables.putIfAbsent(table, () => {}).addAll(ids));
    return DbChanges(tables);
  }

  void discard() => _pending = null;
}

Variable<Object> _variable(Object? value) => switch (value) {
  null => const Variable<Object>(null),
  final int v => Variable.withInt(v),
  final String v => Variable.withString(v),
  final bool v => Variable.withBool(v),
  final double v => Variable.withReal(v),
  final Uint8List v => Variable.withBlob(v),
  _ => throw ArgumentError.value(value, 'value', 'unsupported SQL argument type'),
};
