import 'dart:convert';

import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:collection/collection.dart';

const _checkpointKey = 'attachment_association_repair_v1';

class AttachmentRepairCheckpoint {
  const AttachmentRepairCheckpoint(this.raw, this.scope, this.beforeRowId, this.complete);
  final String raw;
  final String scope;
  final int? beforeRowId;
  final bool complete;

  factory AttachmentRepairCheckpoint.decode(String raw) {
    final data = jsonDecode(raw);
    if (data is! Map ||
        data['scope'] is! String ||
        data['complete'] is! bool ||
        (data['beforeRowId'] != null && (data['beforeRowId'] is! int || data['beforeRowId'] <= 0))) {
      throw StateError('Invalid attachment association repair checkpoint');
    }
    return AttachmentRepairCheckpoint(raw, data['scope'], data['beforeRowId'], data['complete']);
  }
}

class NativeAttachmentAssociations {
  const NativeAttachmentAssociations(this.rowId, this.guid, this.attachments);
  final int rowId;
  final String guid;
  final Set<String> attachments;
}

class AttachmentRepairInterrupted implements Exception {}

/// Repairs only associations proven by native identities. It never creates a
/// message/asset or changes body, chronology, send state, download state or deletion.
class AttachmentAssociationRepairRepo {
  AttachmentAssociationRepairRepo(this.db);
  final Db db;

  Future<AttachmentRepairCheckpoint> checkpoint(String scope, {bool Function()? mayStart}) => db.write((tx) async {
    if (mayStart?.call() == false) throw AttachmentRepairInterrupted();
    final rows = await tx.select('SELECT value FROM storage_meta WHERE key = ?', [_checkpointKey]);
    if (rows.isNotEmpty) {
      final saved = AttachmentRepairCheckpoint.decode(rows.single['value'] as String);
      if (saved.scope == scope) return saved;
    }
    final assets = await tx.select(
      "SELECT 1 FROM attachments WHERE guid IS NOT NULL AND guid NOT LIKE 'temp-%' LIMIT 1",
    );
    if (mayStart?.call() == false) throw AttachmentRepairInterrupted();
    final raw = jsonEncode({'scope': scope, 'beforeRowId': null, 'complete': assets.isEmpty});
    await tx.execute('INSERT OR REPLACE INTO storage_meta (key, value) VALUES (?, ?)', [_checkpointKey, raw]);
    if (mayStart?.call() == false) throw AttachmentRepairInterrupted();
    return AttachmentRepairCheckpoint.decode(raw);
  });

  /// Page links and its checkpoint commit together. A competing runner cannot
  /// rewind progress; cancellation while waiting for the writer rolls back.
  Future<int?> apply(
    AttachmentRepairCheckpoint expected,
    List<NativeAttachmentAssociations> page, {
    required bool Function() mayApply,
  }) => db.write((tx) async {
    final current = await tx.select('SELECT value FROM storage_meta WHERE key = ?', [_checkpointKey]);
    if (!mayApply() || current.isEmpty || current.single['value'] != expected.raw || expected.complete) return null;
    if (page.any((row) => row.rowId <= 0 || expected.beforeRowId != null && row.rowId >= expected.beforeRowId!)) {
      throw StateError('Attachment association page did not advance');
    }
    final parents = <String, int>{};
    for (final chunk in page.map((row) => row.guid).toSet().toList().slices(500)) {
      for (final row in await tx.select(
        'SELECT id, guid FROM messages WHERE date_deleted_us IS NULL '
        "AND guid NOT LIKE 'temp-%' AND guid IN (${List.filled(chunk.length, '?').join(',')})",
        chunk,
      )) {
        parents[row['guid'] as String] = row['id'] as int;
      }
    }
    final assets = <String, int>{};
    for (final chunk in page.expand((row) => row.attachments).toSet().toList().slices(500)) {
      for (final row in await tx.select(
        'SELECT id, guid FROM attachments '
        "WHERE guid NOT LIKE 'temp-%' AND guid IN (${List.filled(chunk.length, '?').join(',')})",
        chunk,
      )) {
        assets[row['guid'] as String] = row['id'] as int;
      }
    }
    var added = 0;
    for (final row in page) {
      final parent = parents[row.guid];
      if (parent == null) continue;
      for (final guid in row.attachments) {
        final asset = assets[guid];
        if (asset == null) continue;
        if ((await tx.select('SELECT 1 FROM message_attachments WHERE message_id = ? AND attachment_id = ?', [
          parent,
          asset,
        ])).isNotEmpty) {
          continue;
        }
        await tx.execute('INSERT OR IGNORE INTO message_attachments (message_id, attachment_id) VALUES (?, ?)', [
          parent,
          asset,
        ]);
        added++;
      }
    }
    if (!mayApply()) throw AttachmentRepairInterrupted();
    final next = jsonEncode({
      'scope': expected.scope,
      'beforeRowId': page.isEmpty ? expected.beforeRowId : page.map((row) => row.rowId).min,
      'complete': page.isEmpty,
    });
    await tx.execute('UPDATE storage_meta SET value = ? WHERE key = ?', [next, _checkpointKey]);
    return added;
  });
}
