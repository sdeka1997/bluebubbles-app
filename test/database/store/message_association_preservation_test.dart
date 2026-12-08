import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/services/backend/actions/message_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'store_fixture.dart';

void main() {
  storeTests((fixture) {
    test('serialized no-chat save preserves timeline filing for arbitrary rows', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;synthetic');
      for (final guid in ['preview', 'other-message']) {
        await f.message(guid, chat, t0, appleChatGuid: chat.guid);
        final before = (await f.store.messageByGuid(guid))!;
        expect(await MessageRepo(f.db).containsTimelineGuid(chat.id!, guid), true);
        final payload = before.toMap();
        expect(Message.fromMap(payload).chat.targetId, 0);
        await MessageActions.saveMessageAsync({'messageData': payload, 'chatData': null, 'updateIsBookmarked': false});
        final row = (await f.db.select('SELECT chat_id, apple_chat_guid FROM messages WHERE guid = ?', [guid])).single;
        expect(row['chat_id'], chat.id);
        expect(row['apple_chat_guid'], chat.guid);
        expect(await MessageRepo(f.db).containsTimelineGuid(chat.id!, guid), true);
      }
    });
    test('ordinary omission preserves an existing association without Apple provenance', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;legacy');
      await f.message('legacy', chat, t0);
      // Represent a legacy row for which origin is unknown, without asking the
      // filing triggers to infer an origin from an unrelated write.
      await f.db.write((tx) async {
        await tx.execute('DROP TRIGGER messages_file_update');
        await tx.execute('UPDATE messages SET apple_chat_guid = NULL WHERE guid = ?', ['legacy']);
      });
      await MessageActions.saveMessageAsync({
        'messageData': Message(guid: 'legacy', isFromMe: true).toMap(),
        'chatData': null,
        'updateIsBookmarked': false,
      });
      final row = (await f.db.select('SELECT chat_id, apple_chat_guid FROM messages WHERE guid = ?', [
        'legacy',
      ])).single;
      expect(row['chat_id'], chat.id);
      expect(row['apple_chat_guid'], isNull);
    });
    test('new unknown-origin message remains unlinked and unknown status', () async {
      final f = fixture();
      await MessageActions.saveMessageAsync({
        'messageData': Message(guid: 'unknown', isFromMe: true).toMap(),
        'chatData': null,
        'updateIsBookmarked': false,
      });
      final saved = (await f.store.messageByGuid('unknown'))!;
      expect(saved.chat.targetId, 0);
      expect(saved.appleChatGuid, isNull);
      expect(saved.isSent, isNull);
    });
    test('stale serialized save preserves accepted receipt and deleted state', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;receipt');
      await f.message('receipt', chat, t0, deleted: true, appleChatGuid: chat.guid);
      final stale = (await f.store.messageByGuid('receipt'))!.toMap();
      await f.store.replaceMessage(
        'receipt',
        Message(guid: 'receipt', isFromMe: true, isSent: true, dateDelivered: ms(t0 + 1000), dateRead: ms(t0 + 2000)),
      );
      await MessageActions.saveMessageAsync({'messageData': stale, 'chatData': null, 'updateIsBookmarked': false});
      final saved = (await f.store.messageByGuid('receipt'))!;
      expect(saved.chat.targetId, chat.id);
      expect(saved.isSent, true);
      expect(saved.dateDelivered, ms(t0 + 1000));
      expect(saved.dateRead, ms(t0 + 2000));
      expect(saved.dateDeleted, ms(t0 + 1));
      expect(await MessageRepo(f.db).containsTimelineGuid(chat.id!, 'receipt'), false);
    });
    test('positive controls replace and sparse bulk sync retain filing', () async {
      final f = fixture();
      final chat = await f.chat('iMessage;-;synthetic');
      await f.message('control', chat, t0, appleChatGuid: chat.guid);
      await f.store.replaceMessage('control', Message(guid: 'control', text: 'updated', isFromMe: true));
      expect(await MessageRepo(f.db).containsTimelineGuid(chat.id!, 'control'), true);
      await f.store.syncBatch({
        'messagesData': [
          {'guid': 'control', 'isFromMe': true, 'dateCreated': t0},
        ],
      });
      expect(await MessageRepo(f.db).containsTimelineGuid(chat.id!, 'control'), true);
    });
  });
}
