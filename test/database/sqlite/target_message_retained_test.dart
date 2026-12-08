import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:bluebubbles/utils/target_message_capture.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:get/get.dart';
import 'sqlite_seed.dart';

void main() {
  testWidgets('real diagnostic menu captures before force-close and ZIP retains numeric evidence', (tester) async {
    Get.testMode = true;
    const guid = '3F075DCC-6B43-4201-88F2-A1C784F684B6';
    const chat = 'private-chat';
    const activeChat = 'merged-canonical';
    final config = jsonEncode([
      {'guid': guid, 'chat': chat},
    ]);
    final dir = Directory.systemTemp.createTempSync('retained-');
    final fs = FilesystemService()..appDocDir = dir;
    final logger = BaseLogger();
    final db = Db.memory();
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<FilesystemService>(fs);
    GetIt.I.registerSingleton<BaseLogger>(logger);
    final service = registerMessagesSvc(MessagesService(activeChat)..chat = Chat(id: 1, guid: activeChat));
    final message = Message(guid: guid, text: 'PRIVATE BODY', isFromMe: true);
    service.struct.addMessages([message]);
    service.messagesRef = [message];
    try {
      await tester.runAsync(() async {
        await Directory(fs.logsPath).create();
        await File('${fs.logsPath}/fixture.log').writeAsString('general log not privacy safe');
        await (Seed()
              ..chat(1, guid: chat)
              ..message(1, 1, baseMs, guid: guid, text: 'PRIVATE BODY'))
            .into(db);
      });
      expect(TargetMessageCapture.menuItems(chat), isEmpty);
      expect(TargetMessageCapture.menuItems('merged-canonical', config: config), isNotEmpty);
      final feedback = <int>[];
      final before = await tester.runAsync(() => db.select('SELECT * FROM messages'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TargetMessageCaptureButton(chat: activeChat, config: config, feedback: feedback.add),
          ),
        ),
      );
      await tester.tap(find.byType(PopupMenuButton<int>));
      await tester.pumpAndSettle();
      expect(find.text('Capture message diagnostics'), findsOneWidget);
      await tester.tap(find.text('Capture message diagnostics'));
      // The callback must copy runtime synchronously, before any SQLite await.
      service.close(force: true);
      expect(maybeFindMessagesSvc(activeChat), isNull);
      expect(service.struct.messages, isEmpty);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        // Wait for bounded diagnostic completion without depending on widget state.
        for (var i = 0; i < 100 && (TargetMessageCapture.export(config)['captures'] as List? ?? []).isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final archive = ZipDecoder().decodeBytes(
          await File(await logger.compressLogs(targetMessageConfig: config)).readAsBytes(),
        );
        final entry = archive.findFile('target-message-retained-v2.json');
        expect(entry, isNotNull);
        final text = utf8.decode(entry!.content as List<int>);
        final data = jsonDecode(text) as Map;
        final saved = (data['captures'] as List).single as Map;
        expect(saved['runtime']['view_contains'], 1);
        expect(saved['runtime']['struct_contains'], 1);
        expect(saved['phase'], 1);
        expect(saved['active_chat_matches'], 0);
        expect(data['pending'], 0);
        expect(data['pending_captures'], isEmpty);
        expect(feedback, [0]);
        expect(data['exported_at_us'], greaterThanOrEqualTo(saved['runtime_at_us']));
        final current =
            jsonDecode(utf8.decode(archive.findFile('target-message-v1.json')!.content as List<int>)) as List;
        expect(current.single['runtime']['service_present'], 0);
        expect(text, isNot(contains(guid)));
        expect(text, isNot(contains(chat)));
        expect(text, isNot(contains('PRIVATE')));
        void numeric(dynamic v) {
          if (v is Map) {
            v.values.forEach(numeric);
          } else if (v is List) {
            v.forEach(numeric);
          } else {
            expect(v == null || v is num, true);
          }
        }

        numeric(data);
        expect(await db.select('SELECT * FROM messages'), before);
        logger.clearLogs();
        expect(TargetMessageCapture.export(config)['captures'], isEmpty);
      });
    } finally {
      TargetMessageCapture.clear();
      MessagingStore.use(null);
      Get.reset();
      await tester.runAsync(() async {
        await db.close();
        await GetIt.I.reset();
        await dir.delete(recursive: true);
      });
    }
  });
  test('retention is two slots, read-only, epoch clear rejects pending completion', () async {
    const chat = 'private-chat';
    final config = jsonEncode([
      {'guid': '3F075DCC-6B43-4201-88F2-A1C784F684B6', 'chat': chat},
      {'guid': 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA', 'chat': chat},
    ]);
    final db = Db.memory();
    MessagingStore.use(MessagingStore(db));
    try {
      await (Seed()..chat(1, guid: chat)).into(db);
      final statements = await db.recordStatements(() async {
        for (var i = 0; i < 5; i++) {
          await TargetMessageCapture.capture(chat, config: config);
        }
      });
      expect(statements, isNotEmpty);
      expect(statements.every((s) => RegExp(r'^\s*(SELECT|BEGIN|COMMIT)', caseSensitive: false).hasMatch(s.$1)), true);
      final saved = TargetMessageCapture.export(config)['captures'] as List;
      expect(saved, hasLength(2));
      expect(saved.first['runtime']['service_present'], 0);
      expect(saved.first['row_present'], 0);
      expect(TargetMessageCapture.menuItems(chat, config: '[{},{},{}]'), isEmpty);
      final feedback = <int>[];
      final pending = TargetMessageCapture.capture('merged-canonical', config: config, feedback: feedback.add);
      expect(TargetMessageCapture.busy.value, true);
      expect(TargetMessageCapture.menuItems(chat, config: config).single.enabled, false);
      await TargetMessageCapture.capture(chat, config: config, feedback: feedback.add);
      final inFlight = TargetMessageCapture.export(config);
      expect(inFlight['pending'], 1);
      expect(inFlight['pending_captures'], hasLength(2));
      expect((inFlight['pending_captures'] as List).first['active_chat_matches'], 0);
      TargetMessageCapture.clear();
      expect(TargetMessageCapture.export(config)['pending'], 0);
      await pending;
      expect(feedback, isEmpty);
      expect(TargetMessageCapture.busy.value, false);
      expect(TargetMessageCapture.export(config)['captures'], isEmpty);
    } finally {
      TargetMessageCapture.clear();
      MessagingStore.use(null);
      await db.close();
    }
  });
  testWidgets('Cupertino diagnostic control is absent by default', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: TargetMessageCaptureButton(chat: 'any'))));
    expect(find.byType(PopupMenuButton<int>), findsNothing);
  });

  test('failed DB capture retains numeric runtime and returns status 1', () async {
    final db = Db.memory();
    MessagingStore.use(MessagingStore(db));
    await db.select('SELECT 1');
    await db.close();
    final feedback = <int>[];
    final config = jsonEncode([{'guid': 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA', 'chat': 'copy'}]);
    try {
      await TargetMessageCapture.capture('canonical', config: config, feedback: feedback.add);
      expect(feedback, [1]);
      final exported = TargetMessageCapture.export(config);
      expect(exported['pending'], 0);
      expect((exported['captures'] as List).single['capture_error'], 1);
      expect(TargetMessageCapture.busy.value, false);
    } finally {
      TargetMessageCapture.clear();
      MessagingStore.use(null);
    }
  });

}
