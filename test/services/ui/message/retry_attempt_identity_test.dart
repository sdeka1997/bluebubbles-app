import 'dart:io';

import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _CapturingOutgoing extends OutgoingMessageHandler {
  final items = <OutgoingQueueItem>[];

  @override
  Future<void> queue(OutgoingQueueItem item) async => items.add(item);
}

class _Notifications extends NotificationsService {
  @override
  Future<void> clearFailedToSend(int chatId) async {}
}

void main() {
  test('retry creates a distinct clean attempt and preserves the failed message', () {
    final failedAt = DateTime.fromMillisecondsSinceEpoch(1000);
    final retriedAt = DateTime.fromMillisecondsSinceEpoch(2000);
    final failed = Message(
      id: 7,
      guid: 'real-failed',
      text: 'try again',
      dateCreated: failedAt,
      isFromMe: true,
      isSent: false,
      error: 4,
      errorMessage: 'Not delivered',
      originalROWID: 901,
      metadata: {
        'attachmentBatch': {'id': 'batch-1', 'index': 0, 'count': 2},
        'keep': true,
      },
    );

    final retry = MessagesService.newRetryAttempt(failed, now: retriedAt);

    expect(failed.id, 7);
    expect(failed.guid, 'real-failed');
    expect(failed.error, 4);
    expect(failed.dateCreated, failedAt);
    expect(failed.originalROWID, 901);
    expect(retry.id, isNull);
    expect(retry.originalROWID, isNull);
    expect(retry.guid, startsWith('temp-'));
    expect(retry.guid, isNot(failed.guid));
    expect(retry.text, failed.text);
    expect(retry.error, 0);
    expect(retry.errorMessage, isNull);
    expect(retry.metadata?['attachmentBatch'], isNull);
    expect(retry.metadata?['keep'], isTrue);
    expect(retry.dateCreated, retriedAt);
    expect(retry.dateDelivered, isNull);
    expect(retry.dateRead, isNull);
  });

  storeTests((fixture) {
    late _CapturingOutgoing outgoing;
    late Directory files;

    setUp(() {
      isIsolateOverride = true;
      Get.testMode = true;
      outgoing = _CapturingOutgoing();
      files = Directory.systemTemp.createTempSync('retry-attempt-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      GetIt.I.registerSingleton<NotificationsService>(_Notifications());
      GetIt.I.registerSingleton<OutgoingMessageHandler>(outgoing);
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
    });

    tearDown(() async {
      outgoing.dispose();
      await GetIt.I.unregister<FilesystemService>();
      await GetIt.I.unregister<OutgoingMessageHandler>();
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<SettingsService>();
      Get.reset();
      isIsolateOverride = false;
      files.deleteSync(recursive: true);
    });

    test('retry preserves the failed row and adds a separately queued attempt', () async {
      final chat = await fixture().chat('iMessage;-;retry-attempt');
      final failed = await fixture().message(
        'real-failed',
        chat,
        t0,
        text: 'try again',
        edit: (message) {
          message.error = 4;
          message.errorMessage = 'Not delivered';
          message.isSent = false;
          message.originalROWID = 902;
        },
      );
      final timeline = <Message>[failed];
      final service = MessagesService(chat.guid);
      service.init(
        chat,
        timeline.add,
        (message, {oldGuid}) {
          final index = timeline.indexWhere((item) => item.guid == oldGuid);
          if (index != -1) timeline[index] = message;
        },
        timeline.remove,
        (_) {},
        timeline,
      );
      service.struct.addMessages([failed]);
      service.messageStates[failed.guid!] = MessageState(failed);

      await service.retryFailedMessage(failed, oldGuid: failed.guid);

      final persistedFailed = await fixture().store.messageByGuid('real-failed');
      expect(persistedFailed, isNotNull);
      expect(persistedFailed!.error, 4);
      expect(persistedFailed.originalROWID, 902);
      expect(timeline.map((message) => message.guid), contains('real-failed'));
      expect(timeline, hasLength(2));
      expect(outgoing.items, hasLength(1));
      final retry = outgoing.items.single.message;
      expect(retry.guid, startsWith('temp-'));
      expect(retry.guid, isNot('real-failed'));
      expect(retry.originalROWID, isNull);
      expect(await fixture().store.messageByGuid(retry.guid!), isNotNull);
      expect(service.struct.getMessage('real-failed'), isNotNull);
      expect(service.struct.getMessage(retry.guid!), isNotNull);
    });

    test('attachment retry clones media and preserves the failed attachment', () async {
      final chat = await fixture().chat('iMessage;-;retry-attachment');
      final seeded = await fixture().message(
        'real-failed-attachment',
        chat,
        t0,
        text: '\uFFFC', // Attachment-only native text is not an authored caption.
        edit: (message) {
          message.error = 4;
          message.isSent = false;
          message.hasAttachments = true;
        },
      );
      final originalAttachment = await fixture().attachment(
        'real-failed-attachment',
        seeded,
        edit: (attachment) {
          attachment.isOutgoing = true;
          attachment.originalROWID = 903;
          attachment.transferName = 'photo.jpg';
          attachment.metadata = {'source_path': '/missing-picker-cache/photo.jpg', 'keep': true};
        },
      );
      final failed = (await fixture().store.messageByGuid(seeded.guid!))!;
      expect(failed.dbAttachments, hasLength(1));
      final source = File(failed.dbAttachments.single.path);
      source.parent.createSync(recursive: true);
      source.writeAsBytesSync([1, 2, 3]);

      final timeline = <Message>[failed];
      final service = MessagesService(chat.guid);
      service.init(chat, timeline.add, (_, {oldGuid}) {}, timeline.remove, (_) {}, timeline);
      service.struct.addMessages([failed]);
      service.messageStates[failed.guid!] = MessageState(failed);

      await service.retryFailedMessage(failed, oldGuid: failed.guid);

      expect(await fixture().store.attachmentById(originalAttachment.id!), isNotNull);
      expect((await fixture().store.attachmentById(originalAttachment.id!))!.originalROWID, 903);
      expect(outgoing.items.single, isA<OutgoingAttachment>());
      final queued = outgoing.items.single as OutgoingAttachment;
      expect(queued.message.guid, startsWith('temp-'));
      expect(queued.attachment.guid, queued.message.guid);
      expect(queued.attachment.id, isNot(originalAttachment.id));
      expect(queued.attachment.originalROWID, isNull);
      expect(queued.attachment.bytes, [1, 2, 3]);
      expect(queued.attachment.metadata?['source_path'], isNull);
      expect(queued.attachment.metadata?['keep'], isTrue);
      expect(await fixture().store.findAttachmentId(originalAttachment.guid!), originalAttachment.id);
      expect(await fixture().store.findAttachmentId(queued.attachment.guid!), queued.attachment.id);
    });

    test('multipart attachment retry preserves every failed part and queues one clean Apple message', () async {
      final chat = await fixture().chat('iMessage;-;retry-multipart-attachment');
      final seeded = await fixture().message(
        'real-failed-multipart',
        chat,
        t0,
        text: '',
        edit: (message) {
          message.error = 4;
          message.isSent = false;
          message.hasAttachments = true;
        },
      );
      final originals = <Attachment>[];
      for (final (index, name) in [(0, 'one.jpg'), (1, 'two.jpg')]) {
        final original = await fixture().attachment(
          'real-failed-part-$index',
          seeded,
          edit: (attachment) {
            attachment.isOutgoing = true;
            attachment.originalROWID = 910 + index;
            attachment.transferName = name;
          },
        );
        originals.add(original);
      }
      final failed = (await fixture().store.messageByGuid(seeded.guid!))!;
      expect(failed.dbAttachments, hasLength(2));
      for (int i = 0; i < failed.dbAttachments.length; i++) {
        final source = File(failed.dbAttachments[i].path);
        source.parent.createSync(recursive: true);
        source.writeAsBytesSync([i + 1]);
      }

      final timeline = <Message>[failed];
      final service = MessagesService(chat.guid);
      service.init(chat, timeline.add, (_, {oldGuid}) {}, timeline.remove, (_) {}, timeline);
      service.struct.addMessages([failed]);
      service.messageStates[failed.guid!] = MessageState(failed);

      await service.retryFailedMessage(failed, oldGuid: failed.guid);

      for (final original in originals) {
        final persisted = await fixture().store.attachmentById(original.id!);
        expect(persisted, isNotNull);
        expect(persisted!.originalROWID, original.originalROWID);
      }
      expect(outgoing.items, hasLength(1));
      expect(outgoing.items.single, isA<OutgoingMultiAttachment>());
      final queued = outgoing.items.single as OutgoingMultiAttachment;
      expect(queued.message.guid, startsWith('temp-'));
      expect(queued.attachments, hasLength(2));
      expect(queued.attachments.map((attachment) => attachment.transferName), ['one.jpg', 'two.jpg']);
      expect(queued.attachments.map((attachment) => attachment.guid).toSet(), hasLength(2));
      expect(queued.attachments.every((attachment) => attachment.originalROWID == null), isTrue);
      expect(queued.attachments.map((attachment) => attachment.bytes!.single), [1, 2]);
      final persistedRetry = await fixture().store.messageByGuid(queued.message.guid!);
      expect(persistedRetry, isNotNull);
      expect(persistedRetry!.dbAttachments, hasLength(2));
      expect(
        persistedRetry.dbAttachments.map((attachment) => attachment.guid),
        queued.attachments.map((attachment) => attachment.guid),
      );
    });

    for (final count in [1, 2]) {
      test('caption retry retains one operation and remaps $count native attachment references', () async {
        final chat = await fixture().chat('iMessage;-;caption-retry-$count');
        final body = '${'\uFFFC' * count}caption';
        final seeded = await fixture().message(
          'failed-caption-$count',
          chat,
          t0,
          text: body,
          edit: (m) {
            m.error = 4;
            m.isSent = false;
            m.hasAttachments = true;
            m.attributedBody = [
              AttributedBody(
                string: body,
                runs: [
                  for (var i = 0; i < count; i++)
                    Run(
                      range: [i, 1],
                      attributes: Attributes(messagePart: i, attachmentGuid: 'original-$count-$i'),
                    ),
                  Run(
                    range: [count, 7],
                    attributes: Attributes(messagePart: count),
                  ),
                ],
              ),
            ];
          },
        );
        for (var i = 0; i < count; i++) {
          await fixture().attachment(
            'original-$count-$i',
            seeded,
            edit: (a) {
              a.isOutgoing = true;
              a.transferName = '$i.bin';
            },
          );
        }
        final failed = (await fixture().store.messageByGuid(seeded.guid!))!;
        for (final a in failed.dbAttachments) {
          final source = File(a.path);
          source.parent.createSync(recursive: true);
          source.writeAsBytesSync([1]);
        }
        final timeline = <Message>[failed];
        final service = MessagesService(chat.guid);
        service.init(chat, timeline.add, (_, {oldGuid}) {}, timeline.remove, (_) {}, timeline);
        service.struct.addMessages([failed]);
        service.messageStates[failed.guid!] = MessageState(failed);
        await service.retryFailedMessage(failed, oldGuid: failed.guid);
        expect(outgoing.items, hasLength(1));
        expect(outgoing.items.single, isA<OutgoingMultiAttachment>());
        final queued = outgoing.items.single as OutgoingMultiAttachment;
        expect(queued.attachments, hasLength(count));
        expect(
          queued.message.attributedBody.single.runs
              .where((r) => r.isAttachment)
              .map((r) => r.attributes!.attachmentGuid),
          queued.attachments.map((a) => a.guid),
        );
        final saved = (await fixture().store.messageByGuid(queued.message.guid!))!;
        expect(
          saved.attributedBody.single.runs.where((r) => r.isAttachment).map((r) => r.attributes!.attachmentGuid),
          saved.dbAttachments.map((a) => a.guid),
        );
        final preserved = (await fixture().store.messageByGuid(failed.guid!))!;
        expect(preserved.error, 4);
        expect(
          preserved.attributedBody.single.runs.where((r) => r.isAttachment).map((r) => r.attributes!.attachmentGuid),
          [for (var i = 0; i < count; i++) 'original-$count-$i'],
        );
      });
    }

    test('URL preview retry resends its text, not Apple-generated preview images', () async {
      final chat = await fixture().chat('iMessage;-;retry-generated-preview');
      final seeded = await fixture().message(
        'failed-generated-preview',
        chat,
        t0,
        text: 'https://example.com/article',
        edit: (m) {
          m.error = 4;
          m.isSent = false;
          m.hasAttachments = true;
          m.hasDdResults = true;
          m.balloonBundleId = 'com.apple.messages.URLBalloonProvider';
        },
      );
      for (var i = 0; i < 4; i++) {
        await fixture().attachment('generated-$i', seeded);
      }
      final failed = (await fixture().store.messageByGuid(seeded.guid!))!;
      final timeline = <Message>[failed];
      final service = MessagesService(chat.guid);
      service.init(chat, timeline.add, (_, {oldGuid}) {}, timeline.remove, (_) {}, timeline);
      service.struct.addMessages([failed]);
      service.messageStates[failed.guid!] = MessageState(failed);
      await service.retryFailedMessage(failed, oldGuid: failed.guid);
      expect(outgoing.items.single, isA<OutgoingMessage>());
      expect(outgoing.items.single.message.text, 'https://example.com/article');
      expect(outgoing.items.single.message.dbAttachments, isEmpty);
      expect((await fixture().store.messageByGuid(failed.guid!))!.dbAttachments, hasLength(4));
    });

    test('missing attachment bytes do not publish or persist a retry attempt', () async {
      final chat = await fixture().chat('iMessage;-;retry-missing-attachment');
      final seeded = await fixture().message(
        'real-missing-attachment',
        chat,
        t0,
        edit: (message) {
          message.error = 4;
          message.isSent = false;
          message.hasAttachments = true;
        },
      );
      await fixture().attachment(
        'real-missing-attachment',
        seeded,
        edit: (attachment) {
          attachment.isOutgoing = true;
          attachment.transferName = 'missing.jpg';
          attachment.metadata = {'source_path': '/missing-picker-cache/missing.jpg'};
        },
      );
      final failed = (await fixture().store.messageByGuid(seeded.guid!))!;
      final timeline = <Message>[failed];
      final service = MessagesService(chat.guid);
      service.init(chat, timeline.add, (_, {oldGuid}) {}, timeline.remove, (_) {}, timeline);
      service.struct.addMessages([failed]);
      service.messageStates[failed.guid!] = MessageState(failed);
      final idsBefore = await fixture().store.allMessageIds();

      await expectLater(service.retryFailedMessage(failed, oldGuid: failed.guid), throwsA(isA<FileSystemException>()));

      expect(await fixture().store.allMessageIds(), idsBefore);
      expect(timeline, [failed]);
      expect(service.struct.messages, [failed]);
      expect(outgoing.items, isEmpty);
    });
  });
}
