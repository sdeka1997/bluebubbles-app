import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:flutter/foundation.dart';

Set<String>? completeNativeChatGuids(dynamic data) {
  if (data is! Map || data['chats'] is! List) return null;
  final guids = <String>{};
  for (final entry in data['chats'] as List) {
    if (entry is! Map ||
        entry['guid'] is! String ||
        (entry['guid'] as String).isEmpty ||
        entry['read'] is! bool ||
        !guids.add(entry['guid'] as String)) {
      return null;
    }
  }
  return guids;
}

class NativeChatPresenceCapture {
  const NativeChatPresenceCapture(this.origins);
  final Map<String, ({int? chatId, int revision})> origins;
}

class _PresenceChanged implements Exception {
  _PresenceChanged(this.reason);
  final String reason;
}

/// Reuses a complete native chat snapshot; never contacts the server itself.
class NativeChatPresenceRepo {
  NativeChatPresenceRepo(this.db);
  final Db db;

  static void _note(String reason, [int count = 0]) => debugPrint('NativeChatPresence: $reason count=$count');

  Future<NativeChatPresenceCapture> capture() => db.snapshot((reader) async {
    final pending = (await reader.select(
      "SELECT DISTINCT apple_chat_guid FROM messages WHERE guid GLOB 'temp*' AND date_deleted_us IS NULL",
    )).map((r) => r['apple_chat_guid']).whereType<String>().toSet();
    // A loose index walk visits distinct native origins using MIN/range seeks.
    // The origin remains meaningful when its cached chat row is gone/hidden.
    final rows = await reader.select('''
      WITH RECURSIVE origins(guid) AS (
        SELECT min(apple_chat_guid) FROM messages INDEXED BY messages_apple_chat
          WHERE apple_chat_guid IS NOT NULL
        UNION ALL
        SELECT (SELECT min(m.apple_chat_guid) FROM messages m INDEXED BY messages_apple_chat
                WHERE m.apple_chat_guid > origins.guid)
          FROM origins WHERE guid IS NOT NULL
      )
      SELECT o.guid, c.id, coalesce(r.revision, 0) AS revision
      FROM origins o LEFT JOIN chats c ON c.guid = o.guid
      LEFT JOIN native_origin_revisions r ON r.guid = o.guid
      WHERE o.guid IS NOT NULL AND o.guid NOT GLOB 'temp*' AND o.guid NOT GLOB 'new-group*'
        AND coalesce(c.text_field_text, '') = ''
        AND coalesce(c.text_field_attachments_json, '[]') = '[]'
        AND EXISTS (
          SELECT 1 FROM messages m INDEXED BY messages_apple_chat
          WHERE m.apple_chat_guid = o.guid AND m.original_rowid IS NOT NULL
            AND m.date_deleted_us IS NULL AND m.guid NOT GLOB 'temp*' LIMIT 1
        )
    ''');
    final origins = <String, ({int? chatId, int revision})>{
      for (final row in rows)
        if (!pending.contains(row['guid']))
          row['guid'] as String: (chatId: row['id'] as int?, revision: row['revision'] as int),
    };
    _note('captured', origins.length);
    return NativeChatPresenceCapture(Map.unmodifiable(origins));
  });

  Future<Set<String>> retire(
    NativeChatPresenceCapture capture,
    Set<String>? present, {
    required bool Function() mayRetire,
  }) async {
    if (present == null) {
      _note('skip_incomplete_snapshot');
      return {};
    }
    final missing = capture.origins.entries.where((e) => !present.contains(e.key)).toList();
    if (missing.isEmpty) {
      _note('no_missing_candidates');
      return {};
    }
    try {
      return await db
          .writeWithCommitGuard(
            (tx) async {
              if (!mayRetire()) throw _PresenceChanged('active_work');
              if ((await tx.select("SELECT 1 FROM storage_meta WHERE key = 'regroup_pending'")).isNotEmpty) {
                throw _PresenceChanged('pending_regroup');
              }
              // Validate every candidate before our own filing/deletion triggers
              // change any revision. BEGIN IMMEDIATE excludes other writers until
              // COMMIT; unrelated origins cannot invalidate this comparison.
              // Pending sends were excluded at capture; inserting one changes
              // its origin revision, so revalidation needs no history scan.
              final valid = <MapEntry<String, ({int? chatId, int revision})>>[];
              for (final entry in missing) {
                final rows = await tx.select(
                  '''
                  SELECT 1 WHERE coalesce((SELECT revision FROM native_origin_revisions WHERE guid = ?), 0) = ?
                    AND (SELECT id FROM chats WHERE guid = ?) IS ?
                    AND NOT EXISTS (SELECT 1 FROM chats WHERE guid = ? AND (
                      coalesce(text_field_text, '') <> '' OR coalesce(text_field_attachments_json, '[]') <> '[]'))
                  ''',
                  [entry.key, entry.value.revision, entry.key, entry.value.chatId, entry.key],
                );
                if (rows.isNotEmpty) valid.add(entry);
              }
              if (valid.length != missing.length) _note('skip_changed_origins', missing.length - valid.length);
              final retired = <String>{};
              final now = DateTime.now().toUtc().microsecondsSinceEpoch;
              for (final entry in valid) {
                await tx.execute(
                  'UPDATE messages SET date_deleted_us = ? WHERE apple_chat_guid = ? AND date_deleted_us IS NULL',
                  [now, entry.key],
                );
                if (entry.value.chatId != null) {
                  await tx.execute(
                    'UPDATE chats SET date_deleted_us = ?, has_unread_message = 0 '
                    'WHERE id = ? AND date_deleted_us IS NULL',
                    [now, entry.value.chatId],
                  );
                  await ChatRepo(tx).retireUnreadAuthority(tx, [entry.value.chatId!]);
                }
                await tx.execute(
                  'DELETE FROM live_unread_arrivals WHERE message_id IN '
                  '(SELECT id FROM messages WHERE apple_chat_guid = ? AND date_deleted_us IS NOT NULL)',
                  [entry.key],
                );
                retired.add(entry.key);
              }
              return retired;
            },
            beforeCommit: () {
              if (!mayRetire()) throw _PresenceChanged('active_work_before_commit');
            },
          )
          .then((retired) {
            _note('retired', retired.length);
            return retired;
          });
    } on _PresenceChanged catch (error) {
      _note('skip_${error.reason}', missing.length);
      return {};
    }
  }
}
