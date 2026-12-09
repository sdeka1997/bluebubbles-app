import 'dart:ffi';
import 'dart:io';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:sqlite3/open.dart' as loader;

void main() {
  // Match Android's default: URI interpretation is off unless the connection
  // explicitly opts in. This test file runs in its own flutter_tester process.
  final library = loader.open.openSqlite();
  final config = library.lookupFunction<Int32 Function(Int32, VarArgs<(Int32,)>), int Function(int, int)>(
    'sqlite3_config',
  );
  final configured = config(17, 0); // SQLITE_CONFIG_URI

  for (final memory in [false, true]) {
    test('read-only recovery attach with URI default disabled memory=$memory', () async {
      expect(configured, 0, reason: 'Must configure SQLite before initialization');
      final dir = Directory.systemTemp.createTempSync('recovery-uri');
      final backup = File('${dir.path}/backup space # ? % \' ü.sqlite');
      final raw = sqlite.sqlite3.open(backup.path);
      raw.execute('CREATE TABLE marker (n INTEGER)');
      raw.execute('INSERT INTO marker VALUES (7)');
      raw.dispose();
      final before = backup.readAsBytesSync();
      final live = File('${dir.path}/nested/live # ? %.sqlite');
      final db = memory ? Db.memory() : Db.file(live);
      addTearDown(() async {
        await db.close();
        dir.deleteSync(recursive: true);
      });
      await db.database.customStatement("DELETE FROM storage_meta WHERE key='regroup_pending'");
      for (final rollback in [false, true]) {
        final operation = db.recoveryWrite(backup, (tx) async {
          expect((await tx.select('SELECT n FROM recovery_before.marker')).single['n'], 7);
          await expectLater(
            tx.execute('UPDATE recovery_before.marker SET n=8'),
            throwsA(isA<sqlite.SqliteException>().having((e) => e.resultCode, 'readonly', 8)),
          );
          await tx.execute("INSERT OR REPLACE INTO storage_meta (key,value) VALUES ('uri-test','yes')");
          if (rollback) throw StateError('rollback');
        });
        if (rollback) {
          await expectLater(operation, throwsStateError);
        } else {
          await operation;
        }
        expect((await db.select('PRAGMA database_list')).any((r) => r['name'] == 'recovery_before'), false);
        expect(backup.readAsBytesSync(), before);
      }
      if (!memory) expect(live.existsSync(), true);
    });
  }
}
