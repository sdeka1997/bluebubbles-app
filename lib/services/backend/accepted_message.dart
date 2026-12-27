import 'dart:convert';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/attachment_repo.dart';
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
        if (linked) {
          await tx.execute('INSERT OR IGNORE INTO message_attachments (message_id, attachment_id) '
              'SELECT ?, attachment_id FROM message_attachments WHERE message_id = ?', [real.id, temporary.id]);
        }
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

/// Hydrates server-owned attachment identities on an already-confirmed parent.
/// Unlike uploaded-slot promotion, these children need no local upload aliases.
Future<Message> reconcileAcceptedAttachmentSnapshot(
  Chat chat, String parentGuid, Message replacement, List<Attachment> attachments,
) {
  final store = MessagingStore.current;
  return store.db.write((tx) async {
    final parent = await store.messageByGuid(parentGuid);
    if (parent == null || parentGuid != replacement.guid || parentGuid.trim().isEmpty ||
        parentGuid.startsWith('temp-') || parent.chat.targetId != chat.id ||
        parent.dbAttachments.any((a) => a.guid?.startsWith('temp-') ?? false)) {
      throw StateError('Attachment snapshot requires its exact permanent parent without upload slots');
    }
    final guids = <String>{};
    final existingGuids = <String>{};
    for (final attachment in attachments) {
      final guid = attachment.guid;
      if (guid == null || guid.trim().isEmpty || guid.startsWith('temp-') || !guids.add(guid)) {
        throw StateError('Attachment snapshot contains invalid or duplicate permanent identities');
      }
      final id = await store.findAttachmentId(guid);
      if (id != null) existingGuids.add(guid);
    }
    await reconcileAcceptedMessage(chat, parentGuid, replacement);
    for (final attachment in attachments) {
      if (existingGuids.contains(attachment.guid)) {
        // Existing replacement merges server fields without erasing local state.
        await store.replaceAttachment(attachment.guid!, attachment);
        await AttachmentRepo.link(tx, attachment.id!, parent.id!);
      } else {
        // Server ROWID/id is not a local primary key, even when it collides.
        attachment.id = null;
        await store.saveAttachment(attachment, message: parent);
      }
    }
    return (await store.messageByGuid(parentGuid))!;
  });
}

/// Promotes one multipart parent and all of its ordered attachment slots in a
/// single SQLite transaction. Nested store writes join [Db.write]'s transaction
/// zone, so any parent or child failure rolls the entire identity change back.
Future<Message> reconcileAcceptedMultipart(
  Chat chat,
  String existingGuid,
  Message replacement,
  List<String> existingAttachmentGuids,
  List<Attachment> replacementAttachments, {
  String? confirmedTempGuid,
}) {
  if (existingAttachmentGuids.length != replacementAttachments.length) {
    throw ArgumentError('Multipart attachment identity counts do not match');
  }
  final parentGuid = replacement.guid;
  final store = MessagingStore.current;
  return store.db.write((tx) async {
    if (confirmedTempGuid != null && confirmedTempGuid != existingGuid) {
      throw StateError('Multipart confirmation names another temporary attempt');
    }
    if (parentGuid == null || parentGuid.trim().isEmpty || parentGuid.startsWith('temp-')) {
      throw StateError('Multipart confirmation contained an invalid permanent parent GUID');
    }
    final replacementGuids = <String>{};
    for (final attachment in replacementAttachments) {
      final guid = attachment.guid;
      if (guid == null || guid.trim().isEmpty || guid.startsWith('temp-')) {
        throw StateError('Multipart confirmation contained an invalid permanent attachment GUID');
      }
      if (!replacementGuids.add(guid)) {
        throw StateError('Multipart confirmation contained duplicate attachment GUID $guid');
      }
    }
    final allowedParentIds = <int>{};
    final temporaryParent = await store.messageByGuid(existingGuid);
    if (temporaryParent?.id != null) allowedParentIds.add(temporaryParent!.id!);
    final permanentParent = await store.messageByGuid(parentGuid);
    if (permanentParent?.id != null) allowedParentIds.add(permanentParent!.id!);
    if (temporaryParent?.id != null &&
        permanentParent?.id != null &&
        temporaryParent!.id != permanentParent!.id) {
      // HTTP and socket deliveries can persist the permanent row first. The
      // producer's echoed request identity establishes the alias; a local
      // preparation date or body is not an Apple message identity witness.
      final corroboratesAlias = confirmedTempGuid == existingGuid &&
          existingGuid.startsWith('temp-') &&
          temporaryParent.guid == existingGuid &&
          temporaryParent.isFromMe == true &&
          permanentParent.isFromMe == true &&
          temporaryParent.dateDeleted == null && permanentParent.dateDeleted == null &&
          temporaryParent.chat.targetId == chat.id && permanentParent.chat.targetId == chat.id;
      if (!corroboratesAlias) {
        throw StateError('Multipart permanent parent GUID already belongs to another row');
      }
    }
    // A confirmed native asset may already be linked to another legitimate
    // message (e.g. the received self-copy). It is not an exclusive ownership
    // claim. The local upload slots below still require exact attempt authority.
    // Fail closed before mutating the parent: every claimed local slot must
    // still exist when this transaction obtains the writer lock, unless the
    // competing delivery path has already promoted that exact real GUID.
    final effectiveGuids = <String>[];
    for (int i = 0; i < existingAttachmentGuids.length; i++) {
      final oldGuid = existingAttachmentGuids[i];
      final realGuid = replacementAttachments[i].guid;
      final oldId = await store.findAttachmentId(oldGuid);
      if (oldId != null) {
        final source = await store.attachmentById(oldId);
        if (source == null || !allowedParentIds.any(source.isLinkedToMessage)) {
          throw StateError('Multipart source attachment GUID $oldGuid belongs to another message');
        }
        effectiveGuids.add(oldGuid);
      } else if (realGuid != null && await store.findAttachmentId(realGuid) != null) {
        final confirmed = await store.attachmentById((await store.findAttachmentId(realGuid))!);
        if (confirmed == null || !allowedParentIds.any(confirmed.isLinkedToMessage)) {
          throw StateError('Multipart attachment slot $oldGuid is missing; another native message is not its alias');
        }
        effectiveGuids.add(realGuid);
      } else {
        throw StateError('Multipart attachment slot $oldGuid no longer exists');
      }
    }
    for (int i = 0; i < replacementAttachments.length; i++) {
      await store.replaceAttachment(effectiveGuids[i], replacementAttachments[i]);
      if (temporaryParent?.id != null &&
          permanentParent?.id != null &&
          temporaryParent!.id != permanentParent!.id) {
        final asset = await store.findAttachmentId(replacementAttachments[i].guid!);
        await AttachmentRepo.link(tx, asset!, permanentParent.id!);
        await tx.execute('DELETE FROM message_attachments WHERE attachment_id = ? AND message_id = ?',
            [asset, temporaryParent.id]);
      }
    }
    // Parent reconciliation may delete a stale temporary parent when a socket
    // path already saved the permanent row, so children must be merged/reparented first.
    await reconcileAcceptedMessage(chat, existingGuid, replacement);
    return (await store.messageByGuid(replacement.guid!))!;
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
