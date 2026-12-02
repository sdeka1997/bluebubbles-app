import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:bluebubbles/models/attachment_upload_progress.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Notifications extends NotificationsService {
  final failed = <String>[];
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async => failed.add(chat.guid);
}

class _BackgroundLifecycle extends LifecycleService {
  @override
  bool get isAlive => false;
}

// Keep the real message interface and SQLite replacement; only bypass IPC.
class _LocalIsolate extends GlobalIsolate {
  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    expect(type, IsolateRequestType.replaceMessage);
    return await MessagingStore.current.replaceMessage(
          input['oldGuid'] as String?,
          Message.fromMap(input['newMessageData']),
        )
        as T;
  }
}

class _AttachmentMessages extends MessagesService {
  _AttachmentMessages(super.tag);
  final transferErrors = <String>[];
  @override
  void notifyAttachmentTransferError(String messageGuid, String attachmentGuid) {
    transferErrors.add(attachmentGuid);
  }

  @override
  void updateMessage(Message message, {String? oldGuid}) {}
}

void main() {
  storeTests((fixture) {
    late _Notifications notifications;
    late OutgoingMessageHandler handler;
    late Chat chat;
    setUp(() async {
      notifications = _Notifications();
      GetIt.I.registerSingleton<NotificationsService>(notifications);
      GetIt.I.registerSingleton<LifecycleService>(_BackgroundLifecycle());
      GetIt.I.registerSingleton<GlobalIsolate>(_LocalIsolate());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      handler = OutgoingMessageHandler();
      chat = await fixture().chat('iMessage;-;test@example.com');
    });
    tearDown(() async {
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<LifecycleService>();
      await GetIt.I.unregister<GlobalIsolate>();
      await GetIt.I.unregister<ChatsService>();
    });

    test('confirmed attachment clears progress without a transfer error', () async {
      final pending = await fixture().message('temp-attachment', chat, t0);
      final attachment = Attachment(guid: pending.guid);
      final messages = Get.put<MessagesService>(_AttachmentMessages(chat.guid), tag: chat.guid) as _AttachmentMessages;
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
      handler.attachmentProgress.add(AttachmentUploadProgress(pending.guid!, 0.5.obs));
      await fixture().store.replaceMessage(
        pending.guid,
        Message(guid: 'real-attachment', isFromMe: true, dateDelivered: ms(t0 + 1)),
      );
      final result = await handler.debugFinalizeAttachmentFailure(
        chat,
        pending,
        pending.guid!,
        attachment,
        Exception('late attachment failure'),
      );
      expect(result.guid, 'real-attachment');
      expect(notifications.failed, isEmpty);
      expect(handler.attachmentProgress, isEmpty);
      expect(messages.transferErrors, isEmpty);
    });

    test('unconfirmed attachment marks transfer error and clears progress', () async {
      final pending = await fixture().message('temp-attachment-failed', chat, t0);
      final attachment = Attachment(guid: pending.guid);
      final messages = Get.put<MessagesService>(_AttachmentMessages(chat.guid), tag: chat.guid) as _AttachmentMessages;
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
      handler.attachmentProgress.add(AttachmentUploadProgress(pending.guid!, 0.5.obs));
      final result = await handler.debugFinalizeAttachmentFailure(
        chat,
        pending,
        pending.guid!,
        attachment,
        Exception('attachment failure'),
      );
      expect(result.error, isNot(0));
      expect(notifications.failed, [chat.guid]);
      expect(handler.attachmentProgress, isEmpty);
      expect(messages.transferErrors, [attachment.guid]);
    });

    test('read-only confirmation suppresses a late attachment failure', () async {
      final pending = await fixture().message('temp-read', chat, t0);
      final messages = Get.put<MessagesService>(_AttachmentMessages(chat.guid), tag: chat.guid) as _AttachmentMessages;
      addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
      handler.attachmentProgress.add(AttachmentUploadProgress(pending.guid!, 0.5.obs));
      await fixture().store.replaceMessage(
        pending.guid,
        Message(guid: 'real-read', isFromMe: true, dateRead: ms(t0 + 1)),
      );
      final result = await handler.debugFinalizeAttachmentFailure(
        chat,
        pending,
        pending.guid!,
        Attachment(guid: pending.guid),
        Exception('late failure'),
      );
      expect(result.guid, 'real-read');
      expect(result.dateDelivered, isNull);
      expect(notifications.failed, isEmpty);
      expect(handler.attachmentProgress, isEmpty);
      expect(messages.transferErrors, isEmpty);
    });

    for (final incoming in [false, true]) {
      test('replacement without outgoing delivery evidence (incoming=$incoming) still fails', () async {
        final pending = await fixture().message('temp-no-evidence', chat, t0);
        await fixture().store.replaceMessage(
          pending.guid,
          Message(guid: 'real-no-evidence', isFromMe: !incoming, dateDelivered: incoming ? ms(t0 + 1) : null),
        );
        // replaceMessage preserves the outgoing flag of the temp row. Seed the
        // negative persisted-state case explicitly rather than testing that merge.
        if (incoming) {
          await fixture().db.write((tx) => tx.execute('UPDATE messages SET is_from_me = 0 WHERE id = ?', [pending.id]));
        }
        expect((await fixture().store.messageById(pending.id!))!.isFromMe, !incoming);
        await handler.debugFinalizeOutgoingFailure(chat, pending, pending.guid!, Exception('failure'));
        expect(notifications.failed, [chat.guid]);
      });
    }

    test('missing local row does not suppress failure', () async {
      final pending = Message(id: 999999, guid: 'temp-missing', isFromMe: true);
      await handler.debugFinalizeOutgoingFailure(chat, pending, pending.guid!, Exception('failure'));
      expect(notifications.failed, [chat.guid]);
    });

    test('late HTTP failure after delivered GUID replacement does not notify failure', () async {
      final pending = await fixture().message('temp-confirmed', chat, t0);
      final delivered = Message(
        guid: 'real-confirmed',
        text: pending.text,
        dateCreated: pending.dateCreated,
        isFromMe: true,
        dateDelivered: ms(t0 + 1),
      );
      await fixture().store.replaceMessage(pending.guid, delivered);
      final result = await handler.debugFinalizeOutgoingFailure(
        chat,
        pending,
        'temp-confirmed',
        Exception('late transport failure'),
      );
      expect(notifications.failed, isEmpty);
      expect(result.guid, 'real-confirmed');
      expect(result.error, 0);
      expect((await fixture().store.messageByGuid('real-confirmed'))!.dateDelivered, isNotNull);
    });

    test('another delivered message does not hide this pending send failure', () async {
      await fixture().message('real-other', chat, t0, deliveredMs: t0 + 1);
      final pending = await fixture().message('temp-other', chat, t0 + 2);
      final result = await handler.debugFinalizeOutgoingFailure(
        chat,
        pending,
        'temp-other',
        Exception('transport failure'),
      );
      expect(notifications.failed, [chat.guid]);
      expect(result.error, isNot(0));
    });

    test('a server error on a replaced row is not treated as delivery success', () async {
      final pending = await fixture().message('temp-server-error', chat, t0);
      await fixture().store.replaceMessage(
        pending.guid,
        Message(guid: 'real-error', isFromMe: true, dateDelivered: ms(t0 + 1), error: 1001),
      );
      await handler.debugFinalizeOutgoingFailure(chat, pending, 'temp-server-error', Exception('transport failure'));
      expect(notifications.failed, [chat.guid]);
      expect((await fixture().store.messageByGuid('real-error'))!.error, 1001);
    });

    test('unconfirmed pending send still persists and notifies a genuine failure', () async {
      final pending = await fixture().message('temp-failed', chat, t0);
      final result = await handler.debugFinalizeOutgoingFailure(
        chat,
        pending,
        'temp-failed',
        Exception('transport failure'),
      );
      expect(notifications.failed, [chat.guid]);
      expect(result.error, isNot(0));
      expect((await fixture().store.messageById(pending.id!))!.error, isNot(0));
    });
  });
}
