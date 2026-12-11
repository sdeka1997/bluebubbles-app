import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

/// Finds the Apple chat a message in [thread] goes out on.
class SendTargetResolver {
  static const _tag = 'SendTarget';

  /// [anchorGuid] is the message a tapback or reply points at; those go to
  /// the Apple chat that message is in, which is where Messages looks for it.
  /// Anchored sends must stop if that exact original is no longer available.
  static Future<Chat> resolve(Chat thread, {String? anchorGuid}) async {
    if (anchorGuid != null) {
      if (!kIsWeb) {
        final context = await MessagingStore.current.sendTargetContext(thread, anchorGuid: anchorGuid);
        final filing = context.copies.firstWhereOrNull((c) => c.guid == context.anchorChatGuid);
        if (filing != null) return filing;
      }
      throw StateError('The original message is not available in this conversation.');
    }
    if (kIsWeb) return thread;
    try {
      final context = await MessagingStore.current.sendTargetContext(thread);
      final copies = context.copies;
      // A chat GUID identifies the conversation record to start from, not
      // the transport Messages will use. Do not rank GUIDs by service.
      return copies.firstWhereOrNull((chat) => chat.guid == context.latestChatGuid) ?? thread;
    } catch (e, s) {
      Logger.warn('Could not pick a send target for ${thread.guid}', error: e, trace: s, tag: _tag);
      return thread;
    }
  }

  /// The 1:1 iMessage chat for [address], before the Mac has made it.
  @visibleForTesting
  static Chat newIMessageChat(String address) => Chat.fromMap({
    'guid': 'iMessage;-;$address',
    'chatIdentifier': address,
    'serviceName': 'iMessage',
    'style': 45,
    'participants': [
      {'address': address},
    ],
  });
}
