import 'dart:convert';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/utils/target_message_diagnostic.dart';
import 'package:flutter_test/flutter_test.dart';
import 'sqlite_seed.dart';

const target = '3F075DCC-6B43-4201-88F2-A1C784F684B6';
const chat = 'iMessage;+;chat769731974584590619';
void main() {
  late Db db;
  setUp(() async {
    db = Db.memory();
    await (Seed()
          ..chat(1)
          ..message(1, 1, baseMs, guid: target)
          ..message(2, 1, baseMs + 1, guid: 'unrelated-secret'))
        .into(db);
    await db.write((tx) async {
      await tx.execute('UPDATE chats SET guid = ? WHERE id = 1', [chat]);
      await tx.execute('UPDATE messages SET text = ?, payload_data_json = ?, apple_chat_guid = ? WHERE id = 1', [
        'PRIVATE URL PASSWORD',
        '{"private":"secret"}',
        chat,
      ]);
    });
  });
  tearDown(() => db.close());
  test('send/edit flags remain numeric and collection executes SELECT only', () async {
    await db.write((tx) => tx.execute('UPDATE messages SET is_sent=0, date_edited_us=42 WHERE id=1'));
    late Map<String, Object?> result;
    final statements = await db.recordStatements(() async {
      result = await TargetMessageDiagnostic.capture(db, target, chat);
    });
    final row = result['row'] as Map;
    expect(row['is_sent'], 0);
    expect(row['date_edited_us'], 42);
    expect(statements, isNotEmpty);
    expect(statements.every((s) => s.$1.trimLeft().startsWith('SELECT ')), isTrue);
    void check(Object? value) {
      if (value is Map) {
        for (final v in value.values) {
          check(v);
        }
      } else if (value is List) {
        for (final v in value) {
          check(v);
        }
      } else {
        expect(value == null || value is num, isTrue);
      }
    }

    check(result);
  });
  test('exact membership uses GUID search for absent and old rows in a large chat', () async {
    final seed = Seed();
    for (var i = 3; i <= 20002; i++) {
      seed.message(i, 1, baseMs + i);
    }
    await seed.into(db);
    for (final analyzed in [false, true]) {
      if (analyzed) await db.write((tx) => tx.execute('ANALYZE'));
      for (final guid in [target, 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA']) {
        final statements = await db.recordStatements(() async {
          expect(await MessageRepo(db).containsTimelineGuid(1, guid), guid == target);
        });
        expect(statements, hasLength(1));
        final statement = statements.single;
        final plan = await db.select('EXPLAIN QUERY PLAN ${statement.$1}', statement.$2);
        final detail = plan.map((r) => r['detail']).join('\n');
        // Retain the actual planner evidence in the regression log.
        // ignore: avoid_print
        print('analyzed=$analyzed present=${guid == target}: $detail');
        expect(detail, contains('guid=?'));
        expect(detail, isNot(contains('messages_timeline')));
        expect(detail, isNot(contains('SCAN m')));
      }
    }
  });
  test('diagnostic timeline membership uses real predicate without hydration', () async {
    final repo = MessageRepo(db);
    expect(await repo.containsTimelineGuid(1, target), isTrue);
    expect(await repo.containsTimelineGuid(2, target), isFalse);
    await db.write((tx) => tx.execute('UPDATE messages SET date_deleted_us = 1 WHERE id = 1'));
    expect(await repo.containsTimelineGuid(1, target), isFalse);
    expect((await TargetMessageDiagnostic.capture(db, target, chat))['row_present'], 1);
  });
  test('bounded attachment structure and absent target are explicit', () async {
    await db.write((tx) async {
      for (var i = 0; i < 40; i++) {
        await tx.execute(
          'INSERT INTO attachments(id,guid,message_id,total_bytes,has_live_photo,is_downloaded) VALUES(?,?,?,?,0,0)',
          [i + 1, 'private-attachment-$i', 1, 7926],
        );
      }
    });
    final result = await TargetMessageDiagnostic.capture(db, target, chat);
    expect(result['attachment_count'], 40);
    expect((result['attachments'] as List).length, 16);
    expect(result['attachments_truncated'], 1);
    expect(jsonEncode(result), isNot(contains('private-attachment')));
    final absent = await TargetMessageDiagnostic.capture(db, 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA', chat);
    expect(absent['row_present'], 0);
    expect(absent['attachment_count'], 0);
  });
  test('exact persisted snapshot is numeric content-free and does not change SQLite', () async {
    final before = await db.select('SELECT * FROM messages ORDER BY id');
    final result = await TargetMessageDiagnostic.capture(db, target, chat);
    expect(result['row_present'], 1);
    final row = result['row'] as Map;
    expect(row['id'], 1);
    expect(row['apple_chat_matches'], 1);
    expect(row['payload_present'], 1);
    expect(row['text_length'], 20);
    expect(jsonEncode(result), isNot(contains('PRIVATE')));
    expect(jsonEncode(result), isNot(contains('secret')));
    expect(jsonEncode(result), isNot(contains(target)));
    expect(await db.select('SELECT * FROM messages ORDER BY id'), before);
  });
}
