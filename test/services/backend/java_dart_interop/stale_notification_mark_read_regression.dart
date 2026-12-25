// Intentional RED on the isolated combined patch. Run this file explicitly.
import 'dart:async';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/lifecycle/lifecycle_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../../database/store/store_fixture.dart';

class _Delegate implements MethodChannelServiceDelegate {
  _Delegate(this.headless);
  @override
  final bool headless;
  @override
  bool get shouldIgnoreMessage => false;
  @override
  bool isRunning = false;
  @override
  Uint8List? previousArt;
}

class _Lifecycle extends LifecycleService {
  @override
  bool get isAlive => true;
  @override
  bool get isForeground => false;
}

class _HostNotifications extends NotificationsService {
  @override
  Future<void> clearDesktopNotificationsForChat(String chatGuid) async {}
}

Future<({Chat chat, Handle sender, Message tapped})> seed(StoreFixture f, {bool unread = true}) async {
  final sender = await f.handle('fixture@example.test', rowId: 1);
  final chat = await f.chat('iMessage;-;fixture@example.test', handles: [sender], unread: unread);
  final tapped = await f.message('tapped', chat, t0, from: sender, appleChatGuid: chat.guid);
  await f.db.write((tx) => tx.execute('UPDATE chats SET auto_send_read_receipts = 0 WHERE id = ?', [chat.id]));
  final stored = (await f.store.chatByGuid(chat.guid))!;
  expect(stored.dbLatestMessage.target?.guid, tapped.guid);
  expect(stored.hasUnreadMessage, unread);
  expect(stored.autoSendReadReceipts, isFalse);
  return (chat: stored, sender: sender, tapped: tapped);
}

const _atomicProbe = bool.fromEnvironment('BB_STALE_READ_ATOMIC_PROBE');

// Verification-only variant. No MethodChannel dispatch, UI, notification cleanup,
// receipt handling or production policy is exercised in this mode.
Future<bool> _guardedReadProbe(StoreFixture f, String chatGuid, String? messageGuid) => f.db.write((tx) async {
  final origin = await ChatRepo(tx).byGuid(chatGuid);
  if (origin == null || origin.dateDeleted != null) return false;
  if (messageGuid == null || messageGuid.isEmpty) return true;
  final chat = await f.store.shownChatByGuid(chatGuid);
  if (chat == null || chat.dateDeleted != null) return false;
  final rows = await tx.select(
    '''
        SELECT tapped.id FROM messages tapped
        WHERE tapped.guid = ? AND tapped.chat_id = ? AND tapped.date_deleted_us IS NULL
          AND tapped.is_from_me = 0 AND tapped.date_created_us IS NOT NULL
          AND NOT (coalesce(tapped.item_type, 0) = 3 AND coalesce(tapped.group_action_type, 0) = 3)
          AND NOT EXISTS (
            SELECT 1 FROM messages m
            WHERE m.chat_id = tapped.chat_id AND m.date_deleted_us IS NULL
              AND m.is_from_me = 0 AND m.date_read_us IS NULL
              AND ${MessageRepo.transcriptVisibleSql}
              AND (m.date_created_us > tapped.date_created_us OR m.id > tapped.id)
          )
      ''',
    [messageGuid, chat.id],
  );
  if (rows.isNotEmpty && chat.hasUnreadMessage == true) {
    await ChatRepo(tx).setUnread(tx, [chat.id!], false);
  }
  return true; // Probe convention: terminal skip; not a verified native acknowledgment policy.
});

Future<Object?> tap(StoreFixture f, Chat chat, String? guid, {bool headless = false}) async {
  if (_atomicProbe) return _guardedReadProbe(f, chat.guid, guid);
  return MethodChannelHandlers(_Delegate(headless)).handle(const MethodCall('MarkChatRead'), {
    'chatGuid': chat.guid,
    if (guid != null) ...{'messageGuid': guid, 'notificationId': chat.id, 'tag': 'synthetic-notification-tag'},
  });
}

Future<void> addIncoming(Chat chat, Handle sender, int at, {String? appleOrigin, int itemType = 0}) async {
  final result = await chat.addMessage(
    Message(
      guid: 'incoming',
      text: 'synthetic incoming',
      dateCreated: ms(at),
      isFromMe: false,
      handleId: sender.originalROWID,
      appleChatGuid: appleOrigin,
      itemType: itemType,
    ),
  );
  expect(result.isNewer, isTrue);
}

Future<Chat> readChat(StoreFixture f, Chat chat) async => (await f.store.chatByGuid(chat.guid))!;

void main() {
  storeTests((fixture) {
    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
      GetIt.I.registerSingleton<ChatsService>(ChatsService());
      GetIt.I.registerSingleton<LifecycleService>(_Lifecycle());
      GetIt.I.registerSingleton<NotificationsService>(_HostNotifications());
    });
    tearDown(() async {
      isIsolateOverride = false;
      GetIt.I<ChatsService>().close();
      await GetIt.I.unregister<ChatsService>();
      await GetIt.I.unregister<LifecycleService>();
      await GetIt.I.unregister<NotificationsService>();
    });

    for (final (label, delta, headless) in [('older', 1000, false), ('same timestamp', 0, true)]) {
      test('$label notification action leaves a distinct newly unread message unread', () async {
        final f = fixture();
        final (chat: chat, sender: sender, tapped: tapped) = await seed(f, unread: false);
        await addIncoming(chat, sender, t0 + delta, appleOrigin: chat.guid);
        final before = await readChat(f, chat);
        expect(before.hasUnreadMessage, isTrue);
        expect(before.dbLatestMessage.target?.guid, 'incoming');
        expect(before.dbLatestMessage.target?.dateCreated, ms(t0 + delta));

        // Model an old notification still actionable (or queued before replacement).
        // The payload is the original notification's exact identity, not a fresh tap.
        await tap(f, chat, tapped.guid!, headless: headless);
        expect(
          (await readChat(f, chat)).hasUnreadMessage,
          isTrue,
          reason: 'the tapped message is not the incoming message that made the chat unread',
        );
      });
    }

    test(
      'current action clears unread; independent arrival reopens it; old work redelivery leaves it unread',
      () async {
        final f = fixture();
        final (chat: chat, sender: sender, tapped: tapped) = await seed(f);
        final other = await f.chat('iMessage;+;unrelated', unread: true);
        expect(await tap(f, chat, tapped.guid!), isTrue);
        final cleared = await readChat(f, chat);
        expect(cleared.hasUnreadMessage, isFalse);
        expect((await readChat(f, other)).hasUnreadMessage, isTrue);
        await addIncoming(cleared, sender, t0 + 1000, appleOrigin: chat.guid);
        expect((await readChat(f, chat)).hasUnreadMessage, isTrue);
        // Same fields as the earlier successful acknowledgment, as for work redelivery.
        await tap(f, chat, tapped.guid!);
        expect((await readChat(f, chat)).hasUnreadMessage, isTrue, reason: 'replay must not repeat a chat-wide read');
      },
    );

    test('stale action on a merged conversation leaves the newer Apple-copy message unread', () async {
      final f = fixture();
      final (chat: chat, sender: sender, tapped: tapped) = await seed(f, unread: false);
      final copy = await f.chat('SMS;-;fixture@example.test', handles: [sender], identifier: 'fixture@example.test');
      expect((await f.store.shownChatByGuid(copy.guid))?.id, chat.id);
      // The incoming handler normally resolves the canonical chat before adding.
      await addIncoming(chat, sender, t0 + 1000, appleOrigin: copy.guid);
      final before = await readChat(f, chat);
      final filed = (await f.db.select('SELECT chat_id, apple_chat_guid FROM messages WHERE guid = ?', [
        'incoming',
      ])).single;
      expect(filed, {'chat_id': chat.id, 'apple_chat_guid': copy.guid});
      expect(before.hasUnreadMessage, isTrue);
      expect(before.dbLatestMessage.target?.guid, 'incoming');
      await tap(f, chat, tapped.guid!);
      expect((await readChat(f, chat)).hasUnreadMessage, isTrue);
    });

    test('current action accepts a message filed under the canonical chat with a different Apple origin', () async {
      final f = fixture();
      final (chat: chat, sender: sender, tapped: _) = await seed(f, unread: false);
      final copy = await f.chat('SMS;-;fixture@example.test', handles: [sender], identifier: 'fixture@example.test');
      expect((await f.store.shownChatByGuid(copy.guid))?.id, chat.id);
      await addIncoming(chat, sender, t0 + 1000, appleOrigin: copy.guid);
      expect((await readChat(f, chat)).hasUnreadMessage, isTrue);
      expect(await tap(f, chat, 'incoming'), isTrue);
      expect((await readChat(f, chat)).hasUnreadMessage, isFalse);
    });

    test('an existing message owned by a different conversation does not authorize clearing unread', () async {
      final f = fixture();
      final (chat: chat, sender: sender, tapped: _) = await seed(f);
      final other = await f.chat('iMessage;+;unrelated', unread: true);
      final foreign = await f.message('foreign', other, t0, from: sender, appleChatGuid: other.guid);
      await tap(f, chat, foreign.guid!);
      expect((await readChat(f, chat)).hasUnreadMessage, isTrue);
      expect((await readChat(f, other)).hasUnreadMessage, isTrue);
    });

    for (final guid in <String?>[null, 'missing-message']) {
      test('unproven notification target (${guid ?? "legacy payload"}) leaves unread alone', () async {
        final f = fixture();
        final data = await seed(f);
        await tap(f, data.chat, guid);
        expect((await readChat(f, data.chat)).hasUnreadMessage, isTrue);
      });
    }

    test('a later transcript status row is protected even when the listing pointer still matches', () async {
      final f = fixture();
      final (chat: chat, sender: sender, tapped: tapped) = await seed(f, unread: false);
      await addIncoming(chat, sender, t0 + 1000, appleOrigin: chat.guid, itemType: 4);
      final before = await readChat(f, chat);
      expect(before.hasUnreadMessage, isTrue);
      expect(
        before.dbLatestMessage.target?.guid,
        tapped.guid,
        reason: 'listing-pointer equality alone is not proof of no newer unread-generating event',
      );
      await tap(f, chat, tapped.guid!);
      expect((await readChat(f, chat)).hasUnreadMessage, isTrue);
    });

    test('an arrival staged in an already-held writer transaction stays unread', () async {
      final f = fixture();
      final (chat: chat, sender: sender, tapped: tapped) = await seed(f, unread: false);
      final entered = Completer<void>();
      final release = Completer<void>();
      final writer = f.db.write((tx) async {
        // Staged state in a real writer transaction; not an incoming callback or
        // a cross-isolate SQLite-lock stress test.
        await f.message('contending', chat, t0 + 1000, from: sender, appleChatGuid: chat.guid);
        await tx.execute('UPDATE chats SET has_unread_message = 1 WHERE id = ?', [chat.id]);
        entered.complete();
        await release.future;
      });
      // If the fixture fails before the barrier, surface that error rather than hanging.
      await Future.any([entered.future, writer]);
      final action = tap(f, chat, tapped.guid!);
      try {
        await Future<void>.delayed(Duration.zero);
      } finally {
        release.complete();
      }
      await writer;
      await action;
      final finalChat = await readChat(f, chat);
      expect(finalChat.dbLatestMessage.target?.guid, 'contending');
      expect(finalChat.hasUnreadMessage, isTrue, reason: 'writer committed a newer unread before action completed');
    });
  });
}
