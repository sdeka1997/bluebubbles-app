import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:get_it/get_it.dart';

/// Reread accepted values after commit. Never replay a message as incoming.
Future<void> refreshCommittedHistory(CommittedHistoryRecovery result, {MessagingStore? store}) async {
  final source = store ?? MessagingStore.current;
  final chats = await Future.wait(result.affectedChatIds.map(source.chatById));
  final messages = await Future.wait(result.associations.map((row) => source.messageByGuid(row.guid)));
  for (final chat in chats.nonNulls) {
    final service = maybeFindMessagesSvc(chat.guid);
    if (service != null && !service.isClosed) {
      service.chat.dbLatestMessage.target = chat.dbLatestMessage.target;
      service.chat.latestMessage = chat.latestMessage;
      service.chat.dbOnlyLatestMessageDate = chat.dbOnlyLatestMessageDate;
      service.acceptRecoveredAssociations(messages.nonNulls.toList());
    }
    if (GetIt.I.isRegistered<ChatsService>()) {
      ChatsSvc.acceptRecoveredChat(chat);
    }
  }
}
