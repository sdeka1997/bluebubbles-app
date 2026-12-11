import 'dart:io';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as raw;

import 'schema_v2_test.dart' show writeS1File;

void main() {
  for (final version in [1, 8]) {
    test('v$version to v9 preserves history and nullable send evidence across reopen', () async {
      final dir = Directory.systemTemp.createTempSync('bb_schema_v9_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = writeS1File(dir);
      if (version == 8) {
        // Materialize the real v8 schema using the production migration, then
        // remove only v9's additive column, not a mock table declaration.
        final seed = Db.file(file);
        await seed.select('SELECT id FROM messages');
        await seed.close();
        final old = raw.sqlite3.open(file.path);
        old.execute('ALTER TABLE messages DROP COLUMN is_sent');
        old.execute('PRAGMA user_version = 8');
        old.dispose();
      }
      final beforeDb = raw.sqlite3.open(file.path);
      final before = [
        for (final row in beforeDb.select('SELECT * FROM messages ORDER BY id')) Map<String, Object?>.from(row),
      ];
      expect(beforeDb.select('PRAGMA table_info(messages)').where((r) => r['name'] == 'is_sent'), isEmpty);
      beforeDb.dispose();

      var db = Db.file(file);
      try {
        expect((await db.select('PRAGMA user_version')).single.values.single, 12);
        expect((await db.select('PRAGMA table_info(messages)')).where((r) => r['name'] == 'is_sent'), hasLength(1));
        final after = await db.select('SELECT * FROM messages ORDER BY id');
        final expected = [
          for (final row in before) {...row, 'is_sent': null},
        ];
        if (version == 1) {
          // Existing v2/v6/v8 repairs are intentional, not v9 mutations.
          expected[0]['has_attachments'] = 1;
          expected[0]['apple_chat_guid'] = 'c1';
          expected[1]['chat_id'] = null;
          expected[1]['handle_relation_id'] = null;
          expected[2]['apple_chat_guid'] = 'c1';
        }
        expect(
          after,
          expected,
          reason: 'every historical message column and row is preserved except established repairs',
        );
        expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
        expect((await db.select('PRAGMA integrity_check')).single.values.single, 'ok');
        await db.write((tx) async {
          await tx.execute('UPDATE messages SET is_sent = 0 WHERE id = 2');
          await tx.execute('UPDATE messages SET is_sent = 1 WHERE id = 3');
        });
        await db.close();
        db = Db.file(file);
        expect(await db.select('SELECT id, is_sent FROM messages ORDER BY id'), [
          {'id': 1, 'is_sent': null},
          {'id': 2, 'is_sent': 0},
          {'id': 3, 'is_sent': 1},
        ]);
        expect((await db.select('PRAGMA integrity_check')).single.values.single, 'ok');
      } finally {
        await db.close();
      }
    });
  }
}
