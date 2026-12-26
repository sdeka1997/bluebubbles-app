import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';

Set<String>? completeNativeChatGuids(dynamic data) {
  if (data is! Map || data['chats'] is! List) return null;
  final guids = <String>{};
  for (final entry in data['chats'] as List) {
    if (entry is! Map ||
        entry['guid'] is! String ||
        (entry['guid'] as String).isEmpty ||
        entry['read'] is! bool ||
        !guids.add(entry['guid'] as String))
      return null;
  }
  return guids;
}

class NativeChatPresenceCapture {
  const NativeChatPresenceCapture(this.dataVersion, this.totalChanges, this.origins);
  final int dataVersion;
  final int totalChanges;
  final Map<int, String> origins;
}

class _PresenceChanged implements Exception {}

/// Reuses a complete native chat snapshot; never contacts the server itself.
class NativeChatPresenceRepo {
  NativeChatPresenceRepo(this.db);
  final Db db;

  static Future<(int, int)> _version(DbReader reader) async {
    final external = await reader.select('PRAGMA data_version');
    final local = await reader.select('SELECT total_changes() AS n');
    return (external.single['data_version'] as int, local.single['n'] as int);
  }

  Future<NativeChatPresenceCapture> capture() => db.snapshot((reader) async {
    final version = await _version(reader);
    // GUID prefix lookup visits temporary attempts, not the historical timeline.
    final pending = (await reader.select(
      "SELECT DISTINCT apple_chat_guid FROM messages WHERE guid GLOB 'temp*' AND date_deleted_us IS NULL",
    )).map((r) => r['apple_chat_guid']).whereType<String>().toSet();
    final rows = await reader.select('''
      SELECT c.id, c.guid FROM chats c
      WHERE c.date_deleted_us IS NULL
        AND c.guid NOT GLOB 'temp*' AND c.guid NOT GLOB 'new-group*'
        AND coalesce(c.text_field_text, '') = ''
        AND coalesce(c.text_field_attachments_json, '[]') = '[]'
        AND EXISTS (
          SELECT 1 FROM messages m INDEXED BY messages_apple_chat
          WHERE m.apple_chat_guid = c.guid AND m.original_rowid IS NOT NULL
            AND m.guid NOT GLOB 'temp*' LIMIT 1
        )
    ''');
    final origins = <int, String>{
      for (final row in rows)
        if (!pending.contains(row['guid'])) row['id'] as int: row['guid'] as String,
    };
    return NativeChatPresenceCapture(version.$1, version.$2, Map.unmodifiable(origins));
  });

  Future<Set<String>> retire(
    NativeChatPresenceCapture capture,
    Set<String>? present, {
    required bool Function() mayRetire,
  }) async {
    if (present == null || capture.origins.isEmpty) return {};
    final missing = capture.origins.entries.where((e) => !present.contains(e.value)).toList();
    if (missing.isEmpty) return {};
    try {
      return await db.writeWithCommitGuard((tx) async {
        final version = await _version(tx);
        if (version.$1 != capture.dataVersion ||
            version.$2 != capture.totalChanges ||
            !mayRetire() ||
            (await tx.select("SELECT 1 FROM storage_meta WHERE key = 'regroup_pending'")).isNotEmpty) {
          // Roll back rather than consuming unrelated queued regroup work.
          throw _PresenceChanged();
        }
        final retired = <String>{};
        final now = DateTime.now().toUtc().microsecondsSinceEpoch;
        for (final entry in missing) {
          final rows = await tx.select(
            '''
            SELECT id FROM chats WHERE id = ? AND guid = ? AND date_deleted_us IS NULL
              AND coalesce(text_field_text, '') = ''
              AND coalesce(text_field_attachments_json, '[]') = '[]'
          ''',
            [entry.key, entry.value],
          );
          if (rows.isEmpty) continue;
          await tx.execute(
            'UPDATE messages SET date_deleted_us = ? WHERE apple_chat_guid = ? AND date_deleted_us IS NULL',
            [now, entry.value],
          );
          await tx.execute('UPDATE chats SET date_deleted_us = ?, has_unread_message = 0 WHERE id = ?', [
            now,
            entry.key,
          ]);
          await ChatRepo(tx).retireUnreadAuthority(tx, [entry.key]);
          retired.add(entry.value);
        }
        return retired;
      }, beforeCommit: () {
        if (!mayRetire()) throw _PresenceChanged();
      });
    } on _PresenceChanged {
      return {};
    }
  }
}
