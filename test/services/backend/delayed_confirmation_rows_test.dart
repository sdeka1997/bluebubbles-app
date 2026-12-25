import 'dart:async';
import 'dart:io';
import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:flutter/services.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _Headless implements MethodChannelServiceDelegate {
  @override
  bool get headless => true;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _Notices extends NotificationsService {
  int failures = 0;
  int cleared = 0;
  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {
    failures++;
  }

  @override
  Future<void> clearFailedToSend(int chatId) async {
    cleared++;
  }
}

class _Background extends LifecycleService {
  @override
  bool get isAlive => false;
}

// Substitute only upload dispatch, after the real queue and file/DB prep.
class _UnansweredUpload extends OutgoingMessageHandler {
  final finalized = Completer<Message>();
  int uploads = 0;

  @override
  Future<void> sendAttachment(Chat chat, Message message, bool audio, Attachment? attachment) async {
    uploads++;
    try {
      expect(File(attachment!.path).existsSync(), isTrue);
      finalized.complete(await debugFinalizeAttachmentFailure(
        chat, message, message.guid!, attachment, const SendTransportFailure('no response'),
      ));
    } catch (error, stack) {
      finalized.completeError(error, stack);
    }
  }
}

void main() {
  storeTests((fixture) {
    late IncomingMessageHandler incoming;
    late OutgoingMessageHandler outgoing;
    late _Notices notices;
    late Chat chat;
    setUp(() async {
      isIsolateOverride = true;
      incoming = IncomingMessageHandler();
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      GetIt.I.registerSingleton<IncomingMessageHandler>(incoming);
      outgoing = OutgoingMessageHandler();
      notices = _Notices();
      GetIt.I.registerSingleton<NotificationsService>(notices);
      GetIt.I.registerSingleton<LifecycleService>(_Background());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      final handle = await fixture().handle('sequence@example.com');
      chat = await fixture().chat('iMessage;-;sequence@example.com', handles: [handle]);
      await fixture().db.write(
        (tx) => tx.execute('UPDATE chats SET group_id = ? WHERE id = ?', ['test-group', chat.id]),
      );
    });
    tearDown(() async {
      incoming.dispose();
      await GetIt.I.unregister<IncomingMessageHandler>();
      isIsolateOverride = false;
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<LifecycleService>();
      await GetIt.I.unregister<ChatsService>();
    });

    for (final separate in [false, true]) {
      for (final lostFirst in [false, true]) {
        test('sparse permanent echo preserves unconfirmed send (separate=$separate lostFirst=$lostFirst)', () async {
          final f = fixture();
          final pending = await f.message('temp-echo', chat, t0, text: 'keep');
          if (separate) await f.message('real-echo', chat, t0, text: 'keep');
          final handler = MethodChannelHandlers(_Headless());
          Future<bool> echo(bool? sent) async => (await handler.handle(const MethodCall('updated-message'), {
            ...Message(guid: 'real-echo', isFromMe: true, isSent: sent,
                text: 'keep', dateCreated: ms(t0), hasDdResults: false).toMap(),
            'chats': [chat.toMap()], 'tempGuid': 'temp-echo',
          })) as bool;
          Future<void> loseResponse() async {
            await outgoing.debugFinalizeOutgoingFailure(chat, pending, 'temp-echo', const SendTransportFailure('no response'));
          }
          if (lostFirst) await loseResponse();
          expect(await echo(null), isTrue);
          if (!lostFirst) await loseResponse();
          final persisted = (await f.store.messageByGuid('real-echo'))!;
          expect(persisted.isSendUnconfirmed, isTrue);
          expect(persisted.text, 'keep');
          expect(await f.store.messageByGuid('temp-echo'), isNull);
          expect(await echo(true), isTrue);
          expect((await f.store.messageByGuid('real-echo'))!.sendStatus, MessageSendStatus.sent);
          expect(notices.failures, 0);
        });
      }
    }

    test('an unanswered send persists while leaving pending chat regroup alone', () async {
      final f = fixture();
      final pending = await f.message('temp-regroup', chat, t0);
      await f.db.database.customStatement("INSERT OR REPLACE INTO storage_meta VALUES ('regroup_pending', '1')");
      final before = await f.db.select('SELECT * FROM chats');
      await outgoing.debugFinalizeOutgoingFailure(chat, pending, 'temp-regroup', const SendTransportFailure('no response'));
      expect((await f.store.messageByGuid('temp-regroup'))!.isSendUnconfirmed, isTrue);
      expect(await f.db.select('SELECT * FROM chats'), before);
      expect(await f.db.select("SELECT value FROM storage_meta WHERE key = 'regroup_pending'"), [{'value': '1'}]);
    });

    test('an unanswered send persists on the same row after conversation filing changes', () async {
      final f = fixture();
      final pending = await f.message('temp-moved', chat, t0);
      final destination = await f.chat('iMessage;+;refiled');
      // Establish the new canonical chat with the real filing trigger. The
      // Apple origin does not change just because its active twin does.
      await f.db.database.customStatement(
        'UPDATE chats SET thread_key = ? WHERE id IN (?, ?)', ['refiled-thread', chat.id, destination.id]);
      await f.db.database.customStatement('UPDATE chats SET date_deleted_us = 1 WHERE id = ?', [chat.id]);
      expect((await f.store.messageById(pending.id!))!.chat.targetId, destination.id);
      await outgoing.debugFinalizeOutgoingFailure(chat, pending, 'temp-moved', const SendTransportFailure('no response'));
      final stored = (await f.store.messageById(pending.id!))!;
      expect(stored.isSendUnconfirmed, isTrue);
      expect(stored.chat.targetId, destination.id);
      expect(notices.failures, 0);
    });

    test('new attachment queue carries the persisted attempt through an unanswered upload', () async {
      final dir = await Directory.systemTemp.createTemp('bb-send-attachment-');
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
      addTearDown(() async {
        await GetIt.I.unregister<FilesystemService>();
        await dir.delete(recursive: true);
      });
      final queue = _UnansweredUpload();
      final done = Completer<void>();
      final message = Message(guid: 'temp-upload-new', dateCreated: ms(t0), isFromMe: true, isSent: false);
      final attachment = Attachment(guid: message.guid, transferName: 'fixture.txt', mimeType: 'text/plain', isOutgoing: true, totalBytes: 3)
        ..bytes = Uint8List.fromList([1, 2, 3]);
      expect(message.id, isNull);
      await queue.queue(OutgoingAttachment(chat: chat, message: message, attachment: attachment, completer: done));
      final result = await queue.finalized.future.timeout(const Duration(seconds: 5));
      await done.future;
      final saved = (await fixture().store.messageByGuid(message.guid!))!;
      expect(result.id, saved.id);
      expect(saved.isSendUnconfirmed, isTrue);
      expect(queue.uploads, 1);
      expect(notices.failures, 0);
    });

    for (final separate in [false, true]) {
      test('a sparse permanent echo preserves a saved rejection (separate=$separate)', () async {
        final f = fixture();
        final pending = await f.message('temp-rejection-first', chat, t0, text: 'keep');
        final rejected = await outgoing.debugFinalizeOutgoingFailure(
          chat, pending, pending.guid!, Exception('explicit rejection'),
        );
        expect(rejected.sendStatus, MessageSendStatus.failed);
        if (separate) await f.message('real-rejection-first', chat, t0, text: 'keep');
        expect(await MethodChannelHandlers(_Headless()).handle(const MethodCall('updated-message'), {
          ...Message(guid: 'real-rejection-first', isFromMe: true, dateCreated: ms(t0), text: 'keep').toMap(),
          'chats': [chat.toMap()], 'tempGuid': 'temp-rejection-first',
        }), isTrue);
        final stored = (await f.store.messageByGuid('real-rejection-first'))!;
        expect(stored.error, rejected.error);
        expect(stored.sendStatus, MessageSendStatus.failed);
      });
    }

    for (final evidence in ['sparse', 'sent', 'delivered']) {
      final delivered = evidence == 'delivered';
      test('definitive rejection uses an explicit permanent alias (evidence=$evidence)', () async {
        final f = fixture();
        final pending = await f.message('temp-rejected', chat, t0, text: 'local attempt');
        final permanent = await f.message('real-rejected', chat, t0, text: 'authoritative', deliveredMs: delivered ? t0 + 1 : null,
          edit: (m) => m.isSent = evidence == 'sparse' ? null : true);
        expect(await MethodChannelHandlers(_Headless()).handle(const MethodCall('updated-message'), {
          ...permanent.toMap(), 'chats': [chat.toMap()], 'tempGuid': 'temp-rejected',
        }), isTrue);
        expect(await f.store.messageByGuid('temp-rejected'), isNull);
        final outcome = await outgoing.debugFinalizeOutgoingFailure(chat, pending, 'temp-rejected', Exception('explicit rejection'));
        final saved = (await f.store.messageByGuid('real-rejected'))!;
        expect(outcome.guid, saved.guid);
        expect(saved.text, 'authoritative');
        expect(saved.dateDelivered, delivered ? isNotNull : isNull);
        expect(saved.error, delivered ? 0 : isNot(0));
        if (!delivered) expect(saved.sendStatus, MessageSendStatus.failed);
        expect(notices.failures, delivered ? 0 : 1);
      });
    }

    for (final importFirst in [false, true]) {
      for (final linked in [false, true]) {
        test('separate delivered row importFirst=$importFirst; late confirmation linked=$linked', () async {
          final pending = await fixture().message('temp-sequence', chat, t0, text: 'repeat');
          // Independent import has the server GUID but no temp-to-real mapping.
          Future<Message> importDelivered() =>
              fixture().message('real-sequence', chat, t0, text: 'repeat', deliveredMs: t0 + 1);
          Message? imported;
          if (importFirst) imported = await importDelivered();
          final failed = await outgoing.debugFinalizeOutgoingFailure(
            chat,
            pending,
            pending.guid!,
            Exception('late transport abort'),
          );
          expect(failed.error, isNot(0));
          expect(notices.failures, 1);
          final delivered = imported ?? await importDelivered();
          expect(delivered.id, isNot(pending.id));
          expect((await fixture().store.allMessageIds()).length, 2);

          expect(
            await MethodChannelHandlers(_Headless()).handle(const MethodCall('new-message'), {
              ...delivered.toMap(),
              'chats': [],
              'tempGuid': linked ? pending.guid : null,
            }),
            isTrue,
          );
          // Matching text/time is deliberately NOT identity. Only the server's
          // explicit tempGuid authorizes deleting the failed local row.
          expect(await fixture().store.messageByGuid(pending.guid!), linked ? isNull : isNotNull);
          expect((await fixture().store.allMessageIds()).length, linked ? 1 : 2);
          expect((await fixture().store.messageByGuid(delivered.guid!))!.dateDelivered, isNotNull);
          expect(notices.cleared, linked ? 1 : 0);
        });
      }
    }
  });
}
