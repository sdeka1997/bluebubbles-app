import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/relation_fill.dart';
import 'package:bluebubbles/database/sqlite/sqlite_row_mappers.dart';
import 'package:collection/collection.dart';

/// `?, ?, ?` for an `IN (...)` of [n] values.
String sqlPlaceholders(int n) => List.filled(n, '?').join(', ');

/// Attachments in SQLite. [byGuid] fills `message` (RelationFill); [forMessages]
/// is the building block of MessageRepo's fill and leaves it to the caller.
class AttachmentRepo {
  AttachmentRepo(this.db);

  final DbReader db;

  static Future<Map<int, Set<int>>> ownerIds(DbReader db, Iterable<int> ids) async {
    final result = <int, Set<int>>{for (final id in ids) id: <int>{}};
    for (final chunk in result.keys.toList().slices(500)) {
      for (final row in await db.select('SELECT attachment_id, message_id FROM message_attachments '
          'WHERE attachment_id IN (${sqlPlaceholders(chunk.length)})', chunk)) {
        result[row['attachment_id'] as int]!.add(row['message_id'] as int);
      }
    }
    return result;
  }

  Future<Attachment?> byGuid(String guid) async {
    final rows = await db.select('SELECT * FROM attachments WHERE guid = ?', [guid]);
    if (rows.isEmpty) return null;
    final attachment = attachmentFromRow(rows.single);
    await RelationFill(db).attachments([attachment]);
    return attachment;
  }

  /// The attachments of each message id, in id order. One `IN` query per 500 ids
  /// on the message-link primary key and asset primary key.
  Future<Map<int, List<Attachment>>> forMessages(Iterable<int> messageIds) async {
    final ids = messageIds.toSet().toList();
    final result = <int, List<Attachment>>{};
    for (final chunk in ids.slices(500)) {
      final rows = await db.select('SELECT a.*, l.message_id AS linked_message_id FROM message_attachments l '
          'JOIN attachments a ON a.id = l.attachment_id WHERE l.message_id IN (${sqlPlaceholders(chunk.length)})', chunk);
      for (final row in rows) {
        final parent = row['linked_message_id'] as int;
        final attachment = attachmentFromRow(row);
        attachment.message.loadedFromSqlite(parent, label: 'Attachment.message');
        result.putIfAbsent(parent, () => []).add(attachment);
      }
    }
    for (final list in result.values) {
      list.sort((a, b) => a.id!.compareTo(b.id!));
    }
    final owners = await ownerIds(db, result.values.expand((rows) => rows).map((a) => a.id!));
    for (final a in result.values.expand((rows) => rows)) {
      a.storedMessageIds = Set.unmodifiable(owners[a.id]!);
    }
    return result;
  }

  /// Attachment GUIDs considered by storage analysis/deletion after applying
  /// the optional chat and age filters.
  Future<Set<String>> storageGuids({String? chatGuid, int? beforeMillis}) async {
    final where = <String>[];
    final args = <Object?>[];
    if (beforeMillis != null) {
      where.add('m.date_created_us < ?');
      args.add(beforeMillis * 1000);
    }
    if (chatGuid != null) {
      where.add('c.guid = ?');
      args.add(chatGuid);
    }
    final rows = await db.select(
      'SELECT DISTINCT a.guid FROM attachments a JOIN message_attachments l ON l.attachment_id = a.id '
      'JOIN messages m ON m.id = l.message_id JOIN chats c ON c.id = m.chat_id '
      '${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}',
      args,
    );
    return rows.map((row) => row['guid'] as String? ?? '').toSet();
  }

  /// Clears downloaded/image metadata for [guids]. The caller owns the one
  /// [Db.write] corresponding to StorageActions' former ObjectBox transaction.
  Future<void> resetDownloadMetadata(WriteTx tx, Iterable<String> guids) async {
    for (final guid in guids) {
      final rows = await tx.select('SELECT * FROM attachments WHERE guid = ?', [guid]);
      if (rows.isEmpty) continue;
      final attachment = attachmentFromRow(rows.single)
        ..isDownloaded = false
        ..height = null
        ..width = null
        ..exif = null;
      attachment.metadata?.removeWhere((key, _) => const {
            '_orientation_processed',
            '_orientation',
            '_raw_width',
            '_raw_height',
          }.contains(key));
      await tx.update('attachments', attachmentToRow(attachment));
    }
  }

  /// Save shared asset metadata once by native identity and add the caller's
  /// exact message association. Another message's existing link is untouched.
  Future<List<Attachment>> upsert(WriteTx tx, List<Attachment> attachments) async {
    final stored = <String, Map<String, Object?>>{};
    for (final chunk in attachments.map((a) => a.guid).whereType<String>().toSet().toList().slices(500)) {
      for (final row in await tx.select('SELECT * FROM attachments '
          'WHERE guid IN (${sqlPlaceholders(chunk.length)})', chunk)) {
        stored[row['guid'] as String] = row;
      }
    }
    for (final a in attachments) {
      final parent = a.message.targetId;
      final existing = stored[a.guid];
      a.id = existing?['id'] as int?;
      if (existing != null) {
        final previous = attachmentFromRow(existing);
        // This boundary receives native snapshots, not explicit local-cache
        // resets. A second message referencing the same asset cannot erase
        // downloaded bytes' metadata with absent/default server fields.
        final noMetadata = a.metadata == null && previous.metadata == null;
        final noExif = a.exif == null && previous.exif == null;
        // A metadata-only DTO has no parent context. Preserve the stored ID
        // without reading an unhydrated relation during this write.
        if (!a.message.hasValue) a.message.targetId = previous.message.targetId;
        Attachment.merge(a, previous);
        if (noMetadata) a.metadata = null;
        if (noExif) a.exif = null;
        a.originalROWID ??= previous.originalROWID;
        if ((a.totalBytes ?? 0) <= 0) a.totalBytes = previous.totalBytes ?? a.totalBytes;
        if ((a.width ?? 0) <= 0) a.width = previous.width ?? a.width;
        if ((a.height ?? 0) <= 0) a.height = previous.height ?? a.height;
      }
      final row = attachmentToRow(a);
      if (existing != null) {
        row['message_id'] = existing['message_id'] ?? (parent == 0 ? null : parent);
        await tx.update('attachments', row);
      } else {
        a.id = await tx.insert('attachments', row..['id'] = null);
      }
      if (a.guid != null) stored[a.guid!] = {...row, 'id': a.id};
      if (parent != 0) await link(tx, a.id!, parent);
    }
    return attachments;
  }

  static Future<void> link(WriteTx tx, int asset, int parent) => tx.execute(
    'INSERT OR IGNORE INTO message_attachments (message_id, attachment_id) VALUES (?, ?)', [parent, asset]);

  static Future<void> mergeLinks(WriteTx tx, int sourceAsset, int targetAsset) => tx.execute(
    'INSERT OR IGNORE INTO message_attachments (message_id, attachment_id) '
    'SELECT message_id, ? FROM message_attachments WHERE attachment_id = ?', [targetAsset, sourceAsset]);
}
