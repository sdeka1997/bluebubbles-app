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
  const NativeChatPresenceCapture(this.dataVersion, this.totalChanges, this.origins);
  final int dataVersion;
  final int totalChanges;
  final Map<String, int?> origins;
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

  static Future<(int, int)> _version(DbReader reader) async {
    final external = await reader.select('PRAGMA data_version');
    final local = await reader.select('SELECT total_changes() AS n');
    return (external.single['data_version'] as int, local.single['n'] as int);
  }

  Future<NativeChatPresenceCapture> capture() => db.snapshot((reader) async {
    final version = await _version(reader);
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
      SELECT o.guid, c.id FROM origins o LEFT JOIN chats c ON c.guid = o.guid
      WHERE o.guid IS NOT NULL AND o.guid NOT GLOB 'temp*' AND o.guid NOT GLOB 'new-group*'
        AND coalesce(c.text_field_text, '') = ''
        AND coalesce(c.text_field_attachments_json, '[]') = '[]'
        AND EXISTS (
          SELECT 1 FROM messages m INDEXED BY messages_apple_chat
          WHERE m.apple_chat_guid = o.guid AND m.original_rowid IS NOT NULL
            AND m.date_deleted_us IS NULL AND m.guid NOT GLOB 'temp*' LIMIT 1
        )
    ''');
    final origins = <String, int?>{
      for (final row in rows)
        if (!pending.contains(row['guid'])) row['guid'] as String: row['id'] as int?,
    };
    _note('captured', origins.length);
    return NativeChatPresenceCapture(version.$1, version.$2, Map.unmodifiable(origins));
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
              final version = await _version(tx);
              if (version.$1 != capture.dataVersion) throw _PresenceChanged('external_write');
              if (version.$2 != capture.totalChanges) throw _PresenceChanged('local_write');
              if (!mayRetire()) throw _PresenceChanged('active_work');
              if ((await tx.select("SELECT 1 FROM storage_meta WHERE key = 'regroup_pending'")).isNotEmpty) {
                throw _PresenceChanged('pending_regroup');
              }
              final retired = <String>{};
              final now = DateTime.now().toUtc().microsecondsSinceEpoch;
              for (final entry in missing) {
                if (entry.value != null) {
                  final rows = await tx.select(
                    '''
              SELECT id FROM chats WHERE id = ? AND guid = ?
                AND coalesce(text_field_text, '') = ''
                AND coalesce(text_field_attachments_json, '[]') = '[]'
            ''',
                    [entry.value, entry.key],
                  );
                  if (rows.isEmpty) continue;
                }
                await tx.execute(
                  'UPDATE messages SET date_deleted_us = ? WHERE apple_chat_guid = ? AND date_deleted_us IS NULL',
                  [now, entry.key],
                );
                if (entry.value != null) {
                  await tx.execute(
                    'UPDATE chats SET date_deleted_us = ?, has_unread_message = 0 '
                    'WHERE id = ? AND date_deleted_us IS NULL',
                    [now, entry.value],
                  );
                  await ChatRepo(tx).retireUnreadAuthority(tx, [entry.value!]);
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
