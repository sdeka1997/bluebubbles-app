import 'dart:convert';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/helpers.dart';

/// One acceptance rule for HTTP and incoming updates. Lookup, evidence merge,
/// temporary-row cleanup and hydrated readback share the existing write lock.
/// Store calls join Db.write's transaction zone; no isolate IPC is awaited here.
Future<Message> reconcileAcceptedMessage(Chat chat, String existingGuid, Message replacement) {
  final store = MessagingStore.current;
  return store.db.write((tx) async {
    final real = await store.messageByGuid(replacement.guid!);
    final temporary = await store.messageByGuid(existingGuid);
    final linked = temporary != null && temporary.guid == existingGuid &&
        existingGuid.startsWith('temp-') && !replacement.guid!.startsWith('temp-') &&
        temporary.isFromMe == true && replacement.isFromMe == true &&
        temporary.dateDeleted == null && (real == null || real.isFromMe == true &&
          real.dateDeleted == null && real.chat.targetId == temporary.chat.targetId);
    if (linked && replacement.error == 0 && !replacement.hasSendSuccess &&
        (real == null || real.error == 0 && !real.hasSendSuccess)) {
      // Identity promotion alone is not new send evidence.
      if (temporary.error != 0) {
        replacement.error = temporary.error;
        replacement.errorMessage = temporary.errorMessage;
        if (temporary.isSendUnconfirmed) replacement.isSent = null;
      }
    }
    if (linked && replacement.guid != temporary.guid) {
      // The accepted row keeps its own ID. Remember only an explicit alias so
      // a later HTTP outcome may find it even after the temp row is deleted.
      await _rememberSendAlias(tx, existingGuid, temporary.id!, (real ?? temporary).id!, replacement.guid!);
    }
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
    final accepted = (await store.messageByGuid(replacement.guid!))!;
    final origin = temporary?.appleChatGuid;
    if (linked && origin != null && accepted.id == (real ?? temporary).id && accepted.appleChatGuid == origin &&
        (replacement.appleChatGuid == null || replacement.appleChatGuid == origin)) {
      // Only a claimed, exact temp alias can acquire this permanent identity.
      // Keep the original row ID for replay provenance; bind the surviving ID
      // and GUID atomically with the promotion, regardless of send status.
      await tx.execute('''
        UPDATE notification_replies SET permanent_guid = ?, permanent_row_id = ?
        WHERE temp_guid = ? AND row_id = ? AND phase = 'dispatching' AND permanent_guid IS NULL
          AND claimed_origin_guid = ?
          AND EXISTS (
            SELECT 1 FROM messages m
            JOIN chats origin ON origin.guid = m.apple_chat_guid AND origin.date_deleted_us IS NULL
            JOIN chats filed ON filed.id = m.chat_id AND filed.date_deleted_us IS NULL
            WHERE m.id = ? AND m.guid = ? AND m.apple_chat_guid = ? AND m.is_from_me = 1
              AND m.date_deleted_us IS NULL AND (filed.id = origin.id OR filed.thread_key = origin.thread_key)
          )
          AND NOT EXISTS (SELECT 1 FROM notification_replies WHERE permanent_guid = ?)
      ''', [accepted.guid, accepted.id, existingGuid, temporary.id, origin,
        accepted.id, accepted.guid, origin, accepted.guid]);
    }
    return accepted;
  });
}

// A short-lived rendezvous for an in-flight HTTP finalizer whose temp row was
// folded into a separately saved permanent row. No inferred text/time match.
const _sendAliasPrefix = 'outgoing_attempt_alias:';
const _sendAliasLifetime = Duration(days: 1);

Future<void> _rememberSendAlias(WriteTx tx, String tempGuid, int oldId, int acceptedId, String guid) async {
  final now = DateTime.now();
  await tx.execute("DELETE FROM storage_meta WHERE key >= ? AND key < ? AND "
      "CAST(substr(value, 1, instr(value, ':') - 1) AS INTEGER) < ?", [
    _sendAliasPrefix, 'outgoing_attempt_alias;', now.subtract(_sendAliasLifetime).millisecondsSinceEpoch,
  ]);
  await tx.execute('INSERT OR REPLACE INTO storage_meta (key, value) VALUES (?, ?)', [
    '$_sendAliasPrefix$tempGuid', '${now.millisecondsSinceEpoch}:${jsonEncode([oldId, acceptedId, guid])}',
  ]);
}

/// Resolve the original temp row or an explicit promotion, under the writer
/// lock. Do not select or edit a different attempt occupying the slot.
Future<Message?> readSendAttempt(WriteTx tx, MessagingStore store, int oldId, String tempGuid, Message original) async {
  if (tempGuid.startsWith('temp-')) {
    final aliases = await tx.select('SELECT value FROM storage_meta WHERE key = ?', ['$_sendAliasPrefix$tempGuid']);
    if (aliases.isNotEmpty) {
      final value = aliases.single['value'] as String;
      final split = value.indexOf(':');
      final time = split > 0 ? int.tryParse(value.substring(0, split)) : null;
      if (time == null || time < DateTime.now().subtract(_sendAliasLifetime).millisecondsSinceEpoch) return null;
      final link = jsonDecode(value.substring(split + 1));
      if (link is! List || link.length != 3 || link[0] != oldId || link[1] is! int || link[2] is! String) return null;
      final row = await store.messageByGuid(link[2] as String);
      return row?.id == link[1] ? row : null;
    }
  }
  final row = await store.messageById(oldId);
  if (row == null || row.dateCreated != original.dateCreated ||
      (original.appleChatGuid != null && row.appleChatGuid != original.appleChatGuid)) {
    return null;
  }
  return row;
}

bool isUnansweredSend(Object? error) => error is SendTransportFailure || SendTransportFailure.isNoResponseTransport(error);

Message describeSendFailure(Object error, {required bool unanswered}) => unanswered
    ? (Message()
      ..error = ClientMessageError.confirmationUnavailable.code
      ..errorMessage = 'The server did not confirm this send. It may still have gone through.')
    : handleSendError(error, Message());

/// Shared evidence comparison and status-only write for an already qualified owner.
Future<({Message? message, bool failed, bool updated})> settleSendFailure(
  WriteTx tx, Message current, Message outcome, {required bool unanswered, bool allowSentEvidence = true}
) async {
  if (!current.isSendUnconfirmed && current.error != 0) {
    // Preserve explicit server failure, including conflicting receipt data.
    return (message: current, failed: true, updated: false);
  }
  final real = !current.guid!.startsWith('temp-');
  final receipt = current.isDelivered || current.dateRead != null;
  if (real && (receipt || (unanswered && allowSentEvidence && current.isSent == true))) {
    return (message: current, failed: false, updated: false);
  }
  if (unanswered && current.isSendUnconfirmed) {
    return (message: current, failed: false, updated: false);
  }
  await tx.execute('UPDATE messages SET error = ?, error_message = ?, is_sent = ? WHERE id = ?',
      [outcome.error, outcome.errorMessage, unanswered ? null : current.isSent, current.id]);
  return (message: await MessagingStore.current.messageById(current.id!), failed: !unanswered, updated: true);
}
