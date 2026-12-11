import 'package:dio/dio.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'package:bluebubbles/services/services.dart';

/// Isolate-dispatchable actions for sending messages via HTTP.
///
/// Each method accepts `Map<String, dynamic>` (as required by [IsolateAction])
/// and returns the decoded server response body so the main isolate can
/// hydrate a [Message] via `Message.fromMap(result['data'])`.
///
class SendMessageActions {
  static Future<Map<String, dynamic>> _readConfirmation(Future<Response> Function() send) async {
    const unreadable = SendTransportFailure('The server returned an unreadable send confirmation.');
    final Response response;
    try {
      response = await send();
    } on DioException catch (error) {
      // Dio can reject invalid JSON before it has a decoded Response. Do not
      // retry an upload or text send just because decoding its reply failed.
      if (error.type == DioExceptionType.unknown && error.error is FormatException) throw unreadable;
      rethrow;
    }
    final body = response.data;
    if (body is! Map<String, dynamic>) throw unreadable;
    final message = body['data'];
    if (message is! Map<String, dynamic> || message['guid'] is! String || (message['guid'] as String).isEmpty) {
      throw unreadable;
    }
    return body;
  }

  /// Sends a text message via HTTP.
  static Future<Map<String, dynamic>> sendTextMessage(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final chatGuid = map['chatGuid'] as String;
    final tempGuid = map['tempGuid'] as String;
    final message = map['message'] as String;
    final method = map['method'] as String?;
    final effectId = map['effectId'] as String?;
    final subject = map['subject'] as String?;
    final selectedMessageGuid = map['selectedMessageGuid'] as String?;
    final partIndex = map['partIndex'] as int?;
    final ddScan = map['ddScan'] as bool?;
    final chatLookup = (map['chatLookup'] as Map?)?.cast<String, dynamic>();

    final wire = map['durableReply'] as List?;
    final reply = wire == null ? null : NotificationReply.fromWire(wire);
    var claimed = false;
    try {
      return await _readConfirmation(
        () => HttpSvc.message.sendText(
          chatGuid,
          tempGuid,
          message,
          method: method,
          effectId: effectId,
          subject: subject,
          selectedMessageGuid: selectedMessageGuid,
          partIndex: partIndex,
          ddScan: ddScan,
          chatLookup: chatLookup,
          beforeSinglePost: reply == null
              ? null
              : (origin, auth, headers) async {
                  final config = NotificationReply.requestConfigIdentity(origin, auth, headers);
                  final ReplyClaim disposition;
                  try {
                    disposition = await reply.claim(chatGuid, tempGuid, message, config);
                  } on SqliteException {
                    // This claim did not finish and Dio has not been called.
                    // Carry retry as a disposition so it survives the isolate hop.
                    throw const _ReplySuppressed(ReplyClaim.retryable);
                  }
                  if (disposition != ReplyClaim.claimed) throw _ReplySuppressed(disposition);
                  claimed = true;
                  if (reply.config != NotificationReply.configIdentity()) {
                    throw const SendTransportFailure('Reply destination changed before dispatch');
                  }
                },
        ),
      );
    } on _ReplySuppressed catch (skip) {
      return {'notificationReplyDisposition': skip.disposition.name};
    } catch (error) {
      if (claimed) return reply!.settleFailure(error);
      rethrow;
    }
  }

  /// Sends a tapback via HTTP.
  static Future<Map<String, dynamic>> sendTapback(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final chatGuid = map['chatGuid'] as String;
    final selectedMessageText = map['selectedMessageText'] as String;
    final selectedMessageGuid = map['selectedMessageGuid'] as String;
    final reaction = map['reaction'] as String;
    final partIndex = map['partIndex'] as int?;
    final chatLookup = (map['chatLookup'] as Map?)?.cast<String, dynamic>();

    return _readConfirmation(
      () => HttpSvc.message.sendTapback(
        chatGuid,
        selectedMessageText,
        selectedMessageGuid,
        reaction,
        partIndex: partIndex,
        chatLookup: chatLookup,
      ),
    );
  }

  /// Sends a multipart (mention / mixed-content) message via HTTP.
  static Future<Map<String, dynamic>> sendMultipartMessage(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final chatGuid = map['chatGuid'] as String;
    final tempGuid = map['tempGuid'] as String;
    final parts = (map['parts'] as List).cast<Map<String, dynamic>>();
    final effectId = map['effectId'] as String?;
    final subject = map['subject'] as String?;
    final selectedMessageGuid = map['selectedMessageGuid'] as String?;
    final partIndex = map['partIndex'] as int?;
    final ddScan = map['ddScan'] as bool?;
    final chatLookup = (map['chatLookup'] as Map?)?.cast<String, dynamic>();

    return _readConfirmation(
      () => HttpSvc.message.sendMultipart(
        chatGuid,
        tempGuid,
        parts,
        effectId: effectId,
        subject: subject,
        selectedMessageGuid: selectedMessageGuid,
        partIndex: partIndex,
        ddScan: ddScan,
        chatLookup: chatLookup,
      ),
    );
  }

  /// Sends an attachment via HTTP.
  ///
  /// Reads the file from [filePath] inside the isolate and constructs
  /// [FormData] locally, avoiding cross-isolate byte transfer.
  static Future<Map<String, dynamic>> sendAttachmentMessage(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final chatGuid = map['chatGuid'] as String;
    final tempGuid = map['tempGuid'] as String;
    final filePath = map['filePath'] as String;
    final fileName = map['fileName'] as String;
    final fileSize = map['fileSize'] as int;
    final method = map['method'] as String?;
    final effectId = map['effectId'] as String?;
    final subject = map['subject'] as String?;
    final selectedMessageGuid = map['selectedMessageGuid'] as String?;
    final partIndex = map['partIndex'] as int?;
    final isAudioMessage = map['isAudioMessage'] as bool? ?? false;
    final chatLookup = (map['chatLookup'] as Map?)?.cast<String, dynamic>();

    return _readConfirmation(
      () => HttpSvc.message.sendAttachment(
        chatGuid,
        tempGuid,
        PlatformFile(name: fileName, path: filePath, size: fileSize),
        method: method,
        effectId: effectId,
        subject: subject,
        selectedMessageGuid: selectedMessageGuid,
        partIndex: partIndex,
        isAudioMessage: isAudioMessage,
        chatLookup: chatLookup,
        onSendProgress: (count, total) {
          if (total <= 0) return;
          IsolateEventEmitter.emit(IsolateEvent.attachmentUploadProgress, {
            'chatGuid': chatGuid,
            'messageGuid': tempGuid,
            'progress': count / total,
          });
        },
      ),
    );
  }
}

class _ReplySuppressed implements Exception {
  final ReplyClaim disposition;
  const _ReplySuppressed(this.disposition);
}
