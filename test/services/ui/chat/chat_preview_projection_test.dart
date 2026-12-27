import 'dart:io';
import 'dart:async';

import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/database/sqlite/db_change_events.dart';
import 'package:bluebubbles/database/sqlite/attachment_association_repair.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _HeldPreviewStore implements MessagingStore {
  _HeldPreviewStore(this.inner);
  final MessagingStore inner;
  final captured = Completer<void>();
  final release = Completer<void>();
  final returned = Completer<void>();
  bool held = false;
  @override
  Future<Message?> messageById(int id) async {
    final value = await inner.messageById(id);
    if (!held) {
      held = true;
      captured.complete();
      await release.future;
      returned.complete();
    }
    return value;
  }
  @override
  Future<int?> saveChat(String guid, Chat chat, Map<String, bool> flags) => inner.saveChat(guid, chat, flags);
  @override
  Stream<List<Chat>> chatsWritten() => inner.chatsWritten();
  @override
  Future<List<Attachment>> attachmentsByIds(List<int> ids) => inner.attachmentsByIds(ids);
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(invocation.memberName.toString());
}

void main() {
  storeTests((fixture) {
    late Directory files;
    late ChatsService chats;
    setUp(() {
      isIsolateOverride = true;
      files = Directory.systemTemp.createTempSync('chat-preview-');
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = files);
      GetIt.I.registerSingleton<HandleService>(HandleService());
      chats = ChatsService();
      GetIt.I.registerSingleton<ChatsService>(chats);
    });
    tearDown(() async {
      await Future<void>.delayed(Duration.zero);
      for (final state in chats.chatStates.values) {
        state.dispose();
      }
      chats.close();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<FilesystemService>();
      await GetIt.I.unregister<HandleService>();
      await GetIt.I.unregister<SettingsService>();
      isIsolateOverride = false;
      files.deleteSync(recursive: true);
    });

    test('a delayed chat snapshot cannot restore an incoming preview after an outgoing reply', () async {
      final chat = await fixture().chat('iMessage;-;preview', unread: true);
      await fixture().message(
        'incoming',
        chat,
        t0,
        edit: (m) {
          m.isFromMe = false;
          m.text = 'older incoming';
        },
      );
      final stale = (await fixture().store.chatByGuid(chat.guid))!;
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      final reply = await fixture().message('outgoing-reply', chat, t0 + 5000, text: 'newer reply');
      chats.updateChatLatestMessage(chat.guid, (await fixture().store.messageByGuid(reply.guid!))!);
      expect(state.latestMessage.value?.guid, reply.guid);
      chats.updateChat(stale, override: true);
      expect(
        state.latestMessage.value?.guid,
        reply.guid,
        reason: 'stale metadata must not re-enable the pinned incoming bubble',
      );
      expect(state.subtitle.value, 'newer reply');
      expect((await fixture().store.chatByGuid(chat.guid))!.dbLatestMessage.target?.guid, reply.guid);
    });

    test('same-message sparse hydration cannot erase known photo preview content', () async {
      final chat = await fixture().chat('iMessage;-;photo-preview');
      final parent = await fixture().message('native-photos', chat, t0, text: '');
      final stale = (await fixture().store.chatByGuid(chat.guid))!;
      await fixture().attachment('photo-0', parent, mimeType: 'image/jpeg');
      await fixture().attachment('photo-1', parent, mimeType: 'image/jpeg');
      final hydrated = (await fixture().store.chatByGuid(chat.guid))!;
      final state = ChatState(hydrated);
      chats.chatStates[chat.guid] = state;
      expect(state.subtitle.value, '2 Photos');
      chats.updateChat(stale, override: true);
      expect(
        state.subtitle.value,
        '2 Photos',
        reason: 'a sparse copy of the same permanent row cannot replace its known attachments',
      );
      expect(state.latestMessage.value!.dbAttachments, hasLength(2));
    });

    test('direct latest-message hydration preserves a known photo preview', () async {
      final chat = await fixture().chat('iMessage;-;direct-photo-preview');
      final parent = await fixture().message('direct-native-photos', chat, t0, text: '');
      final sparse = (await fixture().store.messageByGuid(parent.guid!))!;
      await fixture().attachment('direct-photo-0', parent, mimeType: 'image/jpeg');
      await fixture().attachment('direct-photo-1', parent, mimeType: 'image/jpeg');
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      expect(state.subtitle.value, '2 Photos');
      chats.updateChatLatestMessage(chat.guid, sparse);
      expect(state.subtitle.value, '2 Photos');
      expect(state.latestMessage.value!.dbAttachments, hasLength(2));
    });

    test('attachment-only commits refresh a mounted latest-message preview', () async {
      SettingsSvc.settings.finishedSetup.value = true;
      final chat = await fixture().chat('iMessage;-;late-photo-preview');
      final parent = await fixture().message('late-native-photos', chat, t0, text: '');
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      final local = DbChangeEvents.main.attachLocal(fixture().db);
      final chatWrites = <Set<int>>[];
      final events = DbChangeEvents.main.stream.listen((event) {
        if (event.tables.containsKey('chats')) chatWrites.add(event.tables['chats']!);
      });
      chats.initDbWatchers();
      await Future<void>.delayed(Duration.zero);
      try {
        await fixture().attachment('late-photo-0', parent, mimeType: 'image/jpeg');
        await fixture().attachment('late-photo-1', parent, mimeType: 'image/jpeg');
        expect((await fixture().store.chatByGuid(chat.guid))!.dbLatestMessage.target!.dbAttachments, hasLength(2));
        for (var i = 0; i < 40 && state.subtitle.value != '2 Photos'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(state.subtitle.value, '2 Photos',
            reason: 'a committed attachment relation must reach the mounted preview without reopening');
        expect(chatWrites, isEmpty, reason: 'hydrating preview content must not write the latest pointer');
      } finally {
        await events.cancel();
        await local.cancel();
      }
    });

    test('native association recovery refreshes an existing empty preview without reopening', () async {
      SettingsSvc.settings.finishedSetup.value = true;
      final chat = await fixture().chat('iMessage;-;legacy-association-preview');
      final earlier = await fixture().message('native-earlier', chat, t0, text: '');
      await fixture().attachment('native-shared-a', earlier, mimeType: 'image/jpeg');
      await fixture().attachment('native-shared-b', earlier, mimeType: 'image/jpeg');
      final latest = await fixture().message('native-latest', chat, t0 + 5000, text: '');
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      expect(state.subtitle.value, 'Empty message');
      final local = DbChangeEvents.main.attachLocal(fixture().db);
      chats.initDbWatchers();
      final refreshed = Completer<void>();
      final listener = state.subtitle.listen((value) {
        if (value == '2 Photos' && !refreshed.isCompleted) refreshed.complete();
      });
      try {
        final repo = AttachmentAssociationRepairRepo(fixture().db);
        final checkpoint = await repo.checkpoint('synthetic-scope');
        await repo.apply(checkpoint, [NativeAttachmentAssociations(150, latest.guid!,
          {'native-shared-a', 'native-shared-b'})], mayApply: () => true);
        await refreshed.future;
        expect(state.latestMessage.value?.guid, latest.guid);
        expect(state.latestMessage.value!.dbAttachments, hasLength(2));
      } finally {
        await listener.cancel();
        await local.cancel();
      }
    });

    test('a late pointer publication hydrates children committed before it was mounted', () async {
      SettingsSvc.settings.finishedSetup.value = true;
      final chat = await fixture().chat('iMessage;-;late-pointer');
      await fixture().message('previous-pointer', chat, t0, text: 'previous');
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      final parent = await fixture().message('new-photo-pointer', chat, t0 + 1, text: '');
      final sparse = (await fixture().store.messageByGuid(parent.guid!))!;
      await fixture().attachment('before-mount-0', parent, mimeType: 'image/jpeg');
      await fixture().attachment('before-mount-1', parent, mimeType: 'image/jpeg');
      final local = DbChangeEvents.main.attachLocal(fixture().db);
      chats.initDbWatchers();
      try {
        chats.updateChatLatestMessage(chat.guid, sparse);
        for (var i = 0; i < 60 && state.subtitle.value != '2 Photos'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(state.latestMessage.value!.guid, parent.guid);
        expect(state.subtitle.value, '2 Photos');
      } finally {
        await local.cancel();
      }
    });

    test('child metadata changes and removals project authoritative preview content', () async {
      SettingsSvc.settings.finishedSetup.value = true;
      final chat = await fixture().chat('iMessage;-;child-preview');
      final parent = await fixture().message('child-photos', chat, t0, text: '');
      final first = await fixture().attachment('child-0', parent, mimeType: 'image/jpeg');
      await fixture().attachment('child-1', parent, mimeType: 'image/jpeg');
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      final local = DbChangeEvents.main.attachLocal(fixture().db);
      chats.initDbWatchers();
      Future<void> until(String value) async {
        for (var i = 0; i < 60 && state.subtitle.value != value; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(state.subtitle.value, value);
      }
      try {
        first.mimeType = 'video/mp4';
        await fixture().store.saveAttachment(first, message: parent);
        await until('1 Video & 1 Photo');
        await fixture().store.deleteAttachment('child-0');
        await until('1 Photo');
        await fixture().store.deleteAttachment('child-1');
        await until('Empty message');
        expect(state.latestMessage.value!.dbAttachments, isEmpty,
            reason: 'authoritative committed removal must not preserve phantom photos');
      } finally {
        await local.cancel();
      }
    });

    for (final closeDuringRead in [false, true]) {
      test('pending preview snapshot cannot ${closeDuringRead ? 'publish after close' : 'rewind a newer message'}', () async {
        SettingsSvc.settings.finishedSetup.value = true;
        final chat = await fixture().chat('iMessage;-;pending-preview');
        final parent = await fixture().message('pending-before', chat, t0, text: 'before');
        final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
        chats.chatStates[chat.guid] = state;
        final inner = fixture().store;
        final held = _HeldPreviewStore(inner);
        final local = DbChangeEvents.main.attachLocal(fixture().db);
        final initialMessage = state.latestMessage.value;
        chats.initDbWatchers();
        for (var i = 0; i < 60 && identical(state.latestMessage.value, initialMessage); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(identical(state.latestMessage.value, initialMessage), isFalse);
        MessagingStore.use(held);
        try {
          await fixture().db.write((tx) => tx.execute('UPDATE messages SET text=? WHERE id=?', ['captured old snapshot', parent.id]));
          await held.captured.future.timeout(const Duration(seconds: 3));
          if (closeDuringRead) {
            chats.close();
          } else {
            final newer = await fixture().message('pending-newer', chat, t0 + 5000, text: 'newer reply');
            chats.updateChatLatestMessage(chat.guid, newer);
          }
          held.release.complete();
          await held.returned.future;
          await Future<void>.delayed(Duration.zero);
          expect(state.latestMessage.value!.guid, closeDuringRead ? 'pending-before' : 'pending-newer');
          expect(state.subtitle.value, closeDuringRead ? 'before' : 'newer reply');
        } finally {
          if (!held.release.isCompleted) held.release.complete();
          MessagingStore.use(inner);
          await local.cancel();
        }
      });
    }

    test('ordinary preview updates follow SQLite order without a timestamp tolerance', () async {
      final chat = await fixture().chat('iMessage;-;preview-order');
      final older = await fixture().message('older-by-one-millisecond', chat, t0);
      final newer = await fixture().message('newer', chat, t0 + 1);
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      chats.updateChatLatestMessage(chat.guid, older);
      expect(state.latestMessage.value!.guid, newer.guid);
      await fixture().store.deleteMessage(newer.guid!);
      chats.acceptRecoveredChat((await fixture().store.chatByGuid(chat.guid))!);
      expect(
        state.latestMessage.value!.guid,
        older.guid,
        reason: 'an authoritative stored deletion pointer may move backwards',
      );
    });

    test('exact accepted alias acquires Apple chronology outside any local clock window', () async {
      final chat = await fixture().chat('iMessage;-;preview-alias');
      final pending = await fixture().message('temp-preview-alias', chat, t0 + 10000);
      final state = ChatState((await fixture().store.chatByGuid(chat.guid))!);
      chats.chatStates[chat.guid] = state;
      final outgoing = OutgoingMessageHandler();
      try {
        await outgoing.debugMatchMessageWithExisting(
          chat,
          pending.guid!,
          Message(guid: 'native-preview-alias', dateCreated: ms(t0), isFromMe: true, isSent: true),
        );
        expect(state.latestMessage.value!.guid, 'native-preview-alias');
        expect(state.latestMessage.value!.dateCreated, ms(t0));
        expect((await fixture().store.chatByGuid(chat.guid))!.dbLatestMessage.target?.guid, 'native-preview-alias');
      } finally {
        outgoing.dispose();
      }
    });

    test('completing native group identity reconciles mounted rows after the commit', () async {
      SettingsSvc.settings.finishedSetup.value = true;
      final a = await fixture().handle('a@example.com');
      final b = await fixture().handle('b@example.com');
      Map<String, dynamic> group(String guid, {String? groupId, String? name, bool complete = true}) => {
        'guid': guid,
        'chatIdentifier': guid.split(';').last,
        'style': 43,
        'groupId': groupId,
        'displayName': name,
        'participants': complete ? [a.toMap(), b.toMap()] : [],
      };
      const rawGuid = 'iMessage;+;chat-raw';
      const namedGuid = 'iMessage;+;chat-named';
      const otherGuid = 'iMessage;+;chat-other';
      final initial = await ChatInterface.bulkSyncChats(
        chatsData: [
          group(rawGuid, complete: false),
          group(namedGuid, groupId: 'native-group', name: 'Team'),
          group(otherGuid, groupId: 'other-native-group', name: 'Other team'),
        ],
      );
      for (final (index, chat) in initial.chats.indexed) {
        await fixture().message('group-message-$index', chat, t0 + index, text: 'group preview $index');
      }
      for (final chat in initial.chats) {
        await chats.addChat((await fixture().store.chatByGuid(chat.guid))!, immediate: true);
      }
      expect(chats.chatStates.keys, unorderedEquals([rawGuid, namedGuid, otherGuid]));
      final retained = chats.getChatState(rawGuid);
      final local = DbChangeEvents.main.attachLocal(fixture().db);
      chats.initDbWatchers();
      await Future<void>.delayed(Duration.zero);
      try {
        final completed = await ChatInterface.bulkSyncChats(chatsData: [group(rawGuid, groupId: 'native-group')]);
        chats.updateChat(completed.chats.single, override: true);
        expect((await fixture().store.shownChatByGuid(namedGuid))?.guid, rawGuid);
        for (var i = 0; i < 100 &&
            (chats.chatStates.containsKey(namedGuid) || chats.getChatState(rawGuid)?.title.value != 'Team'); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          chats.chatStates.keys,
          unorderedEquals([rawGuid, otherGuid]),
          reason: 'persisted grouping and the already-mounted list must agree without reopening',
        );
        expect(chats.getChatState(rawGuid), same(retained));
        expect(chats.getChatState(rawGuid)!.title.value, 'Team');
        expect(chats.getChatState(rawGuid)!.latestMessage.value!.guid, 'group-message-1');
        await ChatInterface.bulkSyncChats(chatsData: [group(rawGuid, groupId: 'now-distinct')]);
        for (var i = 0; i < 100 && !chats.chatStates.containsKey(namedGuid); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          chats.chatStates.keys,
          unorderedEquals([rawGuid, namedGuid, otherGuid]),
          reason: 'a persisted split restores a previously folded row',
        );
        expect(chats.getChatState(rawGuid), same(retained));
        expect(
          chats.getChatState(rawGuid)!.latestMessage.value!.guid,
          'group-message-0',
          reason: 'the exact stored split pointer can move backwards',
        );
        expect(chats.getChatState(namedGuid)!.latestMessage.value!.guid, 'group-message-1');
      } finally {
        await local.cancel();
      }
    });
  });
}
