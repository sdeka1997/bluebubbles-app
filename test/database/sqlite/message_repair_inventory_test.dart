import 'dart:io';
import 'dart:isolate';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/message_repair_inventory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'history_recovery_preview_test.dart' show seedMessage;

Future<(SendPort, int?)> _workerWriteProbe(DbReader reader, Null _) async {
  try {
    await reader.select("UPDATE chats SET display_name = 'unexpected' WHERE id = 1 RETURNING id");
    return (Isolate.current.controlPort, null);
  } on SqliteException catch (error) {
    return (Isolate.current.controlPort, error.resultCode);
  }
}

void main() {
  test('file worker is a separate read-only isolate and returns bounded inventory pages', () async {
    final dir = Directory.systemTemp.createTempSync('repair-pages');
    final file = Db.file(File('${dir.path}/pages.sqlite'));
    addTearDown(() async {
      await file.close();
      dir.deleteSync(recursive: true);
    });
    await file.database.customStatement("INSERT INTO chats (id, guid) VALUES (1, 'one'), (2, 'two')");
    await seedMessage(file, 1, {'apple_chat_guid': 'one'});
    await seedMessage(file, 2, {'apple_chat_guid': 'two'});
    final pending = {'apple_chat_guid': 'one', 'chat_id': 1, 'is_from_me': 1, 'is_sent': 0};
    await seedMessage(file, 3, pending);
    await seedMessage(file, 4, pending);
    final before = await file.select('SELECT * FROM messages ORDER BY id');
    await file.database.exclusively(() async {
      final (port, resultCode) = await file.readOffIsolate(null, _workerWriteProbe);
      expect(port, isNot(Isolate.current.controlPort));
      expect(resultCode, 8); // SQLITE_READONLY
      final page = await pageRepairHistory(file, 1);
      expect(page.items.map((g) => (g.chatId, g.count)), [(2, 1)]);
      final first = await pagePendingRepair(file, ceiling: 4, afterId: 0, pageSize: 1);
      expect(first.items.map((m) => m.id), [3]);
      final next = await pagePendingRepair(file, ceiling: 4, afterId: first.nextAfterId!, pageSize: 1);
      expect(next.items.map((m) => m.id), [4]);
      expect(next.nextAfterId, isNull);
    });
    expect(await file.select('SELECT * FROM messages ORDER BY id'), before);
  });

  late Db db;
  setUp(() async {
    db = Db.memory();
    await db.database.customStatement('''INSERT INTO chats (id, guid, thread_key, display_name, date_deleted_us)
      VALUES (10, 'first', 'merged', 'First', NULL), (20, 'copy', 'merged', NULL, NULL),
      (30, 'other', NULL, 'Other', NULL), (40, 'deleted', NULL, NULL, 1)''');
  });
  tearDown(() => db.close());

  test('history pages group exact origins by live destination and never read message bodies or write', () async {
    await seedMessage(db, 1, {'apple_chat_guid': 'copy', 'text': 'x' * 10000});
    await seedMessage(db, 2, {'apple_chat_guid': 'first'});
    await seedMessage(db, 3, {'apple_chat_guid': 'other'});
    await seedMessage(db, 4, {'apple_chat_guid': 'deleted'});
    await seedMessage(db, 5, {'apple_chat_guid': 'absent'});
    await seedMessage(db, 6, {'apple_chat_guid': 'first', 'date_deleted_us': 1});
    await seedMessage(db, 7, {'apple_chat_guid': 'first', 'associated_message_guid': 'parent'});
    await seedMessage(db, 8, {'apple_chat_guid': 'first', 'chat_id': 10});
    await db.database.customStatement('DROP TRIGGER messages_file_update');
    await db.database.customStatement('UPDATE messages SET chat_id = 30 WHERE id = 2');
    final inventory = MessageRepairInventory(db);
    final before = await db.select('SELECT * FROM messages ORDER BY id');
    final statements = await db.recordStatements(() async {
      final first = await inventory.history(pageSize: 1);
      expect(first.items.map((g) => (g.chatId, g.chatGuid, g.label, g.count)), [(10, 'first', 'First', 2)]);
      expect(first.nextAfterId, 10);
      final next = await inventory.history(afterId: first.nextAfterId!, pageSize: 1);
      expect(next.items.map((g) => (g.chatId, g.count)), [(30, 1)]);
      expect(next.nextAfterId, isNull);
      expect(await inventory.skippedHistory(), (excluded: 2, unknownOrigin: 2));
    });
    expect(statements, isNotEmpty);
    expect(
      statements.every((s) => !RegExp(r'\b(text|subject|INSERT|UPDATE|DELETE)\b', caseSensitive: false).hasMatch(s.$1)),
      isTrue,
    );
    expect(await db.select('SELECT * FROM messages ORDER BY id'), before);
  });

  test('status pages filter before limiting and honor the reviewed row-id ceiling', () async {
    final pending = {'apple_chat_guid': 'first', 'chat_id': 10, 'is_from_me': 1, 'is_sent': 0};
    await seedMessage(db, 1, {...pending, 'guid': 'temp1'});
    await seedMessage(db, 2, {...pending, 'guid': 'bad/path'});
    await seedMessage(db, 3, {...pending, 'is_sent': null});
    await seedMessage(db, 4, {...pending, 'error': 1});
    await seedMessage(db, 5, {...pending, 'date_delivered_us': 123});
    await seedMessage(db, 6, {...pending, 'date_read_us': 456});
    await seedMessage(db, 7, {...pending, 'is_delivered': 1});
    await seedMessage(db, 8, {...pending, 'chat_id': null});
    await seedMessage(db, 9, {...pending, 'associated_message_guid': 'm1'});
    await seedMessage(db, 10, {...pending, 'is_from_me': 0});
    await seedMessage(db, 11, {...pending, 'date_deleted_us': 1});
    await seedMessage(db, 12, {...pending, 'item_type': 3, 'group_action_type': 3});
    await seedMessage(db, 13, {...pending, 'apple_chat_guid': 'deleted', 'chat_id': 40});
    await seedMessage(db, 14, pending);
    await seedMessage(db, 15, pending);
    final inventory = MessageRepairInventory(db);
    final ceiling = await inventory.statusCeiling();
    await seedMessage(db, 16, pending);
    expect(await inventory.pendingCount(ceiling), 2);
    final first = await inventory.pending(ceiling: ceiling, pageSize: 1);
    expect(first.items.map((m) => (m.id, m.chatId, m.guid)), [(14, 10, 'm14')]);
    expect(first.nextAfterId, 14);
    final next = await inventory.pending(ceiling: ceiling, afterId: first.nextAfterId!, pageSize: 1);
    expect(next.items.map((m) => m.id), [15]);
    expect(next.nextAfterId, isNull);
    await db.database.customStatement('ANALYZE');
    final statements = await db.recordStatements(() async => inventory.pending(ceiling: ceiling, afterId: 14));
    final statement = statements.singleWhere((s) => s.$1.contains('FROM messages'));
    final plan = await db.select('EXPLAIN QUERY PLAN ${statement.$1}', statement.$2);
    expect(
      plan.map((r) => r['detail']).join('\n'),
      contains('SEARCH m USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)'),
    );
  });
}
