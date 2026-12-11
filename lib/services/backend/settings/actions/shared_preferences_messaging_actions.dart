import 'package:bluebubbles/services/backend/settings/shared_preferences_service.dart';

class ReplyToMessageState {
  final String messageGuid;
  final int messagePart;

  const ReplyToMessageState({required this.messageGuid, required this.messagePart});
}

class SharedPreferencesMessagingActions {
  static const String _lastOpenedChatKey = 'lastOpenedChat';
  static const String _replyToMessagePrefix = 'replyToMessage';
  static const String _replyToMessagePartPrefix = 'replyToMessagePart';
  static const String _chatReadAtPrefix = 'chatReadAt';

  final SharedPreferencesService service;

  SharedPreferencesMessagingActions(this.service);

  String _replyMessageKey(String chatGuid) => '${_replyToMessagePrefix}_$chatGuid';

  String _replyMessagePartKey(String chatGuid) => '${_replyToMessagePartPrefix}_$chatGuid';

  String? getLastOpenedChat() => service.i.getString(_lastOpenedChatKey);

  Future<void> setLastOpenedChat(String chatGuid) async {
    await service.i.setString(_lastOpenedChatKey, chatGuid);
  }

  Future<void> clearLastOpenedChat() async {
    await service.i.remove(_lastOpenedChatKey);
  }

  Future<void> saveReplyToMessageState({
    required String chatGuid,
    String? messageGuid,
    int? messagePart,
  }) async {
    if (messageGuid != null && messagePart != null) {
      await service.i.setString(_replyMessageKey(chatGuid), messageGuid);
      await service.i.setInt(_replyMessagePartKey(chatGuid), messagePart);
      return;
    }

    await service.i.remove(_replyMessageKey(chatGuid));
    await service.i.remove(_replyMessagePartKey(chatGuid));
  }

  ReplyToMessageState? loadReplyToMessageState(String chatGuid) {
    final messageGuid = service.i.getString(_replyMessageKey(chatGuid));
    final messagePart = service.i.getInt(_replyMessagePartKey(chatGuid));

    if (messageGuid == null || messagePart == null) return null;
    return ReplyToMessageState(messageGuid: messageGuid, messagePart: messagePart);
  }

  /// When the server last reported [chatGuid] read. Kept in prefs rather than
  /// memory so the headless DartWorker engine and the app see the same value,
  /// and read past the per-engine cache, which never sees the other's writes.
  Future<DateTime?> getChatReadAt(String chatGuid) async {
    final millis = await service.uncached.getInt('${_chatReadAtPrefix}_$chatGuid');
    return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis);
  }

  Future<void> setChatReadAt(String chatGuid, DateTime at) async {
    await service.uncached.setInt('${_chatReadAtPrefix}_$chatGuid', at.millisecondsSinceEpoch);
  }
}
