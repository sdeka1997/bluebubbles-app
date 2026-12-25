import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Notifications extends NotificationsService {
  Future<void> clearNotificationsForChat(Chat chat) async {}
}

class _FailingMessages extends MessagesService {
  _FailingMessages(super.tag);

  @override
  Future<void> addNewMessage(Message message) async => throw StateError('UI publication failed');
}

void main() {
  storeTests((fixture) {
    late Directory files;
    late OutgoingMessageHandler handler;

    setUp(() {
      isIsolateOverride = true;
      files = Directory.systemTemp.createTempSync('multipart-prep-');
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      GetIt.I.registerSingleton<NotificationsService>(_Notifications());
      handler = OutgoingMessageHandler();
    });

    tearDown(() async {
      handler.dispose();
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<SettingsService>();
      await GetIt.I.unregister<FilesystemService>();
      isIsolateOverride = false;
      files.deleteSync(recursive: true);
    });

    Attachment part(String guid, String name, List<int>? bytes) => Attachment(
          guid: guid,
          isOutgoing: true,
          mimeType: 'application/octet-stream',
          transferName: name,
          totalBytes: bytes?.length,
          bytes: bytes == null ? null : Uint8List.fromList(bytes),
        );

    test('multipart prep publishes one message with every staged attachment in order', () async {
      final chat = await fixture().chat('iMessage;-;multipart-prep');
      final message = Message(
        guid: 'temp-multipart-prep',
        text: '',
        dateCreated: ms(t0),
        isFromMe: true,
        isSent: false,
        hasAttachments: true,
      );
      final attachments = [
        part('temp-multipart-prep-part-0', 'one.bin', [1]),
        part('temp-multipart-prep-part-1', 'two.bin', [2]),
      ];

      final saved = await handler.prepMultipartAttachments(chat, message, attachments);

      expect(saved.guid, message.guid);
      expect(saved.dbAttachments.map((attachment) => attachment.guid), [
        'temp-multipart-prep-part-0',
        'temp-multipart-prep-part-1',
      ]);
      expect(saved.dbAttachments.map((attachment) => File(attachment.path).readAsBytesSync().single), [1, 2]);
      expect(await fixture().store.messageByGuid(message.guid!), isNotNull);
    });

    test('bytes-only sources survive a pre-persistence failure for preparation retry', () async {
      final chat = await fixture().chat('iMessage;-;multipart-bytes-retry');
      final message = Message(
        guid: 'temp-multipart-bytes-retry',
        text: '',
        dateCreated: ms(t0),
        isFromMe: true,
        isSent: false,
        hasAttachments: true,
      );
      final attachments = [
        part('temp-multipart-bytes-retry-part-0', 'one.bin', [1]),
        part('temp-multipart-bytes-retry-part-1', 'two.bin', [2]),
      ];
      handler.debugBeforePublishAttachments = () async => throw StateError('persistence unavailable');

      await expectLater(handler.prepMultipartAttachments(chat, message, attachments), throwsStateError);

      expect(attachments.map((attachment) => attachment.bytes!.single), [1, 2]);
      expect(attachments.map((attachment) => File(attachment.path).existsSync()), everyElement(isFalse));
      expect(await fixture().store.messageByGuid(message.guid!), isNull);
      expect(handler.attachmentProgress.where((entry) => attachments.any((a) => a.guid == entry.guid)), isEmpty);
    });

    test('a UI failure after persistence keeps the row and staged files but clears progress', () async {
      final chat = await fixture().chat('iMessage;-;multipart-persisted-ui-failure');
      final message = Message(
        guid: 'temp-multipart-persisted-ui-failure',
        text: '',
        dateCreated: ms(t0),
        isFromMe: true,
        isSent: false,
        hasAttachments: true,
      );
      final attachments = [
        part('temp-multipart-persisted-ui-failure-part-0', 'one.bin', [1]),
        part('temp-multipart-persisted-ui-failure-part-1', 'two.bin', [2]),
      ];
      Get.put<MessagesService>(_FailingMessages(chat.guid), tag: chat.guid);
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));

      await expectLater(handler.prepMultipartAttachments(chat, message, attachments), throwsStateError);

      expect(await fixture().store.messageByGuid(message.guid!), isNotNull);
      expect(attachments.map((attachment) => File(attachment.path).existsSync()), everyElement(isTrue));
      expect(handler.attachmentProgress.where((entry) => attachments.any((a) => a.guid == entry.guid)), isEmpty);
    });

    test('multipart prep validates every source before writing or publishing any part', () async {
      final chat = await fixture().chat('iMessage;-;multipart-prep-failure');
      final message = Message(
        guid: 'temp-multipart-prep-failure',
        text: '',
        dateCreated: ms(t0),
        isFromMe: true,
        isSent: false,
        hasAttachments: true,
      );
      final first = part('temp-multipart-prep-failure-part-0', 'one.bin', [1]);
      final missing = part('temp-multipart-prep-failure-part-1', 'missing.bin', null);

      await expectLater(
        handler.prepMultipartAttachments(chat, message, [first, missing]),
        throwsA(isA<Exception>()),
      );

      expect(await fixture().store.messageByGuid(message.guid!), isNull);
      expect(File(first.path).existsSync(), isFalse);
      expect(File(missing.path).existsSync(), isFalse);
    });
  });
}
