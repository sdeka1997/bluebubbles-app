import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';

/// One acceptance rule for HTTP and incoming updates. Lookup, evidence merge,
/// temporary-row cleanup and hydrated readback share the existing write lock.
/// Store calls join Db.write's transaction zone; no isolate IPC is awaited here.
Future<Message> reconcileAcceptedMessage(Chat chat, String existingGuid, Message replacement) {
  final store = MessagingStore.current;
  return store.db.write((tx) async {
    final real = await store.messageByGuid(replacement.guid!);
    final temporary = await store.messageByGuid(existingGuid);
    if (real != null) {
      await store.replaceMessage(real.guid, replacement);
      if (temporary != null && temporary.guid != real.guid) {
        await store.deleteMessage(temporary.guid!);
      }
    } else if (temporary != null) {
      await store.replaceMessage(existingGuid, replacement);
    } else {
      await store.saveMessage(replacement, chat: chat, updateIsBookmarked: false);
    }
    return (await store.messageByGuid(replacement.guid!))!;
  });
}
