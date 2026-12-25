import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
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

  /// A provisional 1:1 chat for [address], before the Mac has made it.
  static Chat newDirectChat(String address, ChatServiceType service) {
    final method = service.method;
    return Chat.fromMap({
      'guid': '$method;-;$address',
      'chatIdentifier': address,
      'serviceName': method,
      'style': 45,
      'participants': [
        {'address': address, 'service': method},
      ],
    });
  }

  /// A provisional group for an intentional attachment-only first send.
  static Chat newGroupChat(List<String> addresses, ChatServiceType service) {
    if (addresses.length < 2) throw ArgumentError.value(addresses, 'addresses', 'A group needs at least two recipients');
    final method = service.method;
    return Chat.fromMap({
      'guid': 'new-group;-;${addresses.join('|')}',
      'chatIdentifier': addresses.join('|'),
      'serviceName': method,
      'style': 43,
      'participants': [
        for (final address in addresses) {'address': address, 'service': method},
      ],
    });
  }
}
