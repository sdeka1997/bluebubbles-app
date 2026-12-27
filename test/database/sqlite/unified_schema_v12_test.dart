import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const _fixturePath = 'test/database/sqlite/fixtures/schema_v12';
const _reply = 'notification_replies';
const _unread = 'live_unread_arrivals';
const _cutoff = 'apple_read_cutoffs';
const _replyIndex = 'notification_reply_permanent_owner';
const _unreadIndex = 'live_unread_arrivals_message';
const _replyColumns = ['claimed_origin_guid', 'permanent_guid', 'permanent_row_id'];
const _legacy = <(String, int, List<String>)>[
  ('published v9', 9, []),
  ('#3 v10 reply-only', 10, ['reply_v10']),
  ('#15 v10 unread-only', 10, ['unread_v10']),
  ('#3 v11 reply-only', 11, ['reply_v10', 'reply_v11']),
  ('#15 v11 unread-only', 11, ['unread_v10', 'unread_v11']),
];

File _emptyPath() {
  final dir = Directory.systemTemp.createTempSync('bb-unified-schema-v12-');
  return File('${dir.path}/fixture.sqlite');
}

String _sql(String name) => File('$_fixturePath/$name.sql').readAsStringSync();

List<Map<String, Object?>> _rawRows(Database db, String table) => [
  for (final row in db.select('SELECT * FROM $table ORDER BY rowid')) Map<String, Object?>.of(row),
];

Future<(File, Map<String, List<Map<String, Object?>>>)> _seed(int version, List<String> deltas) async {
  final file = _emptyPath();
  final raw = sqlite3.open(file.path);
  try {
    raw.execute('PRAGMA journal_mode = WAL');
    raw.execute('PRAGMA foreign_keys = ON');
    raw.execute(_sql('published_v9_ddl'));
    raw.execute(_sql('base'));
    for (final name in deltas) {
      raw.execute(_sql(name));
    }
    expect(raw.userVersion, version);
    expect(raw.select('PRAGMA foreign_key_check'), isEmpty);
    final tables = raw.select("SELECT name FROM sqlite_master WHERE type = 'table'").map((row) => row['name']);
    final before = {
      for (final name in ['chats', 'messages', 'storage_meta', _reply, _unread, _cutoff])
        name: tables.contains(name) ? _rawRows(raw, name) : <Map<String, Object?>>[],
    };
    expect(before['messages'], hasLength(3));
    expect(before[_reply], hasLength(deltas.contains('reply_v10') ? 1 : 0));
    expect(before[_unread], hasLength(deltas.contains('unread_v10') ? 1 : 0));
    expect(before[_cutoff], hasLength(deltas.contains('unread_v11') ? 1 : 0));
    if (deltas.contains('reply_v10') && !deltas.contains('reply_v11')) {
      before[_reply] = [
        {...before[_reply]!.single, for (final column in _replyColumns) column: null},
      ];
    }
    return (file, before);
  } finally {
    raw.dispose();
  }
}

Future<void> _expectUnifiedSchema(Db db) async {
  final tables = (await db.select("SELECT name FROM sqlite_master WHERE type = 'table'")).map((row) => row['name']);
  expect(tables, containsAll([_reply, _unread, _cutoff]), reason: 'v12 must install both authorities');
  final columns = (await db.select('PRAGMA table_info($_reply)')).map((row) => row['name']);
  expect(columns, containsAll(_replyColumns));
  final replyIndexes = await db.select('PRAGMA index_list($_reply)');
  expect(replyIndexes.singleWhere((row) => row['name'] == _replyIndex)['unique'], 1);
  expect((await db.select('PRAGMA index_info($_replyIndex)')).single['name'], 'permanent_guid');
  expect((await db.select('PRAGMA index_info($_unreadIndex)')).single['name'], 'message_id');
  expect(await db.select('PRAGMA foreign_key_list($_reply)'), isEmpty, reason: 'the replay fence outlives a message');
  expect(
    (await db.select('PRAGMA foreign_key_list($_unread)')).map((row) => (row['from'], row['table'], row['on_delete'])),
    unorderedEquals([('message_id', 'messages', 'CASCADE'), ('chat_id', 'chats', 'CASCADE')]),
  );
  expect(
    (await db.select('PRAGMA foreign_key_list($_cutoff)')).map((row) => (row['from'], row['table'], row['on_delete'])),
    [('chat_id', 'chats', 'CASCADE')],
  );
  expect((await db.select('PRAGMA user_version')).single['user_version'], 14);
  expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
  expect((await db.select('PRAGMA integrity_check')).single['integrity_check'], 'ok');
}

Future<void> _expectRows(Db db, Map<String, List<Map<String, Object?>>> before) async {
  for (final entry in before.entries) {
    expect(await db.select('SELECT * FROM ${entry.key} ORDER BY rowid'), entry.value, reason: entry.key);
  }
}

const _wait = Duration(seconds: 10);

// Scheduling only: production Drift and both SQLite connections do the work.
class _LockedOpen extends AppDatabase {
  _LockedOpen(this.raw, {this.withLock, this.beforeLock}) : super(NativeDatabase.opened(raw));

  final Database raw;
  final Future<void> Function(int)? withLock;
  final Future<void> Function(int)? beforeLock;
  int? _from;
  bool _gatedFirstLock = false;

  @override
  MigrationStrategy get migration {
    final real = super.migration;
    return MigrationStrategy(
      onCreate: real.onCreate,
      onUpgrade: (m, from, to) async {
        _from = from;
        await real.onUpgrade(m, from, to);
      },
      beforeOpen: real.beforeOpen,
    );
  }

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    final isMigrationLock = !_gatedFirstLock && _from != null && statement.trim().toUpperCase() == 'BEGIN IMMEDIATE';
    if (isMigrationLock) _gatedFirstLock = true;
    if (isMigrationLock && beforeLock != null) await beforeLock!(_from!);
    await super.customStatement(statement, args);
    if (isMigrationLock && withLock != null) await withLock!(_from!);
  }
}

Database _openRaw(String path) => sqlite3.open(path)..execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');

Future<int> _loadVersion(AppDatabase db) async =>
    (await db.customSelect('PRAGMA user_version').getSingle()).read<int>('user_version');

Future<int> _contend(String path, SendPort report) => Isolate.run(() async {
  final raw = _openRaw(path);
  final release = ReceivePort();
  final db = _LockedOpen(
    raw,
    beforeLock: (from) async {
      int? sqliteCode;
      raw.execute('PRAGMA busy_timeout = 0');
      try {
        raw.execute('BEGIN IMMEDIATE');
        raw.execute('ROLLBACK');
      } on SqliteException catch (error) {
        sqliteCode = error.resultCode;
      } finally {
        raw.execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');
      }
      report.send((from, sqliteCode, release.sendPort));
      await release.first.timeout(_wait);
    },
  );
  try {
    return await _loadVersion(db);
  } finally {
    release.close();
    await db.close();
  }
});

Future<void> _expectConcurrentUpgrade(File file, int version) async {
  final firstLocked = Completer<int>();
  final releaseFirst = Completer<void>();
  final first = _LockedOpen(
    _openRaw(file.path),
    withLock: (from) async {
      firstLocked.complete(from);
      await releaseFirst.future.timeout(_wait);
    },
  );
  final contender = ReceivePort();
  SendPort? releaseSecond;
  Future<Object>? secondDone;
  final firstDone = _loadVersion(first).then<Object>((version) => version, onError: (Object e) => e);
  try {
    final firstEvent = await Future.any<Object>([firstLocked.future.then((from) => (from,)), firstDone]).timeout(_wait);
    expect(firstEvent, (version,), reason: 'the first opener must lock the legacy schema before completing');
    secondDone = _contend(file.path, contender.sendPort).then<Object>((version) => version, onError: (Object e) => e);
    final secondEvent = await Future.any<Object>([
      contender.first.then((event) => event as Object),
      secondDone,
    ]).timeout(_wait);
    expect(secondEvent, isA<(int, int?, SendPort)>(), reason: 'second opener must enter the upgrade');
    final (from, sqliteCode, resume) = secondEvent as (int, int?, SendPort);
    releaseSecond = resume;
    expect(from, version, reason: 'the contender already made a stale version decision');
    expect(sqliteCode, 5, reason: 'SQLITE_BUSY proves the first opener owns the writer lock');
    releaseFirst.complete();
    expect(await firstDone.timeout(_wait), 14);
    resume.send(null);
    expect(await secondDone.timeout(_wait), 14);
  } finally {
    if (!releaseFirst.isCompleted) releaseFirst.complete();
    releaseSecond?.send(null);
    contender.close();
    await firstDone.timeout(_wait);
    if (secondDone != null) await secondDone.timeout(_wait);
    await first.close();
  }
}

void main() {
  test('fresh SQLite has both v12 authorities and does not invent state', () async {
    final file = _emptyPath();
    final db = Db.file(file);
    try {
      await _expectUnifiedSchema(db);
      for (final authority in [_reply, _unread, _cutoff]) {
        expect(await db.select('SELECT * FROM $authority'), isEmpty);
      }
    } finally {
      await db.close();
    }
  });

  test('two stale v13 openers serialize the shared-link upgrade and preserve authority', () async {
    final (file, _) = await _seed(11, ['reply_v10', 'reply_v11']);
    final old = sqlite3.open(file.path);
    final Map<String, List<Map<String, Object?>>> before;
    try {
      old.execute(_sql('unread_v10'));
      old.execute(_sql('unread_v11'));
      old.execute(nativeOriginRevisionsTable);
      for (final trigger in nativeOriginRevisionTriggers) {
        old.execute(trigger);
      }
      old.userVersion = 13;
      before = {for (final name in ['chats', 'messages', 'storage_meta', _reply, _unread, _cutoff])
        name: _rawRows(old, name)};
    } finally {
      old.dispose();
    }
    await _expectConcurrentUpgrade(file, 13);
    final db = Db.file(file);
    try {
      await _expectUnifiedSchema(db);
      await _expectRows(db, before);
      expect((await db.select("SELECT name FROM sqlite_master WHERE name = 'message_attachments'")), hasLength(1));
    } finally {
      await db.close();
    }
  });

  for (final (label, version, deltas) in _legacy.where((entry) => entry.$2 == 11)) {
    test('two stale $label openers converge under the SQLite writer lock', () async {
      final (file, before) = await _seed(version, deltas);
      await _expectConcurrentUpgrade(file, version);
      final db = Db.file(file);
      try {
        await _expectUnifiedSchema(db);
        await _expectRows(db, before);
      } finally {
        await db.close();
      }
    });
  }

  for (final (label, version, deltas) in _legacy) {
    test('$label upgrades to v12 without losing or inventing authority, including on reopen', () async {
      final (file, before) = await _seed(version, deltas);
      for (var open = 0; open < 2; open++) {
        final db = Db.file(file);
        try {
          await _expectUnifiedSchema(db);
          await _expectRows(db, before);
        } finally {
          await db.close();
        }
      }
    });
  }
}
