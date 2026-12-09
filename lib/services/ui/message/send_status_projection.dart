import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:get_it/get_it.dart';

/// Update only receipt fields in owners that already exist. Never allocate a
/// conversation or change its on-disk/latest-message pointer.
void projectRefreshedSendStatus(String chatGuid, Message message) {
  maybeFindMessagesSvc(chatGuid)?.applyRefreshedSendStatus(message);
  final tile = GetIt.I.isRegistered<ChatsService>() ? ChatsSvc.getChatState(chatGuid) : null;
  final latest = tile?.latestMessage.value;
  if (latest != null && latest.applyRefreshedSendStatus(message)) {
    tile!.updateLatestMessageStatusInternal(latest.indicatorToShow);
  }
}
