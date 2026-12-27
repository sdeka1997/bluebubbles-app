import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/interfaces/contact_v2_interface.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

class ChatActions {
  static Future<void> clearNotificationForChat(dynamic data) async {
    if (kIsDesktop || kIsWeb) return;
    final chatId = data['chatId'] as int;
    await MethodChannelSvc.actions.deleteNotification(notificationId: chatId, tag: NotificationsService.NEW_MESSAGE_TAG);
  }

  static Future<void> markAllChatsRead(dynamic data) async {
    final chatIds = (data['chatIds'] as List).cast<int>();
    final shouldMarkOnServer = data['shouldMarkOnServer'] as bool;
    final chats = await MessagingStore.current.markChatsRead(chatIds);

    if (shouldMarkOnServer &&
        SettingsSvc.settings.enablePrivateAPI.value &&
        SettingsSvc.settings.privateMarkChatAsRead.value) {
      for (final chat in chats) {
        for (final guid in await MessagingStore.current.threadGuidsToMarkRead(chat.guid)) {
          await HttpSvc.chat.markRead(guid);
        }
      }
    }
  }

  static Future<bool> markChatReadOnServer(String chatGuid, {List<String>? capturedGuids}) async {
    if (!SettingsSvc.settings.enablePrivateAPI.value) return false;
    for (final guid in capturedGuids ?? await MessagingStore.current.threadGuidsToMarkRead(chatGuid)) {
      await HttpSvc.chat.markRead(guid);
    }
    return true;
  }

  static Future<void> markChatReadUnread(dynamic data) async {
    final chatGuid = data['chatGuid'] as String;
    final markAsRead = data['markAsRead'] as bool;
    final shouldMarkOnServer = data['shouldMarkOnServer'] as bool;
    if (shouldMarkOnServer && SettingsSvc.settings.enablePrivateAPI.value) {
      if (markAsRead) {
        await markChatReadOnServer(chatGuid);
      } else {
        for (final guid in await MessagingStore.current.threadGuidsToMarkRead(chatGuid)) {
          await HttpSvc.chat.markUnread(guid);
        }
      }
    }
  }

  static Future<void> startTyping(dynamic data) async => HttpSvc.chat.startTyping(data['chatGuid'] as String);

  static Future<void> stopTyping(dynamic data) async => HttpSvc.chat.stopTyping(data['chatGuid'] as String);

  static Future<int?> saveChat(dynamic data) async {
    return MessagingStore.current.saveChat(
      data['guid'] as String,
      Chat.fromMap(data['chatData'] as Map<String, dynamic>),
      (data['updateFlags'] as Map).cast<String, bool>(),
    );
  }

  static Future<void> deleteChat(dynamic data) => MessagingStore.current.deleteChat(
        data['chatId'] as int,
        (data['messageIds'] as List).cast<int>(),
        (data['handleIds'] as List? ?? []).cast<int>(),
      );

  static Future<void> softDeleteChat(dynamic data) {
    final chat = Chat.fromMap(data['chatData'] as Map<String, dynamic>);
    return MessagingStore.current.softDeleteChat(chat.guid);
  }

  static Future<void> unDeleteChat(dynamic data) {
    final chat = Chat.fromMap(data['chatData'] as Map<String, dynamic>);
    return MessagingStore.current.unDeleteChat(chat.guid);
  }

  static Future<Map<String, dynamic>> addMessageToChat(dynamic data) {
    final attachmentsData = ((data['attachmentsData'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .toList();
    final chatReadAtUs = data['chatReadAtUs'] as int?;
    return MessagingStore.current.addMessageToChat(
      Message.fromMap(data['messageData'] as Map<String, dynamic>),
      attachmentsData.map(Attachment.fromMap).toList(),
      Chat.fromMap(data['chatData'] as Map<String, dynamic>),
      Message.fromMap(data['latestMessageData'] as Map<String, dynamic>),
      checkForMessageText: data['checkForMessageText'] as bool,
      liveOriginGuid: data['liveOriginGuid'] as String?,
      chatReadAt: chatReadAtUs == null ? null : DateTime.fromMicrosecondsSinceEpoch(chatReadAtUs),
    );
  }

  static Future<Map<String, dynamic>> bulkSyncChats(dynamic data) async {
    final chatsData = (data['chatsData'] as List).cast<Map<String, dynamic>>();
    final inputChats = chatsData.map(Chat.fromMap).toList();
    final inputHandles = <String, Handle>{};

    for (final chat in inputChats) {
      if (chat.participants.isNotEmpty) {
        for (final participant in chat.participants) {
          inputHandles.putIfAbsent(participant.uniqueAddressAndService, () => participant);
        }
      } else if (chat.guid.contains(';-;')) {
        final address = chat.guid.split(';-;').lastOrNull;
        if (address != null) {
          final handle = await MessagingStore.current.handleByAddress(address);
          if (handle != null) inputHandles[handle.uniqueAddressAndService] = handle;
        }
      }
    }

    // Formatting can call platform code; it must stay outside Db.write.
    for (final handle in inputHandles.values) {
      await handle.updateFormattedAddress();
    }

    final result = await MessagingStore.current.bulkSyncChats(inputChats, inputHandles);
    final affectedHandleIds = <int>[];
    for (final handleId in result.brandNewHandleIds) {
      final handle = await MessagingStore.current.handleById(handleId);
      if (handle == null) continue;
      final contact = await ContactV2Interface.getContactByAddress(address: handle.address);
      if (contact == null) continue;
      await MessagingStore.current.linkContactToHandle(contact, handleId);
      affectedHandleIds.add(handleId);
      Logger.info(
        'Linked new handle ${handle.address} to contact ${contact.computedDisplayName}',
        tag: 'ChatActions',
      );
    }

    return {'chatIds': result.chatIds, 'affectedHandleIds': affectedHandleIds};
  }

  static Future<List<int>> getParticipantsAsync(dynamic data) =>
      MessagingStore.current.participantIds(data['chatId'] as int);

  static Future<void> clearTranscriptAsync(dynamic data) =>
      MessagingStore.current.clearTranscript(data['chatId'] as int);

  static Future<List<int>> getChatsAsync(dynamic data) => MessagingStore.current.chatPageIds(
        limit: data['limit'] as int? ?? 15,
        offset: data['offset'] as int? ?? 0,
        ids: (data['ids'] as List?)?.cast<int>() ?? const <int>[],
      );
}
