import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:bluebubbles/utils/target_message_export.dart';
import 'package:bluebubbles/utils/target_message_runtime.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:get/get.dart';
import 'sqlite_seed.dart';
void main() {
 test('real compile-time string reaches default compressLogs and numeric two-target ZIP', () async {
  final targets = jsonDecode(TargetMessageExport.configured) as List;
  expect(targets.length, 2);
  expect(targets[0]['guid'], '3F075DCC-6B43-4201-88F2-A1C784F684B6');
  expect(targets[0]['chat'], 'iMessage;+;chat769731974584590619');
  expect(targets[1]['guid'], '3E38B910-509D-4611-A901-5E1B37E74F69');
  expect(targets[1]['chat'], 'iMessage;+;chat31458844827810862');
  final dir = await Directory.systemTemp.createTemp('config-probe-');
  final fs = FilesystemService()..appDocDir = dir;
  final logger = BaseLogger();
  final db = Db.memory();
  MessagingStore.use(MessagingStore(db));
  GetIt.I.registerSingleton<FilesystemService>(fs);
  GetIt.I.registerSingleton<BaseLogger>(logger);
  try {
   await Directory(fs.logsPath).create();
   await File('${fs.logsPath}/verification.log').writeAsString('fixture');
   final seed = Seed();
   for (var i=0; i<2; i++) {seed.chat(i+1, guid: targets[i]['chat']); seed.message(i+1, i+1, baseMs, guid: targets[i]['guid']);}
   await seed.into(db);
   final zip = ZipDecoder().decodeBytes(await File(await logger.compressLogs()).readAsBytes());
   final text = utf8.decode(zip.findFile('target-message-v1.json')!.content as List<int>);
   final result = jsonDecode(text) as List;
   expect(result.length, 2);
   for (var i=0; i<2; i++) {expect(result[i]['target_slot'], i); expect(result[i]['row_present'], 1); expect(result[i]['timeline_eligible'], 1); expect(text.contains(targets[i]['guid']), false); expect(text.contains(targets[i]['chat']), false);}
   void numeric(dynamic v) {if(v is Map) {v.values.forEach(numeric);} else if(v is List) {v.forEach(numeric);} else {expect(v == null || v is num, true);}}
   numeric(result);
  } finally {MessagingStore.use(null); await db.close(); await GetIt.I.reset(); await dir.delete(recursive:true);}
 });
 test('normal MessagesView force-close boundary destroys exact-target runtime ownership', () {
  Get.testMode = true;
  final service = registerMessagesSvc(MessagesService('fixture-chat')..chat=Chat(id:1,guid:'fixture-chat'));
  final message=Message(guid:'fixture-target',isFromMe:true);
  service.struct.addMessages([message]); service.messagesRef=[message];
  expect(targetMessageRuntime('fixture-target',maybeFindMessagesSvc('fixture-chat'))['view_contains'],1);
  service.close(force:true);
  expect(maybeFindMessagesSvc('fixture-chat'),null);
  expect(service.struct.messages,isEmpty);
  expect(targetMessageRuntime('fixture-target',maybeFindMessagesSvc('fixture-chat')),{'service_present':0});
  Get.reset();
 });
}
