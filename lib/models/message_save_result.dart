import 'package:flutter/foundation.dart';
import 'package:bluebubbles/database/models.dart';

@immutable
class MessageSaveResult {
  final Message message;
  final bool isNewer;

  /// Only a committed, qualifying live unread admission has a generation.
  final String? unreadGeneration;

  // Another writer may have inserted the GUID before the live writer locked.
  final bool alreadyStored;

  /// The exact SQLite owner accepted with a live message, not ingress hydration.
  final Chat? liveOwner;

  const MessageSaveResult(
    this.message,
    this.isNewer, {
    this.unreadGeneration,
    this.alreadyStored = false,
    this.liveOwner,
  });
}
