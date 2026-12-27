import 'dart:io';

import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/sqlite/sync_batch_writer.dart';
import 'package:bluebubbles/database/sqlite/app_database.dart';
import 'package:bluebubbles/database/sqlite/attachment_repo.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/extensions/extensions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' as raw;

import 'sqlite_seed.dart';
import 'sync_batch_test.dart' show chatMap, msgMap, person;

class _InterruptedSharedUpgrade extends AppDatabase {
  _InterruptedSharedUpgrade(File file) : super(NativeDatabase.opened(raw.sqlite3.open(file.path)));

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    if (statement == 'DROP TRIGGER IF EXISTS attachments_flag_insert') {
      throw StateError('forced migration interruption after link seeding');
    }
    await super.customStatement(statement, args);
  }
}

void main() {
  for (final olderArrivesLast in [true, false]) {
    test('shared native attachment links survive separate arrivals olderLast=$olderArrivesLast', () async {
      final db = Db.memory();
      addTearDown(db.close);
      final self = person('synthetic-self@example.test', rowId: 9);
      final chat = chatMap('iMessage;-;synthetic-self@example.test', [self]);
      final sent = msgMap('synthetic-sent', baseMs + 2000, chat: chat, attachments: ['shared-photo-a', 'shared-photo-b'])
        ..['text'] = '';
      final received = msgMap('synthetic-received', baseMs + 1000, chat: chat, from: self, handleId: 9,
          attachments: ['shared-photo-a', 'shared-photo-b'])..['text'] = '';
      for (final row in olderArrivesLast ? [sent, received] : [received, sent]) {
        await SqliteSyncBatch.bulkSyncData(db, {'messagesData': [row]});
      }
      final before = (await ChatRepo(db).byGuid(chat['guid'] as String))!;
      final sentBefore = (await MessageRepo(db).byGuid('synthetic-sent'))!;
      final receivedBefore = (await MessageRepo(db).byGuid('synthetic-received'))!;
      await SqliteSyncBatch.bulkSyncData(db, {'messagesData': [sent, received]});
      final after = (await ChatRepo(db).byGuid(chat['guid'] as String))!;
      expect(before.dbLatestMessage.target?.guid, 'synthetic-sent');
      expect(after.dbLatestMessage.target?.guid, 'synthetic-sent');
      expect(sentBefore.dbAttachments, hasLength(2), reason: 'another permanent Apple message cannot steal these links');
      expect(receivedBefore.dbAttachments, hasLength(2), reason: 'both legitimate Apple messages retain their links');
      expect(before.dbLatestMessage.target?.getNotificationText(), '2 Photos');
      expect(after.dbLatestMessage.target?.getNotificationText(), '2 Photos');
      expect((await MessageRepo(db).byGuid('synthetic-received'))!.dbAttachments, hasLength(2));
      expect((await db.select('SELECT count(*) AS n FROM attachments')).single['n'], 2);
      expect((await db.select('SELECT count(*) AS n FROM message_attachments')).single['n'], 4);
      expect(sentBefore.dbAttachments.every((a) => a.message.target?.guid == sentBefore.guid), isTrue);
      expect(receivedBefore.dbAttachments.every((a) => a.message.target?.guid == receivedBefore.guid), isTrue);
    });
  }

  Map<String, dynamic> sharedBatch({bool reverse = false}) {
    final self = person('synthetic-self@example.test', rowId: 9);
    final chat = chatMap('iMessage;-;synthetic-self@example.test', [self]);
    final sent = msgMap('shared-sent', baseMs + 2000, chat: chat, attachments: ['asset-a', 'asset-b'])..['text'] = '';
    final received = msgMap('shared-received', baseMs + 1000, chat: chat, from: self, handleId: 9,
        attachments: ['asset-a', 'asset-b'])..['text'] = '';
    return {'messagesData': reverse ? [received, sent] : [sent, received]};
  }

  for (final reverse in [false, true]) {
    test('a shared-asset batch is idempotent independent of row order reverse=$reverse', () async {
      final db = Db.memory();
      addTearDown(db.close);
      await SqliteSyncBatch.bulkSyncData(db, sharedBatch(reverse: reverse));
      final before = await db.select('SELECT * FROM message_attachments ORDER BY message_id, attachment_id');
      final assets = await db.select('SELECT id, guid FROM attachments ORDER BY id');
      await SqliteSyncBatch.bulkSyncData(db, sharedBatch(reverse: !reverse));
      expect(await db.select('SELECT * FROM message_attachments ORDER BY message_id, attachment_id'), before);
      expect(await db.select('SELECT id, guid FROM attachments ORDER BY id'), assets);
      for (final guid in ['shared-sent', 'shared-received']) {
        final m = (await MessageRepo(db).byGuid(guid))!;
        expect(m.dbAttachments, hasLength(2));
        expect(m.hasAttachments, isTrue);
        expect(m.dbAttachments.every((a) => a.message.target?.id == m.id), isTrue);
        expect(m.dbAttachments.every((a) => a.storedMessageIds!.length == 2), isTrue);
      }
    });
  }

  for (final deleted in ['shared-sent', 'shared-received']) {
    test('deleting $deleted keeps the other permanent message and shared assets', () async {
      final db = Db.memory();
      addTearDown(db.close);
      await SqliteSyncBatch.bulkSyncData(db, sharedBatch());
      await db.write((tx) => MessageRepo(tx).delete(tx, [deleted]));
      final surviving = deleted == 'shared-sent' ? 'shared-received' : 'shared-sent';
      final m = (await MessageRepo(db).byGuid(surviving))!;
      expect(m.dbAttachments, hasLength(2));
      expect(m.hasAttachments, isTrue);
      for (final guid in ['asset-a', 'asset-b']) {
        final a = (await AttachmentRepo(db).byGuid(guid))!;
        expect(a.storedMessageIds, {m.id});
        expect(a.message.target?.id, m.id);
      }
      await db.write((tx) => MessageRepo(tx).delete(tx, [surviving]));
      expect(await db.select('SELECT * FROM message_attachments'), isEmpty);
      expect((await db.select('SELECT count(*) AS n FROM attachments WHERE message_id IS NULL')).single['n'], 2);
      expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
    });
  }

  test('contextual metadata writes and global asset removal reach both linked parents', () async {
    final db = Db.memory();
    addTearDown(db.close);
    final store = MessagingStore(db);
    await SqliteSyncBatch.bulkSyncData(db, sharedBatch());
    final parent = (await store.messageByGuid('shared-received'))!;
    final asset = parent.dbAttachments.first
      ..mimeType = 'image/png'
      ..isDownloaded = true
      ..width = 10
      ..height = 20
      ..metadata = {'locallyProcessed': true};
    await store.saveAttachment(asset, message: parent);
    for (final guid in ['shared-sent', 'shared-received']) {
      final m = (await store.messageByGuid(guid))!;
      expect(m.dbAttachments, hasLength(2));
      expect(m.dbAttachments.firstWhere((a) => a.guid == asset.guid).mimeType, 'image/png');
    }
    final chat = parent.chat.target!;
    await store.addMessageToChat(
      Message(guid: 'live-shared-copy', text: '', dateCreated: at(baseMs + 3000),
          isFromMe: false, handleId: 9, originalROWID: 99, appleChatGuid: chat.guid),
      [Attachment.fromMap({'guid': asset.guid, 'mimeType': 'image/png', 'transferName': asset.transferName})],
      chat,
      (await store.messageByGuid('shared-sent'))!,
      checkForMessageText: true,
      liveOriginGuid: chat.guid,
    );
    final links = await db.select('SELECT * FROM message_attachments ORDER BY message_id, attachment_id');
    await db.write((tx) => AttachmentRepo(tx).upsert(tx, [Attachment(guid: asset.guid)]));
    expect(await db.select('SELECT * FROM message_attachments ORDER BY message_id, attachment_id'), links,
        reason: 'a metadata-only native update must preserve every known message association');
    for (final guid in ['shared-sent', 'shared-received', 'live-shared-copy']) {
      final stored = (await store.messageByGuid(guid))!.dbAttachments.firstWhere((a) => a.guid == asset.guid);
      expect(stored.isDownloaded, isTrue, reason: 'a native self-copy cannot erase local file availability');
      expect((stored.width, stored.height), (10, 20));
      expect(stored.metadata?['locallyProcessed'], isTrue);
    }
    await store.deleteAttachment('asset-a');
    expect((await store.messageByGuid('live-shared-copy'))!.dbAttachments, isEmpty);
    for (final guid in ['shared-sent', 'shared-received']) {
      expect((await store.messageByGuid(guid))!.dbAttachments.single.guid, 'asset-b');
    }
    await store.deleteAttachment('asset-b');
    for (final guid in ['shared-sent', 'shared-received']) {
      expect((await store.messageByGuid(guid))!.hasAttachments, isFalse);
    }
  });

  test('shared metadata witnesses every origin and gallery reads keep their requested chat context', () async {
    final db = Db.memory();
    addTearDown(db.close);
    final store = MessagingStore(db);
    await SqliteSyncBatch.bulkSyncData(db, sharedBatch());
    final other = chatMap('iMessage;-;synthetic-other@example.test', [person('synthetic-other@example.test', rowId: 10)]);
    await SqliteSyncBatch.bulkSyncData(db, {
      'messagesData': [msgMap('shared-other-context', baseMs + 3000, chat: other, attachments: ['asset-a'])..['text'] = ''],
    });
    final parent = (await store.messageByGuid('shared-other-context'))!;
    final original = (await store.messageByGuid('shared-sent'))!;
    final before = {for (final row in await db.select('SELECT guid, revision FROM native_origin_revisions'))
      row['guid'] as String: row['revision'] as int};
    final asset = parent.dbAttachments.single..width = 123;
    await store.saveAttachment(asset, message: parent);
    final after = {for (final row in await db.select('SELECT guid, revision FROM native_origin_revisions'))
      row['guid'] as String: row['revision'] as int};
    expect(after[parent.appleChatGuid]!, greaterThan(before[parent.appleChatGuid]!));
    expect(after[original.appleChatGuid]!, greaterThan(before[original.appleChatGuid]!));
    final gallery = await store.chatAttachments(parent.chat.targetId);
    expect(gallery, hasLength(1));
    expect(gallery.single.message.target?.guid, parent.guid);
    expect(gallery.single.storedMessageIds, hasLength(3));
    expect((await store.chatAttachments(original.chat.targetId)).map((a) => a.guid).toSet(), {'asset-a', 'asset-b'});
    expect(await store.storageAttachmentGuids(chatGuid: other['guid'] as String), {'asset-a'});
    await store.deleteMessage(parent.guid!);
    expect((await store.messageByGuid(original.guid!))!.dbAttachments, hasLength(2));
  });

  test('native evidence can relink retained orphan assets without replacing their identities', () async {
    final db = Db.memory();
    addTearDown(db.close);
    final store = MessagingStore(db);
    await SqliteSyncBatch.bulkSyncData(db, sharedBatch());
    final parent = (await store.messageByGuid('shared-sent'))!;
    final originalIds = {for (final a in parent.dbAttachments) a.guid!: a.id!};
    await db.write((tx) => MessageRepo(tx).delete(tx, ['shared-sent', 'shared-received']));
    expect(await store.findAttachmentId('asset-a'), isNull, reason: 'unlinked assets remain absent from public lookups');
    await store.saveMessage(Message(guid: 'native-restored-parent', dateCreated: at(baseMs + 3000)),
        chat: parent.chat.target, updateIsBookmarked: false);
    final restored = (await store.messageByGuid('native-restored-parent'))!;
    final id = await store.saveAttachment(Attachment(guid: 'asset-a', mimeType: 'image/jpeg'), message: restored);
    expect(id, originalIds['asset-a']);
    expect((await store.messageByGuid(restored.guid!))!.dbAttachments.single.storedMessageIds, {restored.id});
    await store.saveMessage(Message(guid: 'temp-restored-upload', dateCreated: at(baseMs + 4000)),
        chat: parent.chat.target, updateIsBookmarked: false);
    final temporary = (await store.messageByGuid('temp-restored-upload'))!;
    await store.saveAttachment(Attachment(guid: 'temp-restored-slot', mimeType: 'image/jpeg'), message: temporary);
    final promoted = await store.replaceAttachment('temp-restored-slot', Attachment(guid: 'asset-b', mimeType: 'image/jpeg'));
    expect(promoted, originalIds['asset-b']);
    expect((await store.messageByGuid(temporary.guid!))!.dbAttachments.single.storedMessageIds, {temporary.id});
    expect(await store.findAttachmentId('asset-b'), originalIds['asset-b']);
    expect(await store.findAttachmentId('temp-restored-slot'), isNull);
    expect((await db.select('SELECT count(*) AS n FROM attachments')).single['n'], 2);
    expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
  });

  test('file-backed v13 migration preserves known links and native replay restores missing ones', () async {
    final directory = Directory.systemTemp.createTempSync('shared-attachments-v14-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/bluebubbles.db');
    var db = Db.file(file);
    await SqliteSyncBatch.bulkSyncData(db, sharedBatch());
    final before = await db.select('SELECT id, guid FROM attachments ORDER BY id');
    await db.close();
    final legacy = raw.sqlite3.open(file.path);
    final triggers = legacy.select("SELECT name FROM sqlite_master WHERE type='trigger' AND sql LIKE '%message_attachments%'");
    for (final row in triggers) {
      final name = row['name'] as String;
      assert(RegExp(r'^\w+$').hasMatch(name));
      legacy.execute('DROP TRIGGER $name');
    }
    legacy.execute('DROP TABLE message_attachments');
    for (final trigger in attachmentFlagTriggers) {
      legacy.execute(trigger);
    }
    legacy.execute('PRAGMA user_version = 13');
    legacy.dispose();
    final interrupted = _InterruptedSharedUpgrade(file);
    await expectLater(interrupted.customSelect('PRAGMA user_version').get(), throwsStateError);
    await interrupted.close();
    final unchanged = raw.sqlite3.open(file.path);
    expect(unchanged.userVersion, 13);
    expect(unchanged.select("SELECT name FROM sqlite_master WHERE name = 'message_attachments'"), isEmpty,
        reason: 'an interrupted migration must roll back its table and seed together');
    expect(unchanged.select("SELECT name FROM sqlite_master WHERE name = 'attachments_flag_insert'"), hasLength(1));
    unchanged.dispose();
    db = Db.file(file);
    expect((await db.select('PRAGMA user_version')).single.values.single, 14);
    expect(await db.select('SELECT id, guid FROM attachments ORDER BY id'), before);
    expect((await db.select('SELECT count(*) AS n FROM message_attachments')).single['n'], 2,
        reason: 'migration must not invent links the v13 file already lost');
    await SqliteSyncBatch.bulkSyncData(db, sharedBatch(reverse: true));
    expect((await db.select('SELECT count(*) AS n FROM message_attachments')).single['n'], 4);
    await db.close();
    db = Db.file(file);
    try {
      for (final guid in ['shared-sent', 'shared-received']) {
        expect((await MessageRepo(db).byGuid(guid))!.getNotificationText(), '2 Photos');
      }
      expect((await db.select('PRAGMA integrity_check')).single.values.single, 'ok');
      expect(await db.select('PRAGMA foreign_key_check'), isEmpty);
      expect(await db.select('SELECT id, guid FROM attachments ORDER BY id'), before);
    } finally {
      await db.close();
    }
  });
}
