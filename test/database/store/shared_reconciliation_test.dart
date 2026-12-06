import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/sqlite/sync_batch_writer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'store_fixture.dart';

void main() {
  storeTests((fixture) {
    for (final path in ['save', 'replace', 'upsert', 'syncMessages', 'bulkSyncData']) {
      Future<void> write(Chat chat, Message incoming) async {
        final f = fixture();
        switch (path) {
          case 'save':
            await f.store.saveMessage(incoming, chat: chat, updateIsBookmarked: false);
          case 'replace':
            await f.store.replaceMessage(incoming.guid, incoming);
          case 'upsert':
            incoming.chat.target = chat;
            await f.db.write((tx) => MessageRepo(tx).upsert(tx, [incoming]));
          case 'syncMessages':
            await f.store.syncMessages(chat, [incoming]);
          case 'bulkSyncData':
            await SqliteSyncBatch.bulkSyncData(f.db, {
              'chatData': {'guid': chat.guid, 'participants': <dynamic>[]},
              'messagesData': [incoming.toMap()],
            });
        }
      }
      test('$path independent newer edit and weaker status', () async {
        final f = fixture();
        final chat = await f.chat('iMessage;-;reconcile');
        await f.message('real', chat, t0, edit: (m) {
          m.error = 4;
          m.text = 'old';
          m.dateEdited = ms(t0 + 100);
        });
        await write(chat, Message(guid: 'real', isFromMe: true, isSent: true,
            text: 'new', dateCreated: ms(t0), dateEdited: ms(t0 + 200)));
        final accepted = (await f.store.messageByGuid('real'))!;
        expect(accepted.text, 'new');
        expect(accepted.dateEdited, ms(t0 + 200));
        expect(accepted.sendStatus, MessageSendStatus.failed);
      });
      test('$path delivered rejects stale error and old edit', () async {
        final f = fixture();
        final chat = await f.chat('iMessage;-;reconcile');
        await f.message('real', chat, t0, edit: (m) {
          m.isDelivered = true;
          m.text = 'new';
          m.dateEdited = ms(t0 + 200);
        });
        await write(chat, Message(guid: 'real', isFromMe: true, error: 4,
            text: 'old', dateCreated: ms(t0), dateEdited: ms(t0 + 100)));
        final accepted = (await f.store.messageByGuid('real'))!;
        expect(accepted.text, 'new');
        expect(accepted.dateEdited, ms(t0 + 200));
        expect(accepted.sendStatus, MessageSendStatus.delivered);
        expect(accepted.error, 0);
      });
      test('$path tied partial content uses incoming supplied text', () async {
        final f = fixture();
        final chat = await f.chat('iMessage;-;reconcile');
        await f.message('real', chat, t0, edit: (m) {
          m.text = 'trimmed';
          m.dateEdited = ms(t0 + 100);
        });
        await write(chat, Message(guid: 'real', isFromMe: true,
            text: 'full', dateCreated: ms(t0), dateEdited: ms(t0 + 100)));
        expect((await f.store.messageByGuid('real'))!.text, 'full');
      });
      test('$path pending advances to sent and missing evidence retains it', () async {
        final f = fixture();
        final chat = await f.chat('iMessage;-;reconcile');
        await f.message('real', chat, t0, edit: (m) => m.isSent = false);
        await write(chat, Message(guid: 'real', isFromMe: true, isSent: true, dateCreated: ms(t0)));
        expect((await f.store.messageByGuid('real'))!.isSent, true);
        await write(chat, Message(guid: 'real', isFromMe: true, dateCreated: ms(t0)));
        expect((await f.store.messageByGuid('real'))!.isSent, true);
      });
    }
  });
}
