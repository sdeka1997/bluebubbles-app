import 'dart:async';
import 'package:bluebubbles/helpers/types/constants.dart';

import 'package:dio/dio.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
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

    test('local acceptance failure after HTTP success is Unknown without a failure notice', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      addTearDown(() => GetIt.I.unregister<SettingsService>());
      final pending = await fixture().message('temp-local-acceptance', chat, t0);
      final finalized = Completer<Message>();
      await handler.debugSendWithRace(
        tempGuid: pending.guid!,
        chat: chat,
        httpCall: () async => {'data': {'guid': 'native-local-acceptance', 'isSent': true}},
        onSuccess: (_) async => throw StateError('Synthetic local persistence failure'),
        onError: (error, _) async {
          finalized.complete(await handler.debugFinalizeOutgoingFailure(chat, pending, pending.guid!, error));
        },
      );
      final result = await finalized.future;
      expect(result.isSendUnconfirmed, isTrue);
      expect((await fixture().store.messageByGuid(pending.guid!))!.isSendUnconfirmed, isTrue);
      expect(notifications.failed, isEmpty, reason: 'local acceptance failure is not terminal transport failure');
    });

    test('recovery generation change prevents reconciliation persistence and projection', () async {
      final pending = await fixture().message('temp-generation-changed', chat, t0);
      final transactionEntered = Completer<void>();
      final releaseTransaction = Completer<void>();
      final holding = fixture().db.writeSendOutcome((tx) async {
        transactionEntered.complete();
        await releaseTransaction.future;
      });
      await transactionEntered.future;

      var current = true;
      final reconciling = handler.reconcileLoadedSend(chat, pending, isCurrent: () => current);
      await Future<void>.delayed(Duration.zero);
      current = false;
      releaseTransaction.complete();
      await holding;

      final result = await reconciling;
      expect(result.sendStatus, MessageSendStatus.pending);
      expect((await fixture().store.messageById(pending.id!))!.sendStatus, MessageSendStatus.pending);
      expect(pending.sendStatus, MessageSendStatus.pending);
    });

    test('overlapping HTTP operations keep the same GUID active until both finalize', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      addTearDown(() => GetIt.I.unregister<SettingsService>());
      SettingsSvc.settings.apiTimeout.value = 1;
      final pending = await fixture().message('temp-overlap', chat, t0);
      final first = Completer<Map<String, dynamic>>();
      final second = Completer<Map<String, dynamic>>();
      final firstRace = handler.debugSendWithRace(
        tempGuid: pending.guid!,
        chat: chat,
        httpCall: () => first.future,
        onSuccess: (_) async {},
        onError: (_, _) async {},
      );
      final secondRace = handler.debugSendWithRace(
        tempGuid: pending.guid!,
        chat: chat,
        httpCall: () => second.future,
        onSuccess: (_) async {},
        onError: (_, _) async {},
      );
      await Future.wait([firstRace, secondRace]);

      first.complete({'data': {}});
      await Future<void>.delayed(Duration.zero);
      expect((await handler.reconcileLoadedSend(chat, pending)).sendStatus, MessageSendStatus.pending);

      second.complete({'data': {}});
      await Future<void>.delayed(Duration.zero);
      expect((await handler.reconcileLoadedSend(chat, pending)).sendStatus, MessageSendStatus.unknown);
    });

    test('stale attachment progress alone does not keep a temp send active', () async {
      final pending = await fixture().message('temp-stale-progress', chat, t0);
      handler.attachmentProgress.add(AttachmentUploadProgress(pending.guid!, 0.4.obs));

      final result = await handler.reconcileLoadedSend(chat, pending);

      expect(result.sendStatus, MessageSendStatus.unknown);
    });

    test('dispose does not expose an unresolved HTTP operation as abandoned', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      addTearDown(() => GetIt.I.unregister<SettingsService>());
      final pending = await fixture().message('temp-disposed-active', chat, t0);
      final http = Completer<Map<String, dynamic>>();
      final sending = handler.debugSendWithRace(
        tempGuid: pending.guid!,
        chat: chat,
        httpCall: () => http.future,
        onSuccess: (_) async {},
        onError: (_, _) async {},
      );
      handler.completeSendProgressIfExists(pending.guid!, Origin.incomingMessageHandler);
      await sending;

      handler.dispose();

      expect((await handler.reconcileLoadedSend(chat, pending)).sendStatus, MessageSendStatus.pending);
      http.complete({'data': {}});
      await Future<void>.delayed(Duration.zero);
    });

    test('loaded temp row with no active operation becomes unknown without a failure notification', () async {
      final pending = await fixture().message('temp-abandoned', chat, t0);

      final result = await handler.reconcileLoadedSend(chat, pending);

      expect(result.sendStatus, MessageSendStatus.unknown);
      expect((await fixture().store.messageById(pending.id!))!.sendStatus, MessageSendStatus.unknown);
      expect(notifications.failed, isEmpty);
    });

    test('socket progress completion does not abandon an HTTP operation still in flight', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      addTearDown(() => GetIt.I.unregister<SettingsService>());
      final pending = await fixture().message('temp-active', chat, t0);
      final http = Completer<Map<String, dynamic>>();
      final sending = handler.debugSendWithRace(
        tempGuid: pending.guid!,
        chat: chat,
        httpCall: () => http.future,
        onSuccess: (_) async {},
        onError: (_, _) async {},
      );

      handler.completeSendProgressIfExists(pending.guid!, Origin.incomingMessageHandler);
      await sending;
      final result = await handler.reconcileLoadedSend(chat, pending);

      expect(result.sendStatus, MessageSendStatus.pending);
      expect((await fixture().store.messageById(pending.id!))!.sendStatus, MessageSendStatus.pending);
      http.complete({'data': {}});
      await Future<void>.delayed(Duration.zero);
    });

    test('socket-confirmed sent without receipts ignores late HTTP transport failure in background', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      addTearDown(() => GetIt.I.unregister<SettingsService>());
      final pending = await fixture().message('temp-socket-sent', chat, t0);
      final tempGuid = pending.guid!;
      final http = Completer<Map<String, dynamic>>();
      final finalized = Completer<Message>();
      final sending = handler.debugSendWithRace(
        tempGuid: tempGuid,
        chat: chat,
        httpCall: () => http.future,
        onSuccess: (_) async => fail('HTTP must fail'),
        onError: (error, _) async {
          finalized.complete(await handler.debugFinalizeOutgoingFailure(chat, pending, tempGuid, error));
        },
      );
      await fixture().store.replaceMessage(tempGuid, Message(guid: 'real-socket-sent', isFromMe: true, isSent: true));
      handler.completeSendProgressIfExists(tempGuid, Origin.incomingMessageHandler);
      await sending;
      http.completeError(
        DioException(
          requestOptions: RequestOptions(path: '/message/text'),
          type: DioExceptionType.receiveTimeout,
        ),
      );
      final result = await finalized.future;
      expect(notifications.failed, isEmpty);
      expect(result.guid, 'real-socket-sent');
      expect(result.error, 0);
      expect(pending.error, 0, reason: 'classification must not mutate the original message');
      final stored = (await fixture().store.messageById(pending.id!))!;
      expect(stored.isSent, isTrue);
      expect(stored.error, 0);
      expect(stored.dateDelivered, isNull);
      expect(stored.dateRead, isNull);
    });

    for (final type in DioExceptionType.values) {
      test('sent-only confirmation classifies Dio $type and persists definitive rejection', () async {
        final pending = await fixture().message('temp-classify', chat, t0);
        await fixture().store.replaceMessage(
          pending.guid,
          Message(guid: 'real-classify', isFromMe: true, isSent: true),
        );
        final request = RequestOptions(path: '/message/text');
        final error = DioException(
          requestOptions: request,
          type: type,
          response: type == DioExceptionType.badResponse
              ? Response(requestOptions: request, statusCode: 400, data: {'error': 'rejected'})
              : null,
        );
        final result = await handler.debugFinalizeOutgoingFailure(chat, pending, pending.guid!, error);
        final transport = [
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
          DioExceptionType.connectionError,
        ].contains(type);
        expect(notifications.failed, transport ? isEmpty : [chat.guid]);
        if (transport) {
          expect(result.guid, 'real-classify');
          expect(result.error, 0);
          expect(pending.error, 0);
        }
        final stored = (await fixture().store.messageById(pending.id!))!;
        expect(stored.error, transport ? 0 : isNot(0));
        expect(stored.isSent, isTrue, reason: 'the Apple bit is preserved; rejection is stored separately');
      });
    }

    for (final evidence in ['pending', 'unknown', 'unmatched', 'apple-error', 'incoming', 'temporary']) {
      test('typed transport failure never invents success with $evidence', () async {
        final pending = await fixture().message('temp-negative', chat, t0);
        if (evidence == 'unmatched') {
          final other = await fixture().message('real-unrelated', chat, t0 + 1);
          await fixture().db.write((tx) => tx.execute('UPDATE messages SET is_sent = 1 WHERE id = ?', [other.id]));
        } else if (evidence == 'temporary') {
          await fixture().db.write((tx) => tx.execute('UPDATE messages SET is_sent = 1 WHERE id = ?', [pending.id]));
        } else {
          await fixture().store.replaceMessage(
            pending.guid,
            Message(
              guid: 'real-negative',
              isFromMe: true,
              isSent: evidence == 'unknown' ? null : evidence != 'pending',
              error: evidence == 'apple-error' ? 1001 : 0,
            ),
          );
          if (evidence == 'incoming') {
            await fixture().db.write(
              (tx) => tx.execute('UPDATE messages SET is_from_me = 0 WHERE id = ?', [pending.id]),
            );
          }
        }
        final result = await handler.debugFinalizeOutgoingFailure(
          chat,
          pending,
          pending.guid!,
          DioException(
            requestOptions: RequestOptions(path: '/message/text'),
            type: DioExceptionType.connectionError,
          ),
        );
        expect(notifications.failed, evidence == 'apple-error' ? [chat.guid] : isEmpty);
        expect(result.hasSendSuccess, isFalse);
        if (evidence == 'pending' || evidence == 'unknown') {
          final persisted = (await fixture().store.messageById(pending.id!))!;
          expect(persisted.guid, 'real-negative');
          expect(persisted.isSendUnconfirmed, isTrue);
        }
        if (evidence == 'apple-error') {
          expect((await fixture().store.messageById(pending.id!))!.error, 1001);
        }
      });
    }

    test('generic unknown error does not use sent-only confirmation', () async {
      final pending = await fixture().message('temp-generic', chat, t0);
      await fixture().store.replaceMessage(pending.guid, Message(guid: 'real-generic', isFromMe: true, isSent: true));
      await handler.debugFinalizeOutgoingFailure(chat, pending, pending.guid!, Exception('unknown'));
      expect(notifications.failed, [chat.guid]);
    });

    test('transport-typed exception with HTTP response is not transport-only', () async {
      final pending = await fixture().message('temp-response', chat, t0);
      await fixture().store.replaceMessage(pending.guid, Message(guid: 'real-response', isFromMe: true, isSent: true));
      final request = RequestOptions(path: '/message/text');
      await handler.debugFinalizeOutgoingFailure(
        chat,
        pending,
        pending.guid!,
        DioException(
          requestOptions: request,
          type: DioExceptionType.receiveTimeout,
          response: Response(requestOptions: request, statusCode: 500),
        ),
      );
      expect(notifications.failed, [chat.guid]);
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
