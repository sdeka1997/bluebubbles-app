import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const _table = 'notification_replies';
const _index = 'notification_reply_permanent_owner';
const _wait = Duration(seconds: 15);

// Scheduling seam only: all production migration SQL runs on real SQLite.
class _GatedDatabase extends AppDatabase {
  _GatedDatabase(Database raw, this.gate, {required this.contender}) : super(NativeDatabase.opened(raw));

  final Future<void> Function() gate;
  final bool contender;
  bool _paused = false;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    if (!_paused &&
        (statement.startsWith('ALTER TABLE $_table ADD COLUMN') || (contender && statement == 'BEGIN IMMEDIATE'))) {
      _paused = true;
      await gate();
    }
    await super.customStatement(statement, args);
  }
}

Database _open(String path) {
  final raw = sqlite3.open(path);
  raw.execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');
  return raw;
}

Future<int> _version(AppDatabase db) async =>
    (await db.customSelect('PRAGMA user_version').getSingle()).read<int>('user_version');

Future<int> _runContender(String path, SendPort ready) => Isolate.run(() async {
  final raw = _open(path);
  final release = ReceivePort();
  final db = _GatedDatabase(raw, () async {
    // Probe the same connection at the barrier, without waiting or modifying
    // data. A successful begin here is immediately rolled back.
    int? lockError;
    raw.execute('PRAGMA busy_timeout = 0');
    try {
      raw.execute('BEGIN IMMEDIATE');
      raw.execute('ROLLBACK');
    } on SqliteException catch (error) {
      lockError = error.resultCode;
    } finally {
      raw.execute('PRAGMA busy_timeout = ${Db.busyTimeoutMs}');
    }
    ready.send((release.sendPort, lockError));
    await release.first.timeout(_wait);
  }, contender: true);
  try {
    return await _version(db);
  } finally {
    release.close();
    await db.close();
  }
});

Future<File> _v10Fixture() async {
  final directory = Directory.systemTemp.createTempSync('notification-reply-migrate-');
  addTearDown(() => directory.deleteSync(recursive: true));
  final file = File('${directory.path}/reply.sqlite');
  final initial = Db.file(file);
  try {
    await initial.select('PRAGMA user_version');
  } finally {
    await initial.close();
  }
  final fixture = _open(file.path);
  try {
    fixture.execute('DROP TABLE $_table');
    fixture.execute('DROP TABLE live_unread_arrivals');
    fixture.execute('DROP TABLE apple_read_cutoffs');
    fixture.execute('''
        CREATE TABLE $_table (
          gesture_id TEXT PRIMARY KEY NOT NULL, work_id TEXT UNIQUE NOT NULL,
          envelope_hash TEXT NOT NULL, config_hash TEXT NOT NULL, part_hash TEXT NOT NULL,
          temp_guid TEXT UNIQUE NOT NULL, row_id INTEGER NOT NULL,
          phase TEXT NOT NULL CHECK (phase IN ('prepared', 'dispatching', 'accepted', 'unconfirmed')),
          owner_epoch TEXT, accepted_guid TEXT,
          CHECK ((phase = 'prepared') = (owner_epoch IS NULL)),
          CHECK ((phase = 'accepted') = (accepted_guid IS NOT NULL))
        )
      ''');
    fixture.execute(
      "INSERT INTO $_table VALUES ('gesture','work','envelope','config','part','temp',42,'dispatching','owner',NULL)",
    );
    fixture.execute('PRAGMA user_version = 10');
  } finally {
    fixture.dispose();
  }
  return file;
}

void main() {
  test('two overlapping v10 opens serialize ledger migration before inspecting columns', () async {
    final file = await _v10Fixture();
    final ready = Completer<void>();
    final release = Completer<void>();
    final first = _GatedDatabase(_open(file.path), () async {
      ready.complete();
      await release.future.timeout(_wait);
    }, contender: false);
    final contenderReady = ReceivePort();
    SendPort? contenderRelease;
    try {
      // Capture early failures so the barrier never races an unhandled error.
      final firstOpen = _version(first).then<Object>((version) => version, onError: (Object error) => error);
      await ready.future.timeout(_wait);
      final secondOpen = _runContender(
        file.path,
        contenderReady.sendPort,
      ).then<Object>((version) => version, onError: (Object error) => error);
      final (resume, lockError) = (await contenderReady.first.timeout(_wait)) as (SendPort, int?);
      contenderRelease = resume;
      release.complete();
      expect(await firstOpen.timeout(_wait), 12);
      resume.send(null);
      expect(await secondOpen.timeout(_wait), 12);
      expect(lockError, 5, reason: 'the first connection must already own the SQLite writer lock');
    } finally {
      if (!release.isCompleted) release.complete();
      contenderRelease?.send(null);
      contenderReady.close();
      await first.close();
    }

    final reopened = Db.file(file);
    try {
      expect((await reopened.select('PRAGMA user_version')).single.values.single, 12);
      expect(await reopened.select('SELECT * FROM $_table'), [
        {
          'gesture_id': 'gesture',
          'work_id': 'work',
          'envelope_hash': 'envelope',
          'config_hash': 'config',
          'part_hash': 'part',
          'temp_guid': 'temp',
          'row_id': 42,
          'phase': 'dispatching',
          'owner_epoch': 'owner',
          'accepted_guid': null,
          'claimed_origin_guid': null,
          'permanent_guid': null,
          'permanent_row_id': null,
        },
      ]);
      final indexes = await reopened.select('PRAGMA index_list($_table)');
      expect(indexes.singleWhere((row) => row['name'] == _index)['unique'], 1);
      expect((await reopened.select('PRAGMA index_info($_index)')).single['name'], 'permanent_guid');
      expect((await reopened.select('PRAGMA integrity_check')).single.values.single, 'ok');
    } finally {
      await reopened.close();
    }
  });

  test('failed v12 owner-index creation rolls back ledger columns and missing unread tables', () async {
    final file = await _v10Fixture();
    final raw = _open(file.path);
    try {
      raw.execute('ALTER TABLE $_table ADD COLUMN permanent_guid TEXT');
      raw.execute("UPDATE $_table SET permanent_guid = 'same'");
      raw.execute("""
        INSERT INTO $_table VALUES ('second','second','envelope','config','part','temp-2',43,'dispatching','owner',NULL,'same')
      """);
      final before = raw.select('SELECT * FROM $_table ORDER BY row_id').map(Map<String, Object?>.of).toList();
      final failing = Db.file(file);
      try {
        await expectLater(
          failing.select('PRAGMA user_version'),
          throwsA(isA<SqliteException>().having((error) => error.extendedResultCode, 'extended result code', 2067)),
        );
      } finally {
        await failing.close();
      }
      expect(raw.userVersion, 10);
      expect(
        raw.select("SELECT name FROM sqlite_master WHERE name IN ('live_unread_arrivals', 'apple_read_cutoffs')"),
        isEmpty,
      );
      expect(raw.select('SELECT * FROM $_table ORDER BY row_id').map(Map<String, Object?>.of).toList(), before);
      expect(raw.select('PRAGMA index_list($_table)').map((row) => row['name']), isNot(contains(_index)));
      raw.execute("UPDATE $_table SET permanent_guid = 'different' WHERE row_id = 43");
    } finally {
      raw.dispose();
    }
    final retry = Db.file(file);
    try {
      expect((await retry.select('PRAGMA user_version')).single.values.single, 12);
      expect(await retry.select('SELECT * FROM live_unread_arrivals'), isEmpty);
      expect(await retry.select('SELECT * FROM apple_read_cutoffs'), isEmpty);
      expect(await retry.select('SELECT permanent_guid FROM $_table ORDER BY row_id'), [
        {'permanent_guid': 'same'},
        {'permanent_guid': 'different'},
      ]);
    } finally {
      await retry.close();
    }
  });
}
