import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _HeldParentStore extends MessagingStore {
  _HeldParentStore(super.db);
  final entered = Completer<void>();
  final parent = Completer<Message?>();

  @override
  Future<Message?> messageByGuid(String guid) {
    if (guid != 'older-parent') return super.messageByGuid(guid);
    if (!entered.isCompleted) entered.complete();
    return parent.future;
  }
}

void main() {
  storeTests((fixture) {
    late Directory files;
    setUp(() {
      files = Directory.systemTemp.createTempSync('reply-parent-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
    });
    tearDown(() async {
      await GetIt.I.unregister<FilesystemService>();
      await GetIt.I.unregister<SettingsService>();
      files.deleteSync(recursive: true);
    });

    test('a live reply loads its persisted off-window parent before publication', () async {
      final chat = await fixture().chat('reply-parent-chat');
      final parent = await fixture().message('older-parent', chat, t0);
      final reply = await fixture().message('live-reply', chat, t0 + 1000, threadOriginator: parent.guid);
      final service = MessagesService(chat.guid)..chat = chat;
      Message? parentAtPublication;
      service.newFunc = (_) => parentAtPublication = service.struct.getThreadOriginator(parent.guid!);
      try {
        await service.addNewMessage((await fixture().store.messageByGuid(reply.guid!))!);
        expect(
          parentAtPublication?.guid,
          parent.guid,
          reason: 'the parent already exists in SQLite; no scroll or reopen should be required',
        );
        expect(service.getMessageStateIfExists(parent.guid!), isNotNull);
        expect(service.struct.messages.map((m) => m.guid), [
          reply.guid,
        ], reason: 'hydrating reply context must not insert an old timeline island');
      } finally {
        service.onClose();
      }
    });

    test('a parent arriving later invalidates an already visible reply', () async {
      final chat = await fixture().chat('late-parent-chat');
      final reply = await fixture().message('waiting-reply', chat, t0 + 1000, threadOriginator: 'late-parent');
      final service = MessagesService(chat.guid)..chat = chat;
      service.newFunc = (_) {};
      try {
        await service.addNewMessage((await fixture().store.messageByGuid(reply.guid!))!);
        expect(service.struct.getThreadOriginator('late-parent'), isNull);
        final before = service.messageUpdateTrigger[reply.guid!] ?? 0;
        final parent = await fixture().message('late-parent', chat, t0);
        await service.addNewMessage((await fixture().store.messageByGuid(parent.guid!))!);
        expect(service.struct.getThreadOriginator(parent.guid!)?.guid, parent.guid);
        expect(service.getMessageStateIfExists(parent.guid!), isNotNull);
        expect(service.messageUpdateTrigger[reply.guid!], greaterThan(before));
      } finally {
        service.onClose();
      }
    });

    test('late relation metadata hydrates the existing reply without timeline insertion', () async {
      final chat = await fixture().chat('late-relation-chat');
      final parent = await fixture().message('older-parent', chat, t0);
      final reply = await fixture().message('late-relation-reply', chat, t0 + 1000);
      final service = MessagesService(chat.guid)..chat = chat;
      service.newFunc = (_) {};
      service.updateFunc = (Message message, {String? oldGuid}) {};
      try {
        await service.addNewMessage((await fixture().store.messageByGuid(reply.guid!))!);
        final accepted = (await fixture().store.messageByGuid(reply.guid!))!..threadOriginatorGuid = parent.guid;
        await fixture().store.replaceMessage(reply.guid!, accepted);
        final persisted = (await fixture().store.messageByGuid(reply.guid!))!;
        expect(persisted.threadOriginatorGuid, parent.guid);
        service.updateMessage(persisted);
        for (var i = 0; i < 100 && service.struct.getThreadOriginator(parent.guid!) == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(service.struct.getThreadOriginator(parent.guid!)?.guid, parent.guid);
        expect(service.getMessageStateIfExists(parent.guid!), isNotNull);
        expect(service.struct.messages.map((m) => m.guid), [reply.guid]);
        await fixture().store.replaceMessage(reply.guid!, Message(guid: reply.guid, isFromMe: true));
        final sparse = (await fixture().store.messageByGuid(reply.guid!))!;
        expect(sparse.threadOriginatorGuid, parent.guid);
        service.updateMessage(sparse);
        expect(service.struct.getMessage(reply.guid!)!.threadOriginatorGuid, parent.guid);
      } finally {
        service.onClose();
      }
    });

    test('a parent lookup completing after service close cannot recreate state or publish', () async {
      final chat = await fixture().chat('closed-reply-chat');
      final parent = await fixture().message('older-parent', chat, t0);
      final reply = await fixture().message('closing-reply', chat, t0 + 1000, threadOriginator: parent.guid);
      final service = MessagesService(chat.guid)..chat = chat;
      var publications = 0;
      service.newFunc = (_) => publications++;
      final held = _HeldParentStore(fixture().db);
      MessagingStore.use(held);
      try {
        final arriving = service.addNewMessage(reply);
        await held.entered.future;
        service.onClose();
        held.parent.complete((await fixture().store.messageByGuid(parent.guid!))!);
        await arriving;
        expect(service.getMessageStateIfExists(parent.guid!), isNull);
        expect(service.struct.getThreadOriginator(parent.guid!), isNull);
        expect(publications, 0);
      } finally {
        MessagingStore.use(fixture().store);
      }
    });
  });
}
