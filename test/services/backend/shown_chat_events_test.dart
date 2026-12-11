// Apple events name the copy of a conversation they happened in. A thread
// shown as one conversation is several Apple chats (service twins), so read
// status, typing and the offline catch-up apply to the conversation the copy
// is shown as, not only to a copy that happens to be the shown one.
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/action_handler.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../database/store/store_fixture.dart';

class _HostNotifications extends NotificationsService {
  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}
}

void main() {
  storeTests((fixture) {
    group('Apple reads from a hidden copy', () {
      late ActionHandler handler;
      late Chat shown;
      late Chat hidden;
      late Chat unrelated;

      setUp(() async {
        handler = ActionHandler();
        final chats = ChatsService();
        GetIt.I.registerSingleton<ChatsService>(chats, dispose: (service) => service.close());
        GetIt.I.registerSingleton<NotificationsService>(_HostNotifications());
        // Keep the real ChatActions/SQLite writes in-process on the host.
        final previousOverride = isIsolateOverride;
        isIsolateOverride = true;
        addTearDown(() async {
          isIsolateOverride = previousOverride;
          await GetIt.I.unregister<NotificationsService>();
          await GetIt.I.unregister<ChatsService>();
        });

        shown = await fixture().chat('iMessage;+;chat-old', threadKey: 'family', unread: true);
        hidden = await fixture().chat('iMessage;+;chat-new', threadKey: 'family', unread: true);
        unrelated = await fixture().chat('iMessage;+;other-chat', threadKey: 'other', unread: true);
        expect((await fixture().store.shownChatByGuid(hidden.guid))?.id, shown.id);
      });

      Future<void> expectUnreadBits({required bool shownUnread}) async {
        final store = fixture().store;
        expect((await store.chatById(shown.id!))?.hasUnreadMessage, shownUnread, reason: 'shown conversation');
        expect((await store.chatById(hidden.id!))?.hasUnreadMessage, isTrue, reason: 'exact hidden copy');
        expect((await store.chatById(unrelated.id!))?.hasUnreadMessage, isTrue, reason: 'unrelated conversation');
      }

      test('a timestamped read clears the shown owner, records the cutoff, and retires its arrival', () async {
        final store = fixture().store;
        final admitted = await store.addMessageToChat(
          Message(guid: 'live-arrival', appleChatGuid: hidden.guid, dateCreated: ms(t0), isFromMe: false),
          [],
          shown,
          Message(dateCreated: ms(0)),
          checkForMessageText: true,
          liveOriginGuid: hidden.guid,
        );
        final generation = admitted['unreadGeneration'];
        expect(generation, isNotEmpty);
        final db = fixture().db;
        expect(await db.select('SELECT chat_id, generation FROM live_unread_arrivals'), [
          {'chat_id': shown.id, 'generation': generation},
        ]);
        expect(await db.select('SELECT * FROM apple_read_cutoffs'), isEmpty);
        await expectUnreadBits(shownUnread: true);

        const readAt = t0 + 1000;
        await handler.handleEvent('chat-read-status-changed', {
          'chatGuid': hidden.guid,
          'read': true,
          'readAt': readAt,
        }, 'test');

        await expectUnreadBits(shownUnread: false);
        expect(await db.select('SELECT chat_id, read_at_us FROM apple_read_cutoffs'), [
          {'chat_id': shown.id, 'read_at_us': ms(readAt).microsecondsSinceEpoch},
        ]);
        expect(await db.select('SELECT * FROM live_unread_arrivals'), isEmpty);
      });

      test('a read without a timestamp clears the shown owner without inventing a cutoff', () async {
        await expectUnreadBits(shownUnread: true);

        await handler.handleEvent('chat-read-status-changed', {'chatGuid': hidden.guid, 'read': true}, 'test');

        await expectUnreadBits(shownUnread: false);
        expect(await fixture().db.select('SELECT * FROM apple_read_cutoffs'), isEmpty);
      });
    });

    test('typing in the hidden copy shows in the conversation shown', () async {
      final shown = await fixture().chat('SMS;-;+1', threadKey: 'k');
      await fixture().chat('iMessage;-;+1', threadKey: 'k');

      final chat = await chatForEvent('typing-indicator', {'guid': 'iMessage;-;+1', 'display': true});
      expect(chat?.guid, shown.guid);
    });

    test('a chat that is its own conversation is itself; an unknown chat is null', () async {
      final alone = await fixture().chat('iMessage;-;+2');
      expect((await chatForEvent('typing-indicator', {'guid': alone.guid}))?.guid, alone.guid);
      expect((await chatForEvent('chat-read-status-changed', {'chatGuid': alone.guid}))?.guid, alone.guid);
      expect(await chatForEvent('chat-read-status-changed', {'chatGuid': 'missing'}), isNull);
      expect(await chatForEvent('typing-indicator', const {}), isNull);
    });

    test('the store maps a copy to the chat it is shown as', () async {
      final shown = await fixture().chat('a', threadKey: 'k');
      await fixture().chat('b', threadKey: 'k');
      expect((await fixture().store.shownChatByGuid('b'))?.guid, shown.guid);
      expect((await fixture().store.shownChatByGuid('a'))?.guid, shown.guid);
      expect(await fixture().store.shownChatByGuid('missing'), isNull);
    });
  });
}
