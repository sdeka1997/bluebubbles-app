import 'dart:io';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:flutter_test/flutter_test.dart';

import 'history_recovery_preview_test.dart' show seedMessage;

void main() {
  test('bulk review across conversations restores only selected eligible rows in one commit', () async {
    final directory = Directory.systemTemp.createTempSync('bulk-restore-');
    final db = Db.file(File('${directory.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      directory.deleteSync(recursive: true);
    });
    await db.database.customStatement(
      "INSERT INTO chats (id, guid, display_name) VALUES (10, 'first', 'First'), (20, 'second', 'Second')",
    );
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    await seedMessage(db, 1, {'apple_chat_guid': 'first', 'text': 'one'});
    await seedMessage(db, 2, {'apple_chat_guid': 'second', 'text': 'two'});
    await seedMessage(db, 3, {'apple_chat_guid': 'second', 'text': 'not selected'});
    await seedMessage(db, 4, {'apple_chat_guid': 'unknown', 'text': 'unknown origin'});
    final restore = HistoryRecoveryRestore(db, Directory('${directory.path}/backups'));
    final plan = await restore.reviewAll();
    expect(plan.inventory.rows.map((r) => r['id']), [1, 2, 3]);
    expect(plan.inventory.rows.map((r) => r['destination_label']), ['First', 'Second', 'Second']);
    final result = await restore.restore(plan, {1, 2}, 'bulk');
    expect(result.affectedChatIds, {10, 20});
    expect((await db.select('SELECT chat_id FROM messages ORDER BY id')).map((r) => r['chat_id']), [
      10,
      20,
      null,
      null,
    ]);
    expect((await db.select('SELECT count(*) AS n FROM history_recovery_journal')).single['n'], 1);
    await expectLater(restore.restore(plan, {1, 3}, 'bulk'), throwsStateError);
  });
}
