import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/store/sqlite/sqlite_messaging_store.dart';

/// SendTargetResolver reads on SQLite repositories.
mixin SqliteSendTargetStore implements SendTargetStore, SqliteStorePart {
  @override
  Future<SendTargetContext> sendTargetContext(Chat thread, {String? anchorGuid}) {
    return db.snapshot((reader) async {
      final chats = ChatRepo(reader);
      // Do not trust a cached Chat to tell us whether the requested thread is still live.
      final requested = anchorGuid == null ? thread : await chats.byGuid(thread.guid);
      if (requested == null || (anchorGuid != null && requested.dateDeleted != null)) {
        return const SendTargetContext(copies: []);
      }
      final key = await chats.storedThreadKey(requested);
      final copies = key?.isNotEmpty ?? false
          ? await chats.threadCopies(key!)
          : <Chat>[];
      if (!copies.any((c) => c.guid == requested.guid)) copies.insert(0, requested);
      final messages = MessageRepo(reader);
      if (anchorGuid != null) {
        final original = anchorGuid.isEmpty || anchorGuid.startsWith('temp-') ? null : await messages.byGuid(anchorGuid);
        final ownerId = original?.chat.targetId;
        final filingGuid = original?.appleChatGuid;
        final hasLiveOwner = ownerId != null && copies.any((c) => c.id == ownerId);
        final hasLiveFiling = filingGuid != null && filingGuid.isNotEmpty && copies.any((c) => c.guid == filingGuid);
        return SendTargetContext(
          copies: copies,
          anchorChatGuid: original?.dateDeleted == null && hasLiveOwner && hasLiveFiling ? filingGuid : null,
        );
      }
      final latestChatGuid = await messages.latestSendFilingGuid(
          copies.map((c) => c.id).nonNulls.toList(), copies.map((c) => c.guid).toList());
      return SendTargetContext(copies: copies, latestChatGuid: latestChatGuid);
    });
  }
}
