import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/store/message_local_patch.dart';
import 'package:bluebubbles/services/backend/accepted_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'store_fixture.dart';

// A real independent isolate/connection. Its stale Message is retained before
// the parent accepts an edit. No GlobalIsolate fake or shared Db is involved.
Future<void> _worker((SendPort, String) args) async {
  final (reply, path) = args;
  final db = Db.file(File(path));
  final store = MessagingStore(db);
  final commands = ReceivePort();
  try {
    final stale = (await store.messageByGuid('race'))!;
    reply.send(commands.sendPort);
    await for (final command in commands) {
      if (command == 'stop') break;
      if (command == 'patch') {
        await store.patchLocalMessage(stale.guid!, const MessageLocalPatch.metadata(set: {'previewImageMd5': 'hash'}));
        await store.patchLocalMessage(stale.guid!, const MessageLocalPatch.bookmark(true));
        await store.patchLocalMessage(stale.guid!, MessageLocalPatch.played(ms(t0 + 500)));
      } else {
        // Serialization drops the relation, reproducing the ordinary-save seam.
        await store.saveMessage(Message.fromMap(stale.toMap()), updateIsBookmarked: false);
      }
      reply.send('done');
    }
  } catch (e, st) {
    reply.send('$e\n$st');
  } finally {
    await db.close();
    commands.close();
    reply.send('closed');
  }
}

void main() {
  for (final patchFirst in [false, true]) {
    test('independent stale local writer and accepted edit patchFirst=$patchFirst', () async {
      final dir = await Directory.systemTemp.createTemp('bb_local_isolate_');
      final f = SqliteFixture();
      await f.db.close();
      f.db = Db.file(File('${dir.path}/test.db'));
      MessagingStore.use(f.store);
      final replies = ReceivePort();
      final events = StreamIterator(replies);
      Isolate? worker;
      try {
        final chat = await f.chat('iMessage;-;isolate');
        await f.message('race', chat, t0, appleChatGuid: chat.guid, edit: (m) => m.metadata = {'sibling': 1});
        worker = await Isolate.spawn(_worker, (replies.sendPort, '${dir.path}/test.db'));
        expect(await events.moveNext(), true);
        final commands = events.current as SendPort;
        Future<void> patch() async {
          commands.send('patch');
          expect(await events.moveNext(), true);
          expect(events.current, 'done');
        }

        Future<void> accept() => reconcileAcceptedMessage(
          chat,
          'race',
          Message(
            guid: 'race',
            text: 'accepted edit',
            dateCreated: ms(t0),
            dateEdited: ms(t0 + 100),
            dateDelivered: ms(t0 + 200),
            isFromMe: true,
            metadata: {'sibling': 2},
          ),
        );
        if (patchFirst) {
          await patch();
          await accept();
        } else {
          await accept();
          await patch();
        }
        final saved = (await f.store.messageByGuid('race'))!;
        expect(saved.text, 'accepted edit');
        expect(saved.dateDelivered, ms(t0 + 200));
        expect(saved.metadata, {'sibling': 2, 'previewImageMd5': 'hash'});
        expect(saved.isBookmarked, true);
        expect(saved.datePlayed, ms(t0 + 500));
        expect(saved.chat.targetId, chat.id);
        commands.send('save');
        expect(await events.moveNext(), true);
        expect(events.current, 'done');
        expect((await f.store.messageByGuid('race'))!.chat.targetId, chat.id);
        commands.send('stop');
        expect(await events.moveNext(), true);
        expect(events.current, 'closed');
      } finally {
        worker?.kill(priority: Isolate.immediate);
        await events.cancel();
        await f.db.close();
        MessagingStore.use(null);
        await dir.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(seconds: 30)));
  }

  storeTests((fixture) {
    test('hard chat deletion unlinks unlisted messages; ordinary saves do not recover them', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;deleted');
      final removed = await f.message('removed', chat, t0, appleChatGuid: chat.guid);
      await f.message('survivor', chat, t0 + 1, appleChatGuid: chat.guid);
      final fks = await f.db.select('PRAGMA foreign_key_list(messages)');
      expect(fks.any((fk) => fk['from'] == 'chat_id' && fk['on_delete'] == 'SET NULL'), true);
      await f.store.deleteChat(chat.id!, [removed.id!], []);
      expect(await f.store.messageByGuid('removed'), isNull);
      final survivor = (await f.store.messageByGuid('survivor'))!;
      expect(survivor.chat.hasValue, false);
      expect(survivor.appleChatGuid, chat.guid);
      await f.store.saveMessage(Message.fromMap(survivor.toMap()), updateIsBookmarked: false);
      expect((await f.store.messageByGuid('survivor'))!.chat.hasValue, false);
    });
  });
}
