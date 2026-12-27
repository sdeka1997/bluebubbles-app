import 'dart:io';

import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/database/sqlite/db_change_events.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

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
        for (var i = 0; i < 100 && chats.chatStates.containsKey(namedGuid); i++) {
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
