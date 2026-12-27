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
  static final Map<String, CancelToken> _attachmentCancelTokens = <String, CancelToken>{};

  static void _trackAttachmentCancellation(String tempGuid, CancelToken token) {
    _attachmentCancelTokens[tempGuid] = token;
  }

  static void debugTrackAttachmentCancellation(String tempGuid, CancelToken token) {
    _trackAttachmentCancellation(tempGuid, token);
  }

  static Future<void> cancelAttachmentMessage(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final tempGuid = map['tempGuid'] as String;
    final token = _attachmentCancelTokens.remove(tempGuid);
    // Unknown means the action has not started or has already settled. Main-
    // isolate dispatch ordering handles pre-start cancellation; never retain
    // an unbounded cancellation that could poison a later GUID reuse.
    token?.cancel('User cancelled attachment send.');
  }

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

  /// Uploads multipart attachment descriptors in order and returns helper-ready parts.
  static Future<List<Map<String, dynamic>>> uploadMultipartAttachmentParts(
    List<Map<String, dynamic>> attachments, {
    required Future<String> Function(Map<String, dynamic> attachment) upload,
  }) async {
    final parts = <Map<String, dynamic>>[];
    for (int i = 0; i < attachments.length; i++) {
      final attachment = attachments[i];
      final partIndex = attachment['partIndex'] as int? ?? i;
      final serverPath = await upload(attachment);
      parts.add({
        'attachment': serverPath,
        'name': attachment['name'],
        'partIndex': partIndex,
        if (attachment['compositionPosition'] != null) 'compositionPosition': attachment['compositionPosition'],
      });
    }
    return parts;
  }

  /// Sends a multipart (mention / mixed-content) message via HTTP.
  static Future<Map<String, dynamic>> sendMultipartMessage(dynamic data) async {
    final map = data as Map<String, dynamic>;
    final chatGuid = map['chatGuid'] as String;
    final tempGuid = map['tempGuid'] as String;
    final parts = (map['parts'] as List).map((part) => Map<String, dynamic>.from(part as Map)).toList();
    final attachments = (map['attachments'] as List? ?? const [])
        .map((attachment) => Map<String, dynamic>.from(attachment as Map))
        .toList();
    final effectId = map['effectId'] as String?;
    final subject = map['subject'] as String?;
    final selectedMessageGuid = map['selectedMessageGuid'] as String?;
    final partIndex = map['partIndex'] as int?;
    final ddScan = map['ddScan'] as bool?;
    final chatLookup = (map['chatLookup'] as Map?)?.cast<String, dynamic>();

    final cancelToken = attachments.isEmpty ? null : CancelToken();
    if (cancelToken != null) _trackAttachmentCancellation(tempGuid, cancelToken);
    try {
      parts.addAll(
        await uploadMultipartAttachmentParts(
          attachments,
          upload: (attachment) async {
            final attachmentGuid = attachment['guid'] as String;
            final response = await HttpSvc.attachment.upload(
              attachment['path'] as String,
              attachment['name'] as String,
              cancelToken: cancelToken,
              onSendProgress: (count, total) {
                if (total <= 0) return;
                IsolateEventEmitter.emit(IsolateEvent.attachmentUploadProgress, {
                  'chatGuid': chatGuid,
                  'messageGuid': tempGuid,
                  'attachmentGuid': attachmentGuid,
                  'progress': count / total,
                });
              },
            );
            final body = response.data;
            final data = body is Map ? body['data'] : null;
            final serverPath = data is Map ? data['path'] : null;
            if (serverPath is! String || serverPath.isEmpty) {
              throw const SendTransportFailure('The server returned an unreadable attachment upload confirmation.');
            }
            return serverPath;
          },
        ),
      );

      if (attachments.isNotEmpty) {
        // A part may contain both text and media. Preserve its actual source
        // positions, not a content-type priority or the part number alone.
        final indexed = parts.indexed.toList();
        indexed.sort((a, b) {
          final aPosition = (a.$2['compositionPosition'] ?? a.$2['partIndex']) as int;
          final bPosition = (b.$2['compositionPosition'] ?? b.$2['partIndex']) as int;
          final byPosition = aPosition.compareTo(bPosition);
          return byPosition != 0 ? byPosition : a.$1.compareTo(b.$1);
        });
        parts
          ..clear()
          ..addAll(indexed.map((entry) => Map<String, dynamic>.from(entry.$2)..remove('compositionPosition')));
      }
      return await _readConfirmation(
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
          cancelToken: cancelToken,
        ),
      );
    } finally {
      if (identical(_attachmentCancelTokens[tempGuid], cancelToken)) {
        _attachmentCancelTokens.remove(tempGuid);
      }
    }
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

    final cancelToken = CancelToken();
    _trackAttachmentCancellation(tempGuid, cancelToken);
    try {
      return await _readConfirmation(
        () => HttpSvc.message.sendAttachment(
          chatGuid,
          tempGuid,
          PlatformFile(name: fileName, path: filePath, size: fileSize),
          cancelToken: cancelToken,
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
    } finally {
      if (identical(_attachmentCancelTokens[tempGuid], cancelToken)) {
        _attachmentCancelTokens.remove(tempGuid);
      }
    }
  }
}

class _ReplySuppressed implements Exception {
  final ReplyClaim disposition;
  const _ReplySuppressed(this.disposition);
}
