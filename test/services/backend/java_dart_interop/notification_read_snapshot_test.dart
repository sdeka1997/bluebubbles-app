import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/env.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../database/store/store_fixture.dart';

void main() {
  storeTests((fixture) {
    setUp(() {
      if (!Database.initComplete.isCompleted) Database.initComplete.complete();
      isIsolateOverride = true;
    });
    tearDown(() => isIsolateOverride = false);
    Future<({Chat chat, NotificationReadSnapshot snapshot})> prepare() async {
      final chat = await fixture().chat('iMessage;+;snapshot-owner');
      await fixture().store.addMessageToChat(
        Message(guid: 'presented', dateCreated: ms(t0), isFromMe: false, appleChatGuid: chat.guid),
        [],
        chat,
        Message(dateCreated: ms(0)),
        checkForMessageText: true,
        liveOriginGuid: chat.guid,
      );
      // A prior independent unread intent removed the old admission.
      chat.hasUnreadMessage = true;
      await chat.saveAsync(updateHasUnreadMessage: true);
      expect(await fixture().store.currentLiveUnreadArrival(chat.guid), isNull);
      final snapshot = (await fixture().store.snapshotNotificationRead(chat.guid, 'presented'))!;
      return (chat: chat, snapshot: snapshot);
    }

    test('independent unread snapshot consumes without manufacturing a live admission', () async {
      final (:chat, :snapshot) = await prepare();
      expect(await fixture().store.consumeNotificationRead(snapshot), chat.guid);
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isFalse);
      expect(await fixture().db.select('SELECT * FROM live_unread_arrivals'), isEmpty);
    });

    test('a later same-bit unread intent invalidates the snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      await chat.saveAsync(updateHasUnreadMessage: true);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
    });

    test('a newer incoming message remains unread after an old snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.addMessageToChat(
        Message(guid: 'newer', dateCreated: ms(t0 + 1), isFromMe: false, appleChatGuid: chat.guid),
        [],
        chat,
        Message(dateCreated: ms(0)),
        checkForMessageText: true,
        liveOriginGuid: chat.guid,
      );
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
      expect((await fixture().store.currentLiveUnreadArrival(chat.guid))?.messageGuid, 'newer');
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
    });

    test('ordinary metadata writes do not invalidate unread intent', () async {
      final (:chat, :snapshot) = await prepare();
      chat.isArchived = true;
      await chat.saveAsync(updateIsArchived: true);
      expect(await fixture().store.consumeNotificationRead(snapshot), chat.guid);
    });

    test('messaging reset clears revision metadata and cannot revive an old snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.clearMessagingData();
      expect(await fixture().db.select('SELECT * FROM unread_state_revisions'), isEmpty);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
      final recreated = await fixture().chat(chat.guid, unread: true);
      await fixture().message('presented', recreated, t0, handleId: 1, appleChatGuid: chat.guid);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
    });

    test('read then unread ABA cannot resurrect an old snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.markChatsRead([chat.id!]);
      await chat.saveAsync(updateHasUnreadMessage: true);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
    });

    test('confirmed server read arriving before response acknowledges without rewriting state', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.applyTimestampedAppleRead(chat.guid, ms(t0 + 100));
      final before = await fixture().db.select('SELECT * FROM unread_state_revisions');
      expect(await fixture().store.consumeNotificationRead(snapshot), chat.guid);
      expect(await fixture().db.select('SELECT * FROM unread_state_revisions'), before);
    });

    for (final soft in [false, true]) {
      test('presented message deletion rejects snapshot: soft=$soft', () async {
        final (:chat, :snapshot) = await prepare();
        if (soft) {
          await fixture().store.softDeleteMessage('presented');
        } else {
          await fixture().store.deleteMessage('presented');
        }
        expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
        expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
      });
    }

    test('deleting and recreating a message GUID does not revive its snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.deleteMessage('presented');
      await fixture().message('presented', chat, t0, handleId: 1, appleChatGuid: chat.guid);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
    });

    test('owner deletion and restoration invalidates snapshot even with unread restored', () async {
      final (:chat, :snapshot) = await prepare();
      await fixture().store.softDeleteChat(chat.guid);
      await fixture().store.unDeleteChat(chat.guid);
      await chat.saveAsync(updateHasUnreadMessage: true);
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
    });

    test('group membership change fences the captured server target list', () async {
      final (:chat, :snapshot) = await prepare();
      final copy = await fixture().chat('SMS;+;new-copy');
      final key = (await fixture().store.chatByGuid(chat.guid))!.threadKey;
      expect(key, isNotNull);
      await fixture().db.write((tx) => tx.execute('UPDATE chats SET thread_key = ? WHERE id = ?', [key, copy.id]));
      expect(await fixture().store.consumeNotificationRead(snapshot), isNull);
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
    });

    test('failed consumption rolls back unread, revisions and admission retirement', () async {
      final (:chat, :snapshot) = await prepare();
      final before = await fixture().db.select('SELECT * FROM unread_state_revisions');
      await fixture().db.write(
        (tx) => tx.execute(
          'CREATE TRIGGER reject_snapshot '
          'BEFORE UPDATE OF has_unread_message ON chats BEGIN SELECT RAISE(ABORT, \'reject snapshot\'); END',
        ),
      );
      await expectLater(fixture().store.consumeNotificationRead(snapshot), throwsA(anything));
      expect((await fixture().store.chatByGuid(chat.guid))!.hasUnreadMessage, isTrue);
      expect(await fixture().db.select('SELECT * FROM unread_state_revisions'), before);
    });

    test('foreign or outgoing presented identity cannot authorize a current unread snapshot', () async {
      final (:chat, :snapshot) = await prepare();
      final other = await fixture().chat('iMessage;+;foreign');
      expect(await fixture().store.snapshotNotificationRead(other.guid, 'presented'), isNull);
      await fixture().message('outgoing', chat, t0 + 1, appleChatGuid: chat.guid);
      expect(await fixture().store.snapshotNotificationRead(chat.guid, 'outgoing'), isNull);
      expect(await fixture().store.consumeNotificationRead(snapshot), chat.guid);
    });
  });

  test('schema14 migration preserves data and epochs survive file reopen and partial DDL retry', () async {
    final directory = Directory.systemTemp.createTempSync('notification-read-migration-');
    final file = File('${directory.path}/synthetic.sqlite');
    var db = Db.file(file);
    await db.write((tx) => tx.insert('chats', {'guid': 'legacy-unread', 'has_unread_message': 1}));
    // All other schema14 tables remain exact; remove only additive schema15 DDL.
    for (final name in [
      'chats_unread_revision_insert',
      'chats_unread_revision_delete',
      'chats_unread_revision_update',
    ]) {
      await db.write((tx) => tx.execute('DROP TRIGGER $name'));
    }
    await db.write((tx) => tx.execute('DROP TABLE unread_state_revisions'));
    await db.database.customStatement('PRAGMA user_version = 14');
    await db.close();
    db = Db.file(file);
    expect((await db.select('PRAGMA user_version')).single['user_version'], 15);
    expect((await db.select('SELECT has_unread_message FROM chats')).single['has_unread_message'], 1);
    expect(await db.select('SELECT * FROM live_unread_arrivals'), isEmpty);
    await db.write((tx) => tx.execute('UPDATE chats SET has_unread_message = 0'));
    final revisions = await db.select('SELECT * FROM unread_state_revisions');
    expect(revisions, hasLength(1));
    await db.database.customStatement('PRAGMA user_version = 14');
    await db.close();
    db = Db.file(file);
    expect((await db.select('PRAGMA user_version')).single['user_version'], 15);
    expect(await db.select('SELECT * FROM unread_state_revisions'), revisions);
    await db.close();
  });
}
