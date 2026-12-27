import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/actions/send_message_actions.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:get_it/get_it.dart';

/// Interface layer for outgoing HTTP sends.
///
/// Routes each call through [GlobalIsolate] when on the main thread so that
/// in-flight sends survive the app being backgrounded.  When already running
/// inside the isolate, calls the action directly.
class SendMessageInterface {
  /// Hints that let the server find [chat] when the Mac doesn't know its GUID.
  /// An intentional provisional group is the only multi-participant target that
  /// may ask the helper to create a group.
  static Map<String, dynamic> chatLookup(Chat chat) {
    final addresses = Chat.peopleIn(chat.handles.isEmpty ? chat.participants : chat.handles).map((h) => h.address).toList();
    final createGroup = chat.guid.startsWith('new-group;-;') && addresses.length > 1;
    return {
      if (chat.groupId?.isNotEmpty ?? false) 'groupId': chat.groupId,
      if ((chat.guid.contains(';-;') && addresses.length == 1) || createGroup) 'participants': addresses,
      'service': chat.service.method,
      if (createGroup) 'createGroup': true,
    };
  }

  /// Sends a text message and returns the decoded server response body.
  static Future<Map<String, dynamic>> sendTextMessage({
    required String chatGuid,
    required String tempGuid,
    required String message,
    String? method,
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? ddScan,
    Map<String, dynamic>? chatLookup,
    NotificationReply? durableReply,
  }) async {
    final data = {
      'chatGuid': chatGuid,
      'tempGuid': tempGuid,
      'message': message,
      if (durableReply != null) 'durableReply': durableReply.toWire(),
      'method': method,
      'effectId': effectId,
      'subject': subject,
      'selectedMessageGuid': selectedMessageGuid,
      'partIndex': partIndex,
      'ddScan': ddScan,
      'chatLookup': chatLookup,
    };
    if (isIsolate) {
      return await SendMessageActions.sendTextMessage(data);
    }
    return await GetIt.I<GlobalIsolate>().send<Map<String, dynamic>>(IsolateRequestType.sendTextMessage, input: data);
  }

  /// Sends a tapback and returns the decoded server response body.
  static Future<Map<String, dynamic>> sendTapback({
    required String chatGuid,
    required String selectedMessageText,
    required String selectedMessageGuid,
    required String reaction,
    int? partIndex,
    Map<String, dynamic>? chatLookup,
  }) async {
    final data = {
      'chatGuid': chatGuid,
      'selectedMessageText': selectedMessageText,
      'selectedMessageGuid': selectedMessageGuid,
      'reaction': reaction,
      'partIndex': partIndex,
      'chatLookup': chatLookup,
    };
    if (isIsolate) {
      return await SendMessageActions.sendTapback(data);
    }
    return await GetIt.I<GlobalIsolate>().send<Map<String, dynamic>>(IsolateRequestType.sendTapback, input: data);
  }

  /// Sends a multipart (mention / mixed-content) message and returns the decoded
  /// server response body.
  static Future<Map<String, dynamic>> sendMultipartMessage({
    required String chatGuid,
    required String tempGuid,
    required List<Map<String, dynamic>> parts,
    List<Map<String, dynamic>> attachments = const [],
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? ddScan,
    Map<String, dynamic>? chatLookup,
  }) async {
    final data = {
      'chatGuid': chatGuid,
      'tempGuid': tempGuid,
      'parts': parts,
      'attachments': attachments,
      'effectId': effectId,
      'subject': subject,
      'selectedMessageGuid': selectedMessageGuid,
      'partIndex': partIndex,
      'ddScan': ddScan,
      'chatLookup': chatLookup,
    };
    if (isIsolate) {
      return await SendMessageActions.sendMultipartMessage(data);
    }
    return await GetIt.I<GlobalIsolate>()
        .send<Map<String, dynamic>>(IsolateRequestType.sendMultipartMessage, input: data);
  }

  static Future<void> cancelAttachmentMessage(String tempGuid) async {
    final data = {'tempGuid': tempGuid};
    if (isIsolate) {
      await SendMessageActions.cancelAttachmentMessage(data);
      return;
    }
    await GetIt.I<GlobalIsolate>().send<dynamic>(IsolateRequestType.cancelAttachmentMessage, input: data);
  }

  /// Sends an attachment and returns the decoded server response body.
  ///
  /// The isolate reads [filePath] from disk and constructs the multipart form
  /// locally. Upload progress and exact-parent cancellation use isolate events/actions.
  static Future<Map<String, dynamic>> sendAttachmentMessage({
    required String chatGuid,
    required String tempGuid,
    required String filePath,
    required String fileName,
    required int fileSize,
    String? method,
    String? effectId,
    String? subject,
    String? selectedMessageGuid,
    int? partIndex,
    bool? isAudioMessage,
    Map<String, dynamic>? chatLookup,
  }) async {
    final data = {
      'chatGuid': chatGuid,
      'tempGuid': tempGuid,
      'filePath': filePath,
      'fileName': fileName,
      'fileSize': fileSize,
      'method': method,
      'effectId': effectId,
      'subject': subject,
      'selectedMessageGuid': selectedMessageGuid,
      'partIndex': partIndex,
      'isAudioMessage': isAudioMessage ?? false,
      'chatLookup': chatLookup,
    };
    if (isIsolate) {
      return await SendMessageActions.sendAttachmentMessage(data);
    }
    return await GetIt.I<GlobalIsolate>()
        .send<Map<String, dynamic>>(IsolateRequestType.sendAttachmentMessage, input: data);
  }
}
