import 'package:bluebubbles/database/sqlite/db.dart';

/// One exact-GUID, current-state read. Never imports, hydrates or repairs data.
/// Output values are numbers/null only; identifiers supplied by the caller are
/// represented by equality flags, never copied into the export.
class TargetMessageDiagnostic {
  static Future<Map<String, Object?>> capture(DbReader db, String guid, String chatGuid) {
    return db.snapshot((reader) async {
      final rows = await reader.select(
        'SELECT id, original_rowid, chat_id, handle_id, handle_relation_id, '
        'date_created_us, date_deleted_us, sort_at_us, date_edited_us, date_read_us, date_delivered_us, '
        'is_sent, is_delivered, error, is_from_me, item_type, group_action_type, '
        'has_dd_results, has_apple_payload_data, '
        'apple_chat_guid IS NULL AS apple_chat_missing, apple_chat_guid = ? AS apple_chat_matches, '
        'associated_message_guid IS NOT NULL AS associated_present, '
        'length(text) AS text_length, attributed_body_json IS NOT NULL AS attributed_present, '
        'payload_data_json IS NOT NULL AS payload_present, '
        "balloon_bundle_id = 'com.apple.messages.URLBalloonProvider' AS url_balloon, "
        'EXISTS(SELECT 1 FROM handles h WHERE h.original_rowid = messages.handle_id) AS sender_rowid_known, '
        'EXISTS(SELECT 1 FROM chat_handles h WHERE h.chat_id = messages.chat_id) AS chat_has_participants '
        'FROM messages WHERE guid = ? LIMIT 1',
        [chatGuid, guid],
      );
      final id = rows.isEmpty ? null : rows.single['id'];
      final attachments = id == null
          ? <Map<String, Object?>>[]
          : await reader.select(
              'SELECT id, original_rowid, total_bytes, height, width, is_outgoing, is_downloaded, '
              'mime_type IS NULL AS mime_missing, metadata_json IS NOT NULL AS metadata_present '
              'FROM attachments WHERE id IN (SELECT attachment_id FROM message_attachments WHERE message_id = ?) ORDER BY id LIMIT 16',
              [id],
            );
      final count = id == null
          ? 0
          : (await reader.select('SELECT count(*) AS n FROM message_attachments WHERE message_id = ?', [id])).single['n']
                as int;
      return <String, Object?>{
        'attachment_count': count,
        'attachments': attachments,
        'attachments_truncated': count > 16 ? 1 : 0,
        'schema': 1,
        'captured_at_us': DateTime.now().microsecondsSinceEpoch,
        'historical_trace': 0,
        'row_present': rows.isEmpty ? 0 : 1,
        if (rows.isNotEmpty) 'row': rows.single,
      };
    });
  }
}
