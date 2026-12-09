import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_preview.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> seedMessage(Db db, int id, Map<String, Object?> values) async {
  final row = <String, Object?>{
    'id': id,
    'guid': 'm$id',
    'sort_at_us': 100,
    'date_created_us': 100,
    'has_attachments': 0,
    'has_reactions': 0,
    'error': 0,
    'has_apple_payload_data': 0,
    'was_delivered_quietly': 0,
    'did_notify_recipient': 0,
    'is_bookmarked': 0,
    'is_delivered': 0,
    'has_effect_played': 0,
    ...values,
  };
  await db.database.customStatement(
    'INSERT INTO messages (${row.keys.join(',')}) VALUES (${List.filled(row.length, '?').join(',')})',
    row.values.toList(),
  );
}

void main() {
  test('inventory bounds default page and text payload independently of total rows', () async {
    final db = Db.memory();
    addTearDown(db.close);
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    for (var id = 1; id <= 105; id++) {
      await seedMessage(db, id, {'apple_chat_guid': 'shown', 'text': 'x' * 4096});
    }
    final result = await HistoryRecoveryPreview(db).scan('shown');
    expect(result.rows.length, 100);
    expect(result.totalCount, 105);
    expect(result.counts['ambiguousUnlinked'], 105);
    expect(result.hasMore, isTrue);
    final second = await HistoryRecoveryPreview(db).scan('shown', afterId: result.nextAfterId!);
    expect(second.rows.map((r) => r['id']), [101, 102, 103, 104, 105]);
    expect(second.totalCount, 105);
    expect(second.hasMore, isFalse);
    for (final analyzed in [false, true]) {
      if (analyzed) await db.database.customStatement('ANALYZE');
      final statements = await db.recordStatements(() async {
        await HistoryRecoveryPreview(db).scan('shown');
      });
      for (final statement in statements.where((s) => s.$1.startsWith('WITH'))) {
        final plan = await db.select('EXPLAIN QUERY PLAN ${statement.$1}', statement.$2);
        final detail = plan.map((r) => r['detail']).join('\n');
        expect(detail, contains('messages_apple_chat'));
        expect(detail, contains('messages_chat_time'));
        expect(detail, isNot(contains('ANY(chat_id)')), reason: 'Must seek actual copy IDs: $detail');
        expect(RegExp(r'SCAN m(?:$|\s)').hasMatch(detail), isFalse, reason: detail);
      }
    }
    expect(result.rows.every((r) => (r['text'] as String).length <= 256), isTrue);
  });
  test('unknown origin on noncanonical copy is inventoried but never eligible', () async {
    final db = Db.memory();
    addTearDown(db.close);
    await db.database.customStatement(
      "INSERT INTO chats (id, guid, thread_key) VALUES (10, 'shown', 't'), (20, 'copy', 't')",
    );
    await seedMessage(db, 1, {'chat_id': 20});
    await db.database.customStatement('DROP TRIGGER messages_file_update');
    await db.database.customStatement('UPDATE messages SET chat_id = 20, apple_chat_guid = NULL WHERE id = 1');
    await db.database.customStatement(
      "INSERT INTO chats (id, guid, thread_key, date_deleted_us) VALUES (30, 'deletedCopy', 't', 1)",
    );
    await seedMessage(db, 2, {});
    await db.database.customStatement('UPDATE messages SET chat_id = 30, apple_chat_guid = NULL WHERE id = 2');
    final rows = await HistoryRecoveryPreview(db).inventory('shown');
    expect(rows.length, 2);
    expect(rows.every((r) => r['classification'] == 'unknownOriginSkipped'), isTrue);
  });
  test('sender exclusion and missing identity cannot be proposed as visible recovery', () async {
    final db = Db.memory();
    addTearDown(db.close);
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown')");
    await db.database.customStatement(
      "INSERT INTO handles (id, address, service, unique_address_and_service) VALUES (1, 'fixture', 'iMessage', 'fixture-iMessage')",
    );
    await db.database.customStatement('INSERT INTO chat_handles (chat_id, handle_id) VALUES (10, 1)');
    await seedMessage(db, 1, {'apple_chat_guid': 'shown', 'is_from_me': 0, 'handle_id': 999, 'original_rowid': 123});
    await seedMessage(db, 2, {'apple_chat_guid': 'shown', 'guid': null});
    final rows = await HistoryRecoveryPreview(db).inventory('shown');
    expect(rows[0]['classification'], 'timelineExcludedSkipped');
    expect(rows[1]['classification'], 'missingIdentitySkipped');
  });

  test('deletion survivor is ambiguous; live-origin and current topology are required', () async {
    final db = Db.memory();
    addTearDown(db.close);
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (10, 'shown'), (20, 'other')");
    await seedMessage(db, 1, {'chat_id': 10, 'apple_chat_guid': 'shown'});
    await db.database.customStatement('DELETE FROM chats WHERE id = 10');
    expect((await db.select('SELECT chat_id FROM messages WHERE id = 1')).single['chat_id'], isNull);
    // Stable recreation intentionally bypasses regroup; baseline regroup can resurrect separately.
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (11, 'shown')");
    final preview = HistoryRecoveryPreview(db);
    expect((await preview.inventory('shown')).single['classification'], 'ambiguousUnlinked');
    expect((await db.select('SELECT chat_id FROM messages WHERE id = 1')).single['chat_id'], isNull);
    await db.database.customStatement("UPDATE chats SET date_deleted_us = 1 WHERE id = 11");
    await expectLater(preview.inventory('shown'), throwsStateError);
    // A linked row with an exact origin in another conversation is not a restore-to-selected candidate.
    await seedMessage(db, 2, {'chat_id': 20, 'apple_chat_guid': 'other'});
    // Characterize a stored wrong-filing row without running the filing trigger.
    await db.database.customStatement('DROP TRIGGER messages_file_update');
    await db.database.customStatement("INSERT INTO chats (id, guid) VALUES (30, 'selected')");
    await db.database.customStatement('UPDATE messages SET chat_id = 30 WHERE id = 2');
    expect((await preview.inventory('selected')).single['classification'], 'otherConversationSkipped');
  });

  test('unresolved provenance is never assigned; excluded timeline rows are not selectable', () async {
    final db = Db.memory();
    addTearDown(db.close);
    await db.database.customStatement(
      "INSERT INTO chats (id, guid, thread_key) VALUES (10, 'shown', 't'), (20, 'copy', 't')",
    );
    await seedMessage(db, 1, {'apple_chat_guid': 'copy', 'associated_message_guid': 'parent'});
    await seedMessage(db, 2, {'apple_chat_guid': 'copy', 'date_created_us': null});
    await seedMessage(db, 3, {'apple_chat_guid': 'missing'});
    await seedMessage(db, 4, {});
    await seedMessage(db, 5, {'apple_chat_guid': 'copy', 'item_type': 3, 'group_action_type': 3});
    final scan = await HistoryRecoveryPreview(db).scan('shown');
    final rows = scan.rows;
    expect(scan.unassignedUnlinkedCount, 2);
    expect(rows.length, 3);
    expect(rows.every((r) => r['classification'] == 'timelineExcludedSkipped'), isTrue);
    // Missing/deleted selected conversation cannot silently become an empty successful scan.
    await expectLater(HistoryRecoveryPreview(db).inventory('missing'), throwsStateError);
  });

  test('complete exact-origin inventory is read-only and preserves unknown evidence', () async {
    final db = Db.memory();
    addTearDown(db.close);
    // Raw SQL models stable existing topology, not a network recreation sequence.
    await db.database.customStatement(
      "INSERT INTO chats (id, guid, thread_key) VALUES (10, 'shown', 't'), (20, 'copy', 't'), (30, 'other', 'u')",
    );
    for (var i = 1; i <= 31; i++) {
      await db.database.customStatement(
        "INSERT INTO messages (has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly, did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, id, guid, apple_chat_guid, date_created_us, sort_at_us) VALUES (0,0,0,0,0,0,0,0,0,?, ?, 'copy', 100, 100)",
        [i, 'message-$i'],
      );
    }
    await db.database.customStatement(
      "INSERT INTO messages (has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly, did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, id, guid, apple_chat_guid, date_deleted_us, sort_at_us) VALUES (0,0,0,0,0,0,0,0,0,40, 'deleted', 'copy', 1, 100)",
    );
    await db.database.customStatement(
      "INSERT INTO messages (has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly, did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, id, guid, sort_at_us) VALUES (0,0,0,0,0,0,0,0,0,41, 'unknown', 100)",
    );
    await db.database.customStatement(
      "INSERT INTO messages (has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly, did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, id, guid, apple_chat_guid, sort_at_us) VALUES (0,0,0,0,0,0,0,0,0,42, 'unrelated', 'other', 100)",
    );
    final before = await db.select('SELECT * FROM messages ORDER BY id');
    late List<Map<String, Object?>> rows;
    final statements = await db.recordStatements(() async {
      rows = await HistoryRecoveryPreview(db).inventory('shown');
    });
    expect(rows.length, 32, reason: 'complete selected-conversation inventory, not newest 25');
    expect(rows.where((r) => r['classification'] == 'ambiguousUnlinked').length, 31);
    expect(rows.last['classification'], 'deletedSkipped');
    expect(rows.first['destination_id'], 10);
    expect(rows.first['apple_chat_guid'], 'copy');
    expect(rows.first['original_rowid'], isNull);
    expect(rows.first['is_sent'], isNull);
    expect(statements.every((s) => RegExp(r'^(SELECT|WITH)\b').hasMatch(s.$1.trimLeft())), isTrue);
    expect(await db.select('SELECT * FROM messages ORDER BY id'), before);
  });
}
