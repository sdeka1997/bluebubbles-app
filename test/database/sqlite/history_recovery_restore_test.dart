import 'dart:io';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'history_recovery_preview_test.dart' show seedMessage;

class OversizeDb implements Db {
  OversizeDb(this.inner);
  final Db inner;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => sql == 'PRAGMA page_count'
      ? Future.value([
          {'page_count': 1 << 50},
        ])
      : inner.select(sql, args);
  @override
  Future<T> snapshot<T>(Future<T> Function(DbReader) fn) => inner.snapshot(fn);
  @override
  Future<T> write<T>(Future<T> Function(WriteTx) fn) => inner.write(fn);
}

class CleanupFailureDb extends OversizeDb {
  CleanupFailureDb(super.inner, this.directory, this.detach);
  final Directory directory;
  final bool detach;
  @override
  Future<List<Map<String, Object?>>> select(String sql, [List<Object?> args = const []]) => inner.select(sql, args);
  @override
  Future<void> backupForRecovery(File target) => inner.backupForRecovery(target);
  @override
  Future<T> recoveryWrite<T>(File backup, Future<T> Function(WriteTx) fn) async {
    final result = await inner.recoveryWrite(backup, fn);
    if (detach) {
      // Actual SQLite cleanup error after a real committed transaction.
      await inner.database.customStatement('DETACH DATABASE recovery_before');
    } else {
      // Remove the real reservation first: the production cleanup now gets ENOENT.
      for (final entry in directory.listSync().whereType<Directory>()) {
        entry.deleteSync(recursive: true);
      }
    }
    return result;
  }
}

void main() {
  test('backup validation SQL materializes at most one of many FK violations', () {
    // Execute the actual production raw.select SQL, not a separately maintained query.
    final source = File('lib/database/sqlite/history_recovery_restore.dart').readAsStringSync();
    final sql = RegExp(r"raw\.select\('([^']*foreign_key_check[^']*)'\)").firstMatch(source)!.group(1)!;
    final raw = sqlite.sqlite3.openInMemory();
    addTearDown(raw.dispose);
    raw.execute('CREATE TABLE parent (id INTEGER PRIMARY KEY)');
    raw.execute('CREATE TABLE child (id INTEGER REFERENCES parent(id))');
    raw.execute(
      'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<10000) INSERT INTO child SELECT i FROM n',
    );
    expect(raw.select('PRAGMA foreign_key_check').length, 10000);
    expect(raw.select(sql).length, 1);
    expect(source, contains("raw.select('PRAGMA integrity_check(1)')"));
  });
  for (final detach in [false, true]) {
    test('committed identity survives actual cleanup failure detach=$detach', () async {
      final dir = Directory.systemTemp.createTempSync('restore-cleanup');
      final db = Db.file(File('${dir.path}/live.sqlite'));
      addTearDown(() async {
        await db.close();
        dir.deleteSync(recursive: true);
      });
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'shown'});
      final backups = Directory('${dir.path}/backups');
      final recovery = HistoryRecoveryRestore(CleanupFailureDb(db, backups, detach), backups);
      final plan = await recovery.review('shown');
      final result = await recovery.restore(plan, {1}, 'cleanup');
      expect(result.associations.single.guid, 'm1');
      expect(result.associations.single.destinationChatId, 10);
      expect((await db.select('SELECT chat_id FROM messages WHERE id=1')).single['chat_id'], 10);
      expect((await db.select('SELECT count(*) AS n FROM history_recovery_journal')).single['n'], 1);
    });
  }
  test('cross-page selected identities survive committed-result retry without reapply', () async {
    final dir = Directory.systemTemp.createTempSync('restore-page-result');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    for (var id = 1; id <= 101; id++) {
      await seedMessage(db, id, {'apple_chat_guid': 'shown'});
    }
    final recovery = HistoryRecoveryRestore(db, Directory('${dir.path}/backups'));
    final first = await recovery.review('shown');
    final second = await recovery.page(first, first.inventory.nextAfterId!);
    final result = await recovery.restore(second, {1, 101}, 'pages');
    expect(result.associations.map((r) => r.guid).toSet(), {'m1', 'm101'});
    expect(result.associations.every((r) => r.sourceChatId == null && r.destinationChatId == 10), true);
    await db.write((tx) => tx.execute('UPDATE messages SET chat_id = NULL WHERE id IN (1, 101)'));
    final retry = await recovery.restore(second, {1, 101}, 'pages');
    expect(retry.associations.map((r) => r.guid).toSet(), {'m1', 'm101'});
    expect(
      (await db.select('SELECT chat_id FROM messages WHERE id IN (1, 101)')).every((r) => r['chat_id'] == null),
      true,
    );
    expect((await db.select('SELECT count(*) AS n FROM history_recovery_journal')).single['n'], 1);
  });
  test('paged review preserves epoch and unrelated receipt invalidates it', () async {
    final dir = Directory.systemTemp.createTempSync('restore-page');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    for (var id = 1; id <= 101; id++) {
      await seedMessage(db, id, {'apple_chat_guid': 'shown'});
    }
    final recovery = HistoryRecoveryRestore(db, Directory('${dir.path}/backups'));
    final first = await recovery.review('shown');
    final second = await recovery.page(first, first.inventory.nextAfterId!);
    expect(second.stamp, first.stamp);
    expect(second.inventory.rows.single['id'], 101);
    expect(second.inventory.totalCount, 101);
    await db.write((tx) => tx.execute('UPDATE messages SET date_read_us = 7 WHERE id = 2'));
    await expectLater(recovery.page(first, 100), throwsStateError);
    await expectLater(recovery.restore(second, {101}, 'stale'), throwsStateError);
    expect((await db.select('SELECT chat_id FROM messages WHERE id=101')).single['chat_id'], isNull);
  });
  test('comparison attachment is read-only and detached after rollback', () async {
    final dir = Directory.systemTemp.createTempSync('restore-attachment');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await db.select('SELECT count(*) FROM messages');
    final backup = File('${dir.path}/backup.sqlite');
    await db.backupForRecovery(backup);
    await expectLater(
      db.recoveryWrite(backup, (tx) => tx.execute("INSERT INTO recovery_before.storage_meta VALUES ('forbidden','1')")),
      throwsA(anything),
    );
    expect((await db.select('PRAGMA database_list')).any((r) => r['name'] == 'recovery_before'), isFalse);
    await db.write((tx) => tx.execute("INSERT INTO storage_meta VALUES ('later','1')"));
  });
  for (final event in [
    'AFTER INSERT ON history_recovery_journal',
    'AFTER UPDATE OF chat_id ON messages WHEN NEW.id = 1',
  ]) {
    for (final effect in [
      "UPDATE messages SET text = 'corrupted' WHERE id = 2",
      "INSERT OR REPLACE INTO storage_meta VALUES ('regroup_pending', '1')",
      "UPDATE chats SET display_name = 'corrupted' WHERE id = 10",
      "UPDATE history_recovery_journal SET digest = 'corrupted'",
      "INSERT INTO attachments (guid, has_live_photo, is_downloaded) VALUES ('unexpected', 0, 0)",
      "INSERT INTO messages_fts(messages_fts) VALUES ('delete-all')",
      "INSERT INTO native_origin_revisions VALUES ('unrelated', 1)",
      "UPDATE native_origin_revisions SET revision = revision + 100 WHERE guid = 'shown'",
      "DELETE FROM native_origin_revisions WHERE guid = 'shown'",
    ]) {
      if (event.contains('UPDATE') && effect.contains('UPDATE history_recovery_journal')) continue;
      test('mutation is audited: $event: $effect', () async {
        final dir = Directory.systemTemp.createTempSync('restore-final');
        final db = Db.file(File('${dir.path}/live.sqlite'));
        addTearDown(() async {
          await db.close();
          dir.deleteSync(recursive: true);
        });
        await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        await seedMessage(db, 1, {'apple_chat_guid': 'shown'});
        await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'text': 'searchable text'});
        final recovery = HistoryRecoveryRestore(db, Directory('${dir.path}/backups'));
        await recovery.review('shown');
        await db.database.customStatement('CREATE TRIGGER final_effect $event BEGIN $effect; END');
        final plan = await recovery.review('shown');
        final before = await db.select('SELECT * FROM messages ORDER BY id');
        final chats = await db.select('SELECT * FROM chats ORDER BY id');
        final attachments = await db.select('SELECT * FROM attachments');
        final revisions = await db.select('SELECT * FROM native_origin_revisions ORDER BY guid');
        await expectLater(recovery.restore(plan, {1}, 'final'), throwsStateError);
        expect(await db.select('SELECT * FROM messages ORDER BY id'), before);
        expect(await db.select('SELECT * FROM chats ORDER BY id'), chats);
        expect(await db.select('SELECT * FROM attachments'), attachments);
        expect(await db.select('SELECT * FROM native_origin_revisions ORDER BY guid'), revisions);
        expect(await db.select('SELECT * FROM history_recovery_journal'), isEmpty);
        expect(await db.select("SELECT * FROM storage_meta WHERE key = 'regroup_pending'"), isEmpty);
      });
    }
  }
  test('actual destination space gate refuses before backup or association mutation', () async {
    final dir = Directory.systemTemp.createTempSync('restore-space');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    await seedMessage(db, 1, {'apple_chat_guid': 'shown'});
    // Only the requested capacity is inflated; df and storage are real.
    final recovery = HistoryRecoveryRestore(OversizeDb(db), Directory('${dir.path}/backups'));
    final plan = await recovery.review('shown');
    final before = await db.select('SELECT * FROM messages');
    await expectLater(recovery.restore(plan, {1}, 'space'), throwsStateError);
    expect(await db.select('SELECT * FROM messages'), before);
    expect(await db.select('SELECT * FROM history_recovery_journal'), isEmpty);
    expect(Directory('${dir.path}/backups').listSync(), isEmpty);
  });
  // Separate executors intentionally exercise two connections to one file.
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  for (final mutation in [
    'associationABA',
    'originABA',
    'deletionABA',
    'chatABA',
    'messageABA',
    'receipt',
    'edit',
    'topology',
    'pending',
    'journalFailure',
    'sqlFailure',
    'backupFailure',
    'foreignKeyFailure',
    'userVersion',
  ]) {
    test('fails closed without partial changes: $mutation', () async {
      final dir = Directory.systemTemp.createTempSync('restore-guard');
      final db = Db.file(File('${dir.path}/live.sqlite'));
      addTearDown(() async {
        await db.close();
        dir.deleteSync(recursive: true);
      });
      await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
      await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      await seedMessage(db, 1, {'apple_chat_guid': 'shown'});
      await seedMessage(db, 2, {'apple_chat_guid': 'shown'});
      final restore = HistoryRecoveryRestore(db, Directory('${dir.path}/backups'));
      await restore.review('shown');
      if (mutation == 'journalFailure') {
        await db.database.customStatement(
          "CREATE TRIGGER reject_journal BEFORE INSERT ON history_recovery_journal BEGIN SELECT RAISE(ABORT, 'test journal failure'); END",
        );
      }
      if (mutation == 'sqlFailure') {
        await db.database.customStatement(
          "CREATE TRIGGER reject_second BEFORE UPDATE OF chat_id ON messages WHEN NEW.id = 2 BEGIN SELECT RAISE(ABORT, 'test update failure'); END",
        );
      }
      if (mutation == 'foreignKeyFailure') {
        await db.database.customStatement('PRAGMA foreign_keys = OFF');
        await db.database.customStatement('INSERT INTO chat_handles (chat_id, handle_id) VALUES (10, 999)');
        await db.database.customStatement('PRAGMA foreign_keys = ON');
        await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
      }
      final plan = await restore.review('shown');
      switch (mutation) {
        case 'associationABA':
          await db.database.customStatement('UPDATE messages SET chat_id = 10 WHERE id = 1');
          await db.database.customStatement('UPDATE messages SET chat_id = NULL WHERE id = 1');
        case 'originABA':
          await db.database.customStatement("UPDATE messages SET apple_chat_guid = 'absent' WHERE id = 1");
          await db.database.customStatement("UPDATE messages SET apple_chat_guid = 'shown' WHERE id = 1");
        case 'deletionABA':
          await db.database.customStatement('UPDATE messages SET date_deleted_us = 1 WHERE id = 1');
          await db.database.customStatement('UPDATE messages SET date_deleted_us = NULL WHERE id = 1');
        case 'chatABA':
          await db.database.customStatement('DELETE FROM chats WHERE id = 10');
          await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
          await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
        case 'messageABA':
          await db.database.customStatement('DELETE FROM messages WHERE id = 1');
          await seedMessage(db, 1, {'apple_chat_guid': 'shown'});
        case 'receipt':
          final second = Db.file(File('${dir.path}/live.sqlite'));
          await second.write((tx) => tx.execute('UPDATE messages SET date_read_us = 999 WHERE id = 1'));
          await second.close();
        case 'edit':
          await db.database.customStatement("UPDATE messages SET text = 'new edit' WHERE id = 1");
        case 'topology':
          await db.database.customStatement("UPDATE chats SET thread_key = 'changed' WHERE id = 10");
        case 'pending':
          await db.database.customStatement("INSERT OR REPLACE INTO storage_meta VALUES ('regroup_pending','1')");
        case 'userVersion':
          await db.database.customStatement('PRAGMA user_version = 999');
        case 'backupFailure':
          Directory('${dir.path}/backups').createSync();
          File('${dir.path}/backups/attempt.sqlite').writeAsStringSync('occupied');
      }
      final before = await db.select('SELECT * FROM messages ORDER BY id');
      await expectLater(restore.restore(plan, {1, 2}, 'attempt'), throwsA(anything));
      expect(await db.select('SELECT * FROM messages ORDER BY id'), before);
      expect(await db.select('SELECT * FROM history_recovery_journal'), isEmpty);
    });
  }

  test('explicit selection changes only association with durable backup and journal', () async {
    final dir = Directory.systemTemp.createTempSync('restore-test');
    final db = Db.file(File('${dir.path}/live.sqlite'));
    addTearDown(() async {
      await db.close();
      dir.deleteSync(recursive: true);
    });
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement("DELETE FROM storage_meta WHERE key = 'regroup_pending'");
    await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'text': 'preserve', 'is_sent': null});
    await seedMessage(db, 2, {'apple_chat_guid': 'shown'});
    final before = await db.select('SELECT * FROM messages ORDER BY id');
    final restore = HistoryRecoveryRestore(db, Directory('${dir.path}/backups'));
    final plan = await restore.review('shown');
    await restore.restore(plan, {1}, 'operation1');
    expect(Directory('${dir.path}/backups').statSync().mode & 0x1ff, 0x1c0);
    expect(File('${dir.path}/backups/operation1.sqlite').statSync().mode & 0x1ff, 0x180);
    await expectLater(restore.restore(plan, {2}, 'operation1'), throwsStateError);
    final after = await db.select('SELECT * FROM messages ORDER BY id');
    expect(after[0], {...before[0], 'chat_id': 10});
    expect(after[1], before[1]);
    expect((await db.select('SELECT * FROM history_recovery_journal')).length, 1);
    expect(Directory('${dir.path}/backups').listSync().whereType<File>().isNotEmpty, true);
    await restore.restore(plan, {1}, 'operation1');
    expect(await db.select('SELECT * FROM messages ORDER BY id'), after);
    expect((await db.select('SELECT latest_message_id FROM chats WHERE id = 10')).single['latest_message_id'], 1);
    final backupDb = Db.file(File('${dir.path}/backups/operation1.sqlite'));
    expect(await backupDb.select('SELECT * FROM messages ORDER BY id'), before);
    await backupDb.close();
    final reopened = Db.file(File('${dir.path}/live.sqlite'));
    expect(await reopened.select('SELECT * FROM messages ORDER BY id'), after);
    expect((await reopened.select('SELECT * FROM history_recovery_journal')).length, 1);
    await reopened.close();
  });
}
