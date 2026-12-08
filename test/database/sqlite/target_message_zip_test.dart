import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'sqlite_seed.dart';

void main() {
  test('actual share-log ZIP includes configured exact-target snapshot', () async {
    final directory = await Directory.systemTemp.createTemp('target-export-');
    final fs = FilesystemService()..appDocDir = directory;
    final logger = BaseLogger();
    final db = Db.memory();
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    try {
      await Directory(fs.logsPath).create();
      await expectLater(
        logger.compressLogs(targetMessageConfig: '[{"guid":"3F075DCC-6B43-4201-88F2-A1C784F684B6","chat":"private-chat"}]'),
        throwsA(isA<Exception>().having((e) => e.toString(), 'reason', contains('No log files found'))),
      );
      await File('${fs.logsPath}/test.log').writeAsString('general logs are NOT content-free');
      const guid = '3F075DCC-6B43-4201-88F2-A1C784F684B6';
      await (Seed()
            ..chat(1, guid: 'private-chat')
            ..message(1, 1, baseMs, guid: guid, text: 'PRIVATE PASSWORD'))
          .into(db);
      final before = await db.select('SELECT * FROM messages');
      final path = await logger.compressLogs(
        targetMessageConfig: jsonEncode([
          {'guid': guid, 'chat': 'private-chat'},
        ]),
      );
      final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final entry = archive.findFile('target-message-v1.json');
      expect(entry, isNotNull);
      final text = utf8.decode(entry!.content as List<int>);
      expect((jsonDecode(text) as List).single['row_present'], 1);
      expect(text, isNot(contains('PRIVATE')));
      expect(text.length, lessThan(16000));
      expect(await db.select('SELECT * FROM messages'), before);
      final ordinary = ZipDecoder().decodeBytes(await File(await logger.compressLogs()).readAsBytes());
      expect(ordinary.findFile('target-message-v1.json'), isNull);
    } finally {
      MessagingStore.use(null);
      await db.close();
      await GetIt.I.reset();
      await directory.delete(recursive: true);
    }
  });
}
