// Explicit-run characterization of shipping writer paths. No candidate code in lib/.
import 'dart:convert';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/sync/apple_state_catch_up.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Delegate implements MethodChannelServiceDelegate {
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
  final shown = <(String, String)>[];
  @override
  Future<void> createNotification(Chat chat, Message message, {bool silent = false, String? unreadGeneration}) async {
    shown.add((chat.guid, message.guid!));
  }

  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}

  @override
  Future<Set<int>?> shownChatNotificationIds() async => {};
}

class _Chats extends ChatsService {
  _Chats(this.fixture);
  final StoreFixture Function() fixture;
  List<Chat> visible = [];
  @override
  List<Chat> get allChats => visible;
  @override
  Future<Chat?> fetchChat(String chatGuid, {dynamic withParticipants = true, dynamic withLastMessage = false}) =>
      fixture().store.chatByGuid(chatGuid); // synthetic local hydration; no network
}

void main() {
  storeTests((fixture) {
    late Chat chat;
    late Handle sender;
    late MethodChannelHandlers dispatcher;
    late _Notices notices;
    late _Chats chats;

    Future<Chat> load([Chat? c]) async => (await fixture().store.chatByGuid((c ?? chat).guid))!;
    Future<void> configure(Chat c) => fixture().db.write(
      (tx) => tx.execute('UPDATE chats SET group_id = ?, auto_send_read_receipts = 0 WHERE id = ?', [
        'group-${c.id}',
        c.id,
      ]),
    );
    Message message(String guid, int offset, {Chat? origin, bool read = false, bool fromMe = false, int item = 0}) =>
        Message(
          guid: guid,
          text: 'synthetic',
          dateCreated: ms(t0 + offset),
          dateRead: read ? ms(t0 + offset) : null,
          handleId: fromMe ? 0 : sender.originalROWID,
          isFromMe: fromMe,
          itemType: item,
          appleChatGuid: (origin ?? chat).guid,
          groupActionType: item == 3 ? 3 : null,
        );
    Future<void> push(Message m, {Chat? origin}) async {
      const call = MethodCall('new-message');
      expect(dispatcher.hasHandlerFor(call.method), isTrue);
      expect(
        await dispatcher.handle(call, {
          'data': jsonEncode({
            ...m.toMap(),
            'chats': [(await load(origin)).toMap()],
          }),
        }),
        isTrue,
      );
    }

    Future<void> history(Message m) async {
      await fixture().store.syncBatch({
        'chatData': {
          'guid': chat.guid,
          'chatIdentifier': sender.address,
          'participants': [sender.toMap()],
          'hasUnreadMessage': false,
        },
        'messagesData': [m.toMap()],
      });
    }

    Future<void> mark(bool read, {Chat? origin}) async {
      const call = MethodCall('chat-read-status-changed');
      expect(dispatcher.hasHandlerFor(call.method), isTrue);
      expect(
        await dispatcher.handle(call, {
          'data': {'chatGuid': (origin ?? chat).guid, 'read': read},
        }),
        isTrue,
      );
    }

    setUp(() async {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
      chats = _Chats(fixture);
      notices = _Notices()..headless = true;
      GetIt.I.registerSingleton<ChatsService>(chats);
      GetIt.I.registerSingletonAsync<NotificationsService>(() async => notices);
      await GetIt.I.isReady<NotificationsService>();
      GetIt.I.registerSingleton<IncomingMessageHandler>(IncomingMessageHandler(), dispose: (h) => h.dispose());
      GetIt.I.registerSingleton<ActionHandler>(ActionHandler());
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      sender = await fixture().handle('frontier@example.test', rowId: 1);
      chat = await fixture().chat('iMessage;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(chat);
      dispatcher = MethodChannelHandlers(_Delegate());
    });
    tearDown(() async {
      isIsolateOverride = false;
      chats.close();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<NotificationsService>();
      await GetIt.I.unregister<IncomingMessageHandler>();
      await GetIt.I.unregister<ActionHandler>();
      await GetIt.I.unregister<SettingsService>();
    });

    test('production live arrival below imported preview qualifies for an alert but leaves a read chat read', () async {
      await history(message('import', 2000));
      expect((await load()).hasUnreadMessage, isFalse);
      expect((await load()).dbLatestMessage.target?.guid, 'import');
      expect(notices.shown, isEmpty);
      await push(message('fresh-live', 1000));
      expect((await fixture().store.messageByGuid('fresh-live'))?.chat.targetId, chat.id);
      expect((await load()).dbLatestMessage.target?.guid, 'import');
      expect(notices.shown, [(chat.guid, 'fresh-live')]);
      // Explicit-run RED for the desired rule, not a harness failure.
      if (const bool.fromEnvironment('BB_FRONTIER_EXPECT_SHARED_LIVE')) {
        expect((await load()).hasUnreadMessage, isTrue, reason: 'a qualifying live arrival cannot alert yet stay read');
      } else {
        expect((await load()).hasUnreadMessage, isFalse);
      }
    });

    test('production new-message retry and replay of previously imported GUID do not author unread or alert', () async {
      final live = message('live', 2000);
      await push(live);
      expect((await load()).hasUnreadMessage, isTrue);
      expect(notices.shown, [(chat.guid, 'live')]);
      await mark(true);
      expect((await load()).hasUnreadMessage, isFalse);
      // Re-create the queue to drop volatile dedup; SQLite identity must suffice.
      await GetIt.I.unregister<IncomingMessageHandler>();
      GetIt.I.registerSingleton<IncomingMessageHandler>(IncomingMessageHandler(), dispose: (h) => h.dispose());
      await push(live);
      final imported = message('import', 4000);
      await history(imported);
      await push(imported);
      expect((await load()).hasUnreadMessage, isFalse);
      expect(notices.shown, [(chat.guid, 'live')]);
    });

    test('production muted inbound authors unread without alert, already-read inbound authors neither', () async {
      final muted = await load();
      muted.muteType = 'mute';
      await muted.saveAsync(updateMuteType: true);
      await push(message('muted-live', 1000));
      expect((await load()).hasUnreadMessage, isTrue);
      await mark(true);
      await push(message('already-read', 2000, read: true));
      expect((await load()).hasUnreadMessage, isFalse);
      expect(notices.shown, isEmpty);
    });

    test('production live Apple copy and read event both target the folded chat', () async {
      final copy = await fixture().chat('SMS;-;${sender.address}', handles: [sender], identifier: sender.address);
      await configure(copy);
      expect((await fixture().store.shownChatByGuid(copy.guid))?.id, chat.id);
      await push(message('copy-live', 1000, origin: copy), origin: copy);
      final m = (await fixture().store.messageByGuid('copy-live'))!;
      expect(m.chat.targetId, chat.id);
      expect(m.appleChatGuid, copy.guid);
      expect(notices.shown, [(chat.guid, 'copy-live')]);
      expect((await load()).hasUnreadMessage, isTrue);
      expect((await load(copy)).hasUnreadMessage, isFalse);
      await mark(true, origin: copy);
      expect((await load()).hasUnreadMessage, isFalse);
    });

    test('production flagged manual reassertion and Apple event differ from matching catch-up snapshot', () async {
      await push(message('live', 1000));
      final seen = await load();
      chats.visible = [seen];
      final before = (await fixture().store.chatByGuid(chat.guid))!;
      final plan = planAppleStateCatchUp(
        [before],
        AppleStateSnapshot(readByChat: {chat.guid: false}),
        shownNotificationIds: {},
      );
      expect(plan.readStateChanges, isEmpty);
      // Use ABORT only after establishing unread, to distinguish a real same-bit write from no write.
      await fixture().db.write(
        (tx) => tx.execute('''
        CREATE TRIGGER reject_unread_reassert BEFORE UPDATE OF has_unread_message ON chats
        WHEN OLD.id = ${chat.id} AND OLD.has_unread_message = 1 AND NEW.has_unread_message = 1
        BEGIN SELECT RAISE(ABORT, 'reassertion reached SQLite'); END
      '''),
      );
      final reassertion = throwsA(predicate<Object>((e) => e.toString().contains('reassertion reached SQLite')));
      await AppleStateCatchUp.apply(AppleStateSnapshot(readByChat: {chat.guid: false}));
      await expectLater(seen.toggleHasUnreadAsync(true, force: true, privateMark: false), reassertion);
      // This harness has no mounted state: server path writes with force. The mounted equal-bit skip is traced separately.
      await expectLater(mark(false), reassertion);
      expect((await load()).hasUnreadMessage, isTrue);
    });

    test('production differing Apple catch-up snapshot applies local read', () async {
      await push(message('live', 1000));
      final before = await load();
      expect(before.hasUnreadMessage, isTrue);
      chats.visible = [before];
      await AppleStateCatchUp.apply(AppleStateSnapshot(readByChat: {chat.guid: true}));
      expect((await load()).hasUnreadMessage, isFalse);
    });

    test('production archive preserves unread; mark-all and soft deletion clear it locally', () async {
      await push(message('live', 1000));
      expect((await load()).hasUnreadMessage, isTrue);
      expect(await dispatcher.handle(const MethodCall('ArchiveChat'), {'chatGuid': chat.guid}), isTrue);
      expect((await load()).isArchived, isTrue);
      expect((await load()).hasUnreadMessage, isTrue);
      await ChatInterface.markAllChatsRead(chatIds: [chat.id!], shouldMarkOnServer: false);
      expect((await load()).hasUnreadMessage, isFalse);
      await mark(false);
      expect((await load()).hasUnreadMessage, isTrue);
      await fixture().store.softDeleteChat(chat.guid);
      expect((await load()).hasUnreadMessage, isFalse);
      expect((await load()).dateDeleted, isNotNull);
    });
  });
}
