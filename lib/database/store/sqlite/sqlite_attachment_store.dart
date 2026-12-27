import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/attachment_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/sqlite_row_mappers.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/database/store/sqlite/attachment_query_sql.dart';
import 'package:bluebubbles/database/store/sqlite/sqlite_message_store.dart';
import 'package:bluebubbles/database/store/sqlite/sqlite_messaging_store.dart';
import 'package:bluebubbles/services/backend/descriptors/attachment_query_descriptor.dart';

/// AttachmentActions on SQLite.
mixin SqliteAttachmentStore implements AttachmentStore, SqliteStorePart {
  /// The attachments the ObjectBox lookups find: they query with
  /// `.link(Attachment_.message)`, an inner join, so an attachment that
  /// belongs to no message is never found by guid.
  static const _linked = 'message_id IS NOT NULL';

  Future<Attachment?> _byGuid(DbReader reader, String guid) async {
    final rows = await reader.select('SELECT * FROM attachments WHERE guid = ? AND $_linked', [guid]);
    return rows.isEmpty ? null : attachmentFromRow(rows.single);
  }

  Future<Attachment?> _identityByGuid(DbReader reader, String guid) async {
    final rows = await reader.select('SELECT * FROM attachments WHERE guid = ?', [guid]);
    return rows.isEmpty ? null : attachmentFromRow(rows.single);
  }

  /// ObjectBox's put: overwrites the row with the attachment's id, else inserts.
  Future<int> _put(WriteTx tx, Attachment a) async {
    final row = attachmentToRow(a);
    final requestedParent = a.message.targetId;
    final existing = a.id == null ? const <Map<String, Object?>>[] :
        await tx.select('SELECT message_id FROM attachments WHERE id = ?', [a.id]);
    if (existing.isNotEmpty) {
      // A contextual DTO may point at any of the asset's messages. Saving
      // metadata must not turn that context into an exclusive-owner move.
      row['message_id'] = existing.single['message_id'] ?? (requestedParent == 0 ? null : requestedParent);
      await tx.update('attachments', row);
      if (requestedParent != 0) await AttachmentRepo.link(tx, a.id!, requestedParent);
      return a.id!;
    }
    return tx.insert('attachments', row..['id'] = null);
  }

  @override
  Future<int> saveAttachment(Attachment attachment, {Message? message}) {
    return db.write((tx) async {
      final existing = await _identityByGuid(tx, attachment.guid!);
      if (existing != null) {
        attachment.id = existing.id;
        // Always preserve the existing message relationship unless explicitly overridden
        if (existing.message.hasValue) attachment.message.targetId = existing.message.targetId;
      }
      if (message?.id != null) attachment.message.targetId = message!.id;
      try {
        attachment.id = await _put(tx, attachment);
      } catch (e) {
        if (!isUniqueViolation(e)) rethrow;
      }
      return attachment.id!;
    });
  }

  @override
  Future<void> saveAttachments(List<Attachment> attachments) {
    return db.write((tx) async {
      for (final a in attachments) {
        final existing = await _identityByGuid(tx, a.guid!);
        if (existing == null) continue;
        a.id = existing.id;
        // Preserve the existing message relationship to prevent it from being cleared by put
        if (existing.message.hasValue && !a.message.hasValue) a.message.targetId = existing.message.targetId;
      }
      try {
        for (final a in attachments) {
          a.id = await _put(tx, a);
        }
      } catch (e) {
        // ObjectBox's putMany stops at the first duplicate guid; so does this.
        if (!isUniqueViolation(e)) rethrow;
      }
    });
  }

  @override
  Future<int> replaceAttachment(String oldGuid, Attachment newAttachment) {
    return db.write((tx) async {
      final existing = await _byGuid(tx, oldGuid);
      if (existing == null) {
        throw Exception("Old GUID ($oldGuid) does not exist!");
      }
      // Another path may have stored newAttachment.guid already: merge into it
      // and drop the temp-guid row (see the ObjectBox implementation).
      final conflicting = await _identityByGuid(tx, newAttachment.guid!);
      final target = conflicting != null && conflicting.id != existing.id ? conflicting : existing;
      if (!identical(target, existing)) {
        await AttachmentRepo.mergeLinks(tx, existing.id!, target.id!);
        await tx.execute('DELETE FROM attachments WHERE id = ?', [existing.id]);
      }
      target.guid = newAttachment.guid;
      target.originalROWID = newAttachment.originalROWID ?? target.originalROWID;
      target.uti = newAttachment.uti ?? target.uti;
      target.mimeType = newAttachment.mimeType ?? target.mimeType;
      target.isOutgoing = target.isOutgoing == true || newAttachment.isOutgoing == true;
      target.transferName = newAttachment.transferName ?? target.transferName;
      if ((newAttachment.totalBytes ?? 0) > 0) target.totalBytes = newAttachment.totalBytes;
      if ((newAttachment.width ?? 0) > 0) target.width = newAttachment.width;
      if ((newAttachment.height ?? 0) > 0) target.height = newAttachment.height;
      target.bytes = newAttachment.bytes ?? target.bytes;
      target.webUrl = newAttachment.webUrl ?? target.webUrl;
      if (newAttachment.metadata != null) {
        target.metadata = {...?target.metadata, ...newAttachment.metadata!};
      }
      if (newAttachment.exif != null) target.exif = {...?target.exif, ...newAttachment.exif!};
      target.hasLivePhoto = target.hasLivePhoto || newAttachment.hasLivePhoto;
      // Link merging can initialize a retained orphan's representative in
      // SQLite. Metadata from the earlier DTO must not clear that new link.
      await tx.update('attachments', attachmentToRow(target)..remove('message_id'));

      newAttachment.id = target.id;
      newAttachment.width = target.width;
      newAttachment.height = target.height;
      newAttachment.metadata = target.metadata;
      return newAttachment.id!;
    });
  }

  @override
  Future<int?> findAttachmentId(String guid) async => (await _byGuid(db, guid))?.id;

  @override
  Future<List<int>> findAttachmentIds(AttachmentQueryDescriptor? query) async {
    final where = query == null ? null : attachmentWhere(query);
    final rows = await db.select(
        'SELECT id FROM attachments WHERE $_linked${where == null ? '' : ' AND (${where.$1})'} ORDER BY id',
        where?.$2 ?? const []);
    return [for (final row in rows) row['id'] as int];
  }

  @override
  Future<void> deleteAttachment(String guid) =>
      db.write((tx) => tx.execute('DELETE FROM attachments WHERE guid = ?', [guid]));

  @override
  Future<Attachment?> attachmentById(int id) async => (await attachmentsWithMessages(db, [id]))[id];

  @override
  Future<List<Attachment>> attachmentsByIds(List<int> ids) async => inIdOrder(ids, await attachmentsWithMessages(db, ids));

  @override
  Future<List<Attachment>> attachmentsOfMessage(int? messageId, List<String> guids) async {
    final repo = AttachmentRepo(db);
    if (messageId != null) {
      final found = (await repo.forMessages([messageId]))[messageId] ?? const <Attachment>[];
      if (found.isNotEmpty) return found;
    }
    return [for (final guid in guids.toSet()) ?await repo.byGuid(guid)];
  }
}
