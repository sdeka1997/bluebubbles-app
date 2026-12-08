import 'dart:convert';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/utils/target_message_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'sqlite_seed.dart';

void main() {
  test('two exact identities export without content, malformed or excessive configuration rejected', () async {
    final db = Db.memory();
    addTearDown(db.close);
    const guid = '3F075DCC-6B43-4201-88F2-A1C784F684B6';
    await (Seed()
          ..chat(1, guid: 'private-chat')
          ..message(1, 1, baseMs, guid: guid, text: 'PRIVATE'))
        .into(db);
    final config = jsonEncode([
      {'guid': guid, 'chat': 'private-chat'},
      {'guid': 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA', 'chat': 'private-chat'},
    ]);
    final result = await TargetMessageExport.capture(config, db);
    expect(result, hasLength(2));
    expect(result.first['row_present'], 1);
    expect(result.last['row_present'], 0);
    expect(result.first['timeline_eligible'], 1);
    expect(jsonEncode(result), isNot(contains('private-chat')));
    expect(jsonEncode(result), isNot(contains('PRIVATE')));
    expect(await TargetMessageExport.capture('', db), isEmpty);
    expect(await TargetMessageExport.capture('[{"guid":"bad","chat":"c"}]', db), [
      {'configuration_error': 1},
    ]);
    expect(await TargetMessageExport.capture('[{},{},{}]', db), [
      {'configuration_error': 1},
    ]);
  });
}
