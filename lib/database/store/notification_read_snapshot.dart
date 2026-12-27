/// The persisted conversation state authorized by one validated active
/// notification action. This is not a reconstructed live-message admission.
class NotificationReadSnapshot {
  const NotificationReadSnapshot({
    required this.requestedChatGuid,
    required this.presentedMessageGuid,
    required this.messageId,
    required this.originGuid,
    required this.shownChatId,
    required this.shownChatGuid,
    required this.unread,
    required this.copies,
  });

  final String requestedChatGuid;
  final String presentedMessageGuid;
  final int messageId;
  final String originGuid;
  final int shownChatId;
  final String shownChatGuid;
  final bool unread;
  final List<({int id, String guid, String generation})> copies;
}
