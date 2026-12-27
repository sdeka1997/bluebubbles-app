import 'dart:io';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/native_chat_presence.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:sqlite3/sqlite3.dart' as raw;

import 'sqlite_seed.dart';

void main() {
  // These are intentionally independent SQLite connections to the same file.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory root;
  late File file;
  late Db db;
  late Db writer;
  const a = 'iMessage;-;a@example.invalid';
  const b = 'iMessage;-;b@example.invalid';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('native-presence-race-');
    file = File('${root.path}/test.db');
    db = Db.file(file);
    final seed = Seed()
      ..chat(1, guid: a)
      ..chat(2, guid: b);
    seed.message(1, 1, baseMs, originalRowId: 101);
    seed.message(2, 2, baseMs + 1, originalRowId: 102);
    await seed.into(db);
    await db.write((tx) async {}); // Finish production regrouping before capture.
    writer = Db.file(file);
    await writer.select('SELECT 1');
  });
  tearDown(() async {
    await writer.close();
    await db.close();
    await root.delete(recursive: true);
  });

  test('another connection changing origin B does not block retirement of absent origin A', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await writer.write((tx) => tx.execute('UPDATE messages SET date_read_us = 42 WHERE guid = ?', ['m2']));

    expect(await presence.retire(captured, {b}, mayRetire: () => true), {a});
    await db.close();
    db = Db.file(file); // Verify persisted visibility through an actual reopen.
    final rows = await db.select('SELECT guid, date_deleted_us, date_read_us FROM messages ORDER BY id');
    expect(rows[0]['date_deleted_us'], isNotNull);
    expect(rows[1]['date_deleted_us'], isNull);
    expect(rows[1]['date_read_us'], 42);
  });

  test('a same-origin write invalidates only that origin in a missing batch', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await writer.write((tx) => tx.execute('UPDATE messages SET text = ? WHERE guid = ?', ['changed', 'm1']));
    expect(await presence.retire(captured, {}, mayRetire: () => true), {b});
    final rows = await db.select('SELECT date_deleted_us FROM messages ORDER BY id');
    expect(rows[0]['date_deleted_us'], isNull);
    expect(rows[1]['date_deleted_us'], isNotNull);
  });

  test('a same-connection unrelated write does not block retirement', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await db.write((tx) => tx.execute('UPDATE messages SET date_read_us = 42 WHERE guid = ?', ['m2']));
    expect(await presence.retire(captured, {b}, mayRetire: () => true), {a});
  });

  for (final column in ['text_field_text', 'text_field_attachments_json']) {
    test('a persisted $column draft protects its origin before and after capture', () async {
      final presence = NativeChatPresenceRepo(db);
      final captured = await presence.capture();
      final value = column == 'text_field_text' ? 'draft' : '[{"guid":"local-file"}]';
      await writer.write((tx) => tx.execute('UPDATE chats SET $column = ? WHERE guid = ?', [value, a]));
      expect(await presence.retire(captured, {b}, mayRetire: () => true), isEmpty);
      expect(await presence.retire(await presence.capture(), {b}, mayRetire: () => true), isEmpty);
      expect((await db.select('SELECT date_deleted_us FROM messages WHERE id = 1')).single['date_deleted_us'], isNull);
    });
  }

  test('new pending send on a captured origin survives retirement', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    final seed = Seed();
    seed.message(3, 1, baseMs + 2, guid: 'temp-new-pending');
    await seed.into(writer);
    await writer.write((tx) async {});
    expect(await presence.retire(captured, {b}, mayRetire: () => true), isEmpty);
    expect(await presence.retire(await presence.capture(), {b}, mayRetire: () => true), isEmpty);
    final rows = await db.select('SELECT date_deleted_us FROM messages WHERE apple_chat_guid = ?', [a]);
    expect(rows, hasLength(2));
    expect(rows.every((row) => row['date_deleted_us'] == null), isTrue);
  });

  test('recreating a previously absent cached chat invalidates its capture', () async {
    await db.write((tx) => tx.execute('DELETE FROM chats WHERE guid = ?', [a]));
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    final seed = Seed()..chat(3, guid: a);
    await seed.into(writer);
    await writer.write((tx) async {});
    expect(await presence.retire(captured, {b}, mayRetire: () => true), isEmpty);
    expect((await db.select('SELECT date_deleted_us FROM messages WHERE id = 1')).single['date_deleted_us'], isNull);
  });

  test('deleting and recreating the same message cannot reuse capture authority', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await writer.write((tx) => tx.execute('DELETE FROM messages WHERE id = 1'));
    final seed = Seed();
    seed.message(1, 1, baseMs, originalRowId: 101);
    await seed.into(writer);
    await writer.write((tx) async {});
    expect(await presence.retire(captured, {b}, mayRetire: () => true), isEmpty);
  });

  test('an attachment update protects only its own native origin', () async {
    final seed = Seed()..attachment(1, 1);
    await seed.into(db);
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await writer.write((tx) => tx.execute('UPDATE attachments SET mime_type = ? WHERE id = 1', ['image/png']));
    expect(await presence.retire(captured, {}, mayRetire: () => true), {b});
    expect((await db.select('SELECT date_deleted_us FROM messages WHERE id = 1')).single['date_deleted_us'], isNull);
  });

  test('restoration below the newest row invalidates a stale absence snapshot', () async {
    final seed = Seed();
    seed.message(3, 1, baseMs + 2, originalRowId: 103, deleted: true);
    seed.message(4, 1, baseMs + 3, originalRowId: 104);
    await seed.into(db);
    await db.write((tx) async {});
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    final before = await db.select(
      'SELECT max(id) AS newest FROM messages WHERE apple_chat_guid = ? AND date_deleted_us IS NULL',
      [a],
    );

    // A message-restored event applies through this production repository path.
    // The server roster was captured before that newer evidence arrived.
    expect(await writer.write((tx) => MessageRepo(writer).restore(tx, 'm3')), isTrue);
    final after = await db.select(
      'SELECT max(id) AS newest FROM messages WHERE apple_chat_guid = ? AND date_deleted_us IS NULL',
      [a],
    );
    expect(after, before, reason: 'a newest-row watermark cannot detect this restoration');
    expect((await db.select('SELECT id FROM chats WHERE guid = ?', [a])).single['id'], 1);

    final retired = await presence.retire(captured, {b}, mayRetire: () => true);
    expect(retired, isEmpty, reason: 'the snapshot must not hide a subsequently restored message');
    expect(
      (await db.select('SELECT date_deleted_us FROM messages WHERE guid = ?', ['m3'])).single['date_deleted_us'],
      isNull,
    );
  });

  test('a rolled-back write does not invalidate an unchanged origin', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await expectLater(
      writer.write<void>((tx) async {
        await tx.execute('UPDATE messages SET text = ? WHERE id = 1', ['rolled back']);
        throw StateError('test rollback');
      }),
      throwsStateError,
    );
    expect(await presence.retire(captured, {b}, mayRetire: () => true), {a});
  });

  test('active unsaved work at final commit rolls back rows, revisions and change events', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    final before = await db.select('SELECT * FROM native_origin_revisions ORDER BY guid');
    final events = <DbChanges>[];
    final sub = db.changes.listen(events.add);
    var checks = 0;
    expect(await presence.retire(captured, {b}, mayRetire: () => ++checks == 1), isEmpty);
    await sub.cancel();
    expect(checks, 2);
    expect(events, isEmpty);
    expect(await db.select('SELECT * FROM native_origin_revisions ORDER BY guid'), before);
    expect((await db.select('SELECT date_deleted_us FROM messages WHERE id = 1')).single['date_deleted_us'], isNull);
    expect(await presence.retire(captured, {b}, mayRetire: () => true), {
      a,
    }, reason: 'rollback preserves the original capture too');
  });

  test('pending regrouping preserves every candidate', () async {
    final presence = NativeChatPresenceRepo(db);
    final captured = await presence.capture();
    await writer.writeSendOutcome(
      (tx) => tx.execute("INSERT OR REPLACE INTO storage_meta (key, value) VALUES ('regroup_pending', '1')"),
    );
    expect(await presence.retire(captured, {b}, mayRetire: () => true), isEmpty);
  });

  for (final partial in [false, true]) {
    test('v12 file upgrade installs all revision triggers, partialDDL=$partial', () async {
      await writer.close();
      await db.close();
      final old = raw.sqlite3.open(file.path);
      try {
        for (final row in old.select(
          "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE '%_native_origin_%'",
        )) {
          old.execute('DROP TRIGGER "${row['name']}"');
        }
        old.execute('DROP TABLE native_origin_revisions');
        old.execute('PRAGMA user_version = 12');
        if (partial) {
          // Simulate a kill between additive DDL statements without inventing
          // another schema: use the actual table/first trigger definitions.
          old.execute(nativeOriginRevisionsTable);
          old.execute(nativeOriginRevisionTriggers.first);
        }
      } finally {
        old.dispose();
      }
      db = Db.file(file);
      expect((await db.select('PRAGMA user_version')).single.values.single, 15);
      expect(
        (await db.select(
          "SELECT count(*) AS n FROM sqlite_master WHERE type = 'trigger' AND name LIKE '%_native_origin_%'",
        )).single['n'],
        10,
      );
      expect((await db.select('SELECT count(*) AS n FROM messages')).single['n'], 2);
      expect(
        await db.select('SELECT * FROM native_origin_revisions'),
        isEmpty,
        reason: 'upgrade is additive metadata DDL, without scanning/backfilling history',
      );
      writer = Db.file(file);
      final presence = NativeChatPresenceRepo(db);
      final captured = await presence.capture();
      await writer.write((tx) => tx.execute('UPDATE messages SET text = ? WHERE id = 1', ['after upgrade']));
      expect(await presence.retire(captured, {}, mayRetire: () => true), {b});
    });
  }
}
