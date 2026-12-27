import 'dart:convert';
import 'dart:io';
import 'package:bluebubbles/database/sqlite/recovery_storage.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_preview.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// Association identities from a committed transaction; not message/status data.
class CommittedHistoryRecovery {
  CommittedHistoryRecovery(this.operation, Iterable<RecoveredAssociation> associations)
    : associations = List.unmodifiable(associations);
  final String operation;
  final List<RecoveredAssociation> associations;
  Set<int> get affectedChatIds => {
    for (final row in associations) ...[if (row.sourceChatId != null) row.sourceChatId!, row.destinationChatId],
  };
}

class RecoveredAssociation {
  const RecoveredAssociation(this.guid, this.sourceChatId, this.destinationChatId);
  final String guid;
  final int? sourceChatId;
  final int destinationChatId;
}

class RecoveryPlan {
  RecoveryPlan._(this.guid, this.inventory, this.stamp, this.schema);
  final String? guid; // null denotes an explicitly reviewed multi-chat operation
  final HistoryRecoveryInventory inventory;
  final String stamp;
  final String schema;
}

/// Explicit local association repair only. No resend, status inference or Undo.
/// Conservative global revisions invalidate review even for unrelated updates.
class HistoryRecoveryRestore {
  HistoryRecoveryRestore(this.db, this.directory);
  final Db db;
  final Directory directory;
  static bool candidate(Map<String, Object?> r) =>
      r['classification'] == 'ambiguousUnlinked' || r['classification'] == 'ambiguousMisfiled';

  static Future<void> _stable(DbReader r) async {
    if ((await r.select("SELECT 1 FROM storage_meta WHERE key = 'regroup_pending'")).isNotEmpty) {
      throw StateError('Conversation regroup pending. Wait, then review again. Nothing restored.');
    }
  }

  static Future<String> _stamp(DbReader r) async => jsonEncode(await r.select('SELECT * FROM history_recovery_clock'));
  static Future<String> _schema(DbReader r) async => jsonEncode([
    await r.select('PRAGMA user_version'),
    await r.select('SELECT type, name, sql FROM sqlite_master ORDER BY type, name'),
  ]);

  Future<void> _prepareReview() async {
    // Opt-in bookkeeping only. Never run on startup, and never flush a pending
    // regroup as an incidental effect of opening this page.
    await db.write((tx) async {
      await _stable(tx);
      await tx.execute(
        'CREATE TABLE IF NOT EXISTS history_recovery_clock (identity TEXT NOT NULL, generation INTEGER NOT NULL)',
      );
      await tx.execute(
        "INSERT INTO history_recovery_clock SELECT lower(hex(randomblob(16))), 0 WHERE NOT EXISTS (SELECT 1 FROM history_recovery_clock)",
      );
      await tx.execute(
        'CREATE TABLE IF NOT EXISTS history_recovery_journal (operation TEXT PRIMARY KEY, request TEXT NOT NULL, backup TEXT NOT NULL, digest TEXT NOT NULL, evidence TEXT NOT NULL)',
      );
      for (final table in ['messages', 'chats', 'handles', 'chat_handles', 'contact_handles']) {
        for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
          await tx.execute(
            'CREATE TRIGGER IF NOT EXISTS recovery_${table}_${event.toLowerCase()} AFTER $event ON $table BEGIN UPDATE history_recovery_clock SET generation = generation + 1; END',
          );
        }
      }
      await _stable(tx);
    });
  }

  Future<RecoveryPlan> review(String guid) async {
    await _prepareReview();
    return db.snapshot((r) async {
      await _stable(r);
      return RecoveryPlan._(
        guid,
        await HistoryRecoveryPreview(r).scan(guid, candidatesOnly: true),
        await _stamp(r),
        await _schema(r),
      );
    });
  }

  Future<RecoveryPlan> reviewAll() async {
    await _prepareReview();
    return db.readOffIsolate((0, null, null), _readBulk);
  }

  static Future<RecoveryPlan> _readBulk(DbReader r, (int, String?, String?) args) async {
    await _stable(r);
    final stamp = await _stamp(r);
    final schema = await _schema(r);
    if (args.$2 != null && (stamp != args.$2 || schema != args.$3)) throw StateError('Review is stale');
    return RecoveryPlan._(null, await HistoryRecoveryPreview(r).scanAll(r, afterId: args.$1), stamp, schema);
  }

  /// Selects from the same review generation, including eligible rows on other pages.
  Future<List<int>> eligibleIdsForDestination(RecoveryPlan plan, int destinationId) {
    if (plan.guid != null || !plan.inventory.rows.any((row) => row['destination_id'] == destinationId)) {
      throw ArgumentError('Destination is not in this review page');
    }
    return db.readOffIsolate((destinationId, plan.stamp, plan.schema), _readDestinationIds);
  }

  static Future<List<int>> _readDestinationIds(DbReader reader, (int, String, String) args) async {
    await _checkReview(reader, args.$2, args.$3);
    return HistoryRecoveryPreview(reader).eligibleIdsForDestination(reader, args.$1);
  }

  /// Read one displayed bulk row without granting fresh restore authority.
  Future<String?> readMessageDetail(RecoveryPlan plan, int id) async {
    if (plan.guid != null) return null;
    final displayed = plan.inventory.rows.where((row) => row['id'] == id);
    if (displayed.isEmpty) return null;
    final guid = displayed.single['guid'];
    return db.snapshot((r) async {
      await _checkReview(r, plan.stamp, plan.schema);
      final rows = await r.select('SELECT text FROM messages WHERE id = ? AND guid = ? AND date_deleted_us IS NULL', [
        id,
        guid,
      ]);
      return rows.isEmpty ? null : rows.single['text'] as String?;
    });
  }

  static Future<void> _checkReview(DbReader r, String expectedStamp, String expectedSchema) async {
    await _stable(r);
    if (await _stamp(r) != expectedStamp || await _schema(r) != expectedSchema) throw StateError('Review is stale');
  }

  /// Another bounded page from the SAME immutable review generation. A live
  /// mutation invalidates it, never silently supplies fresh restore authority.
  Future<RecoveryPlan> page(RecoveryPlan plan, int afterId) => plan.guid == null
      ? db.readOffIsolate((afterId, plan.stamp, plan.schema), _readBulk)
      : db.snapshot((r) async {
          await _checkReview(r, plan.stamp, plan.schema);
          return RecoveryPlan._(
            plan.guid,
            await HistoryRecoveryPreview(r).scan(plan.guid!, afterId: afterId, candidatesOnly: true),
            plan.stamp,
            plan.schema,
          );
        });

  /// Replay the revision effects of the only permitted message association
  /// writes, including the latest-pointer updates they trigger on both chats.
  /// Revisions are mutation witnesses, so ignoring the table would conceal an
  /// unrelated write or an erased witness. Compare the complete expected state.
  Future<void> _verifyNativeOriginRevisions(WriteTx tx, List<Map<String, Object?>> rows) async {
    final values = List.filled(rows.length, '(?, ?)').join(', ');
    final arguments = <Object?>[for (final row in rows) ...[row['id'], row['destination_id']]];
    final expected = '''
      WITH selected(id, destination_id) AS (VALUES $values),
      writes(guid) AS (
        SELECT coalesce(m.apple_chat_guid, c.guid)
          FROM selected s JOIN recovery_before.messages m ON m.id = s.id
          LEFT JOIN recovery_before.chats c ON c.id = m.chat_id
        UNION ALL
        SELECT coalesce(m.apple_chat_guid, c.guid)
          FROM selected s JOIN recovery_before.messages m ON m.id = s.id
          JOIN recovery_before.chats c ON c.id = s.destination_id
        UNION ALL
        SELECT c.guid
          FROM selected s JOIN recovery_before.messages m ON m.id = s.id
          JOIN recovery_before.chats c ON c.id = s.destination_id OR c.id = m.chat_id
          CROSS JOIN (SELECT 0 UNION ALL SELECT 1)
          WHERE m.chat_id IS NOT s.destination_id
      ), advances AS (
        SELECT guid, count(*) AS amount FROM writes WHERE guid IS NOT NULL GROUP BY guid
      ), expected(guid, revision) AS (
        SELECT b.guid, b.revision + coalesce(a.amount, 0)
          FROM recovery_before.native_origin_revisions b LEFT JOIN advances a ON a.guid = b.guid
        UNION ALL
        SELECT a.guid, a.amount FROM advances a
          WHERE NOT EXISTS (SELECT 1 FROM recovery_before.native_origin_revisions b WHERE b.guid = a.guid)
      )
    ''';
    for (final difference in [
      'SELECT guid, revision FROM main.native_origin_revisions EXCEPT SELECT * FROM expected',
      'SELECT * FROM expected EXCEPT SELECT guid, revision FROM main.native_origin_revisions',
    ]) {
      if ((await tx.select('$expected SELECT 1 FROM ($difference) LIMIT 1', arguments)).isNotEmpty) {
        throw StateError('Unexpected recovery change in native_origin_revisions; rolled back');
      }
    }
  }

  // Compare in SQLite against the validated, read-only consistent backup.
  // Primary-key joins stream comparisons: no whole-message Dart maps/JSON or
  // body-sized SQL sort. Only a one-row mismatch flag crosses the SQL boundary.
  Future<void> _verifyPreserved(WriteTx tx, List<Map<String, Object?>> rows) async {
    String q(String s) => '"${s.replaceAll('"', '""')}"';
    final tables = await tx.select(
      "SELECT name FROM main.sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%'",
    );
    for (final table in tables) {
      final name = table['name'] as String;
      if (name == 'history_recovery_clock' || name == 'history_recovery_journal') continue;
      if (name == 'native_origin_revisions') {
        await _verifyNativeOriginRevisions(tx, rows);
        continue;
      }
      final columns = await tx.select('PRAGMA main.table_xinfo(${q(name)})');
      final keys = columns.where((c) => (c['pk'] as int) > 0).map((c) => c['name'] as String).toList();
      // Ordinary rowid tables without a declared PK are still uniquely keyed.
      if (keys.isEmpty) keys.add('rowid');
      final join = keys.map((c) => 'a.${q(c)} IS b.${q(c)} COLLATE BINARY').join(' AND ');
      final differences = <String>[];
      for (final column in columns) {
        final c = column['name'] as String;
        var expected = 'b.${q(c)}';
        if (name == 'messages' && c == 'chat_id') {
          expected =
              'CASE b.id ${rows.map((r) => "WHEN ${r['id']} THEN ${r['destination_id']}").join(' ')} ELSE b.chat_id END';
        }
        if (name == 'chats' && (c == 'latest_message_id' || c == 'latest_message_date_us')) {
          final affected = rows.expand((r) => [r['chat_id'], r['destination_id']]).whereType<int>().toSet().join(',');
          final value = c == 'latest_message_id' ? 'id' : 'date_created_us';
          expected =
              'CASE WHEN b.id IN ($affected) THEN (SELECT $value FROM main.messages INDEXED BY messages_listing WHERE chat_id = b.id AND date_deleted_us IS NULL AND date_created_us IS NOT NULL AND coalesce(item_type, 0) = 0 ORDER BY sort_at_us DESC, id DESC LIMIT 1) ELSE b.${q(c)} END';
        }
        differences.add('a.${q(c)} IS NOT ($expected) COLLATE BINARY');
      }
      final changed = await tx.select(
        'SELECT 1 FROM recovery_before.${q(name)} b LEFT JOIN main.${q(name)} a ON $join WHERE a.${q(keys.first)} IS NULL OR ${differences.join(' OR ')} LIMIT 1',
      );
      final added = await tx.select(
        'SELECT 1 FROM main.${q(name)} a WHERE NOT EXISTS (SELECT 1 FROM recovery_before.${q(name)} b WHERE $join) LIMIT 1',
      );
      if (changed.isNotEmpty || added.isNotEmpty) throw StateError('Unexpected recovery change in $name; rolled back');
    }
  }

  Future<CommittedHistoryRecovery> restore(RecoveryPlan plan, Set<int> ids, String operation) async {
    final selected = ids.toList()..sort(); // freeze before any asynchronous boundary
    if (selected.isEmpty || !RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(operation)) {
      throw ArgumentError('An explicit nonempty selection and unique operation ID are required.');
    }
    if (selected.length > HistoryRecoveryPreview.pageLimit) throw ArgumentError('Selection exceeds page limit');
    final request = jsonEncode([plan.guid, plan.stamp, selected]);
    final previous = await _committedResult(operation, request);
    if (previous != null) return previous;
    try {
      return await _restoreNew(plan, selected, operation, request);
    } catch (_) {
      // COMMIT may have succeeded before connection/filesystem cleanup failed.
      // Only durable matching journal evidence establishes success, never the
      // in-memory result prepared inside a transaction that may roll back.
      final committed = await _committedResult(operation, request);
      if (committed != null) return committed;
      rethrow;
    }
  }

  Future<CommittedHistoryRecovery?> _committedResult(String operation, String request) async {
    final previous = await db.select('SELECT request, evidence FROM history_recovery_journal WHERE operation = ?', [
      operation,
    ]);
    if (previous.isNotEmpty) {
      if (previous.single['request'] != request) throw StateError('Operation ID already used');
      final evidence = jsonDecode(previous.single['evidence'] as String) as Map<String, dynamic>;
      return CommittedHistoryRecovery(
        operation,
        (evidence['rows'] as List).map(
          (row) => RecoveredAssociation(row['guid'] as String, row['chat_id'] as int?, row['destination_id'] as int),
        ),
      ); // never reapply
    }
    return null;
  }

  Future<CommittedHistoryRecovery> _restoreNew(
    RecoveryPlan plan,
    List<int> selected,
    String operation,
    String request,
  ) async {
    final storage = RecoveryStorage();
    await storage.prepare(directory);
    final pages = (await db.select('PRAGMA page_count')).single.values.single as int;
    final pageSize = (await db.select('PRAGMA page_size')).single.values.single as int;
    final reservation = await storage.reserve(directory, pages * pageSize + 16 * 1024 * 1024);
    late CommittedHistoryRecovery committed;
    try {
      final backup = File('${directory.path}/$operation.sqlite');
      // VACUUM INTO is a SQLite-consistent snapshot including committed WAL data.
      // A concurrent mutation is detected against the review stamp under writer lock.
      await db.backupForRecovery(backup);
      final raw = sqlite.sqlite3.open(backup.path, mode: sqlite.OpenMode.readOnly);
      try {
        if (raw.select('PRAGMA integrity_check(1)').single.values.single != 'ok' ||
            raw.select('SELECT 1 FROM pragma_foreign_key_check LIMIT 1').isNotEmpty ||
            jsonEncode([
                  raw.select('PRAGMA user_version').map((r) => Map<String, Object?>.from(r)).toList(),
                  raw
                      .select('SELECT type, name, sql FROM sqlite_master ORDER BY type, name')
                      .map((r) => Map<String, Object?>.from(r))
                      .toList(),
                ]) !=
                plan.schema ||
            jsonEncode(
                  raw.select('SELECT * FROM history_recovery_clock').map((r) => Map<String, Object?>.from(r)).toList(),
                ) !=
                plan.stamp) {
          throw StateError('Backup is invalid or review is stale. Review again.');
        }
      } finally {
        raw.dispose();
      }
      storage.privateMode(backup.path, 0x180); // 0600
      final file = await backup.open(mode: FileMode.append);
      try {
        await file.flush();
      } finally {
        await file.close();
      }
      storage.syncDirectory(directory);
      final digest = (await sha256.bind(backup.openRead()).first).toString();
      await db.recoveryWrite(backup, (tx) async {
        await _stable(tx);
        if (await _stamp(tx) != plan.stamp || await _schema(tx) != plan.schema) {
          throw StateError('Review is stale. Review and select again.');
        }
        final preview = HistoryRecoveryPreview(tx);
        final guid = plan.guid;
        final rows = guid == null
            ? await preview.selectedAcrossChats(tx, selected)
            : (await preview.inventory(guid, onlyIds: selected)).where(candidate).toList();
        if (rows.length != selected.length) throw StateError('Invalid selection');
        committed = CommittedHistoryRecovery(
          operation,
          rows.map(
            (row) => RecoveredAssociation(row['guid'] as String, row['chat_id'] as int?, row['destination_id'] as int),
          ),
        );
        for (final row in rows) {
          await tx.execute('UPDATE messages SET chat_id = ? WHERE id = ?', [row['destination_id'], row['id']]);
        }
        final afterStamp = await _stamp(tx);
        final journalValues = <Object?>[
          operation,
          request,
          backup.path,
          digest,
          jsonEncode({
            'before': plan.stamp,
            'after': afterStamp,
            'rows': [
              for (final row in rows)
                {
                  for (final key in ['id', 'guid', 'apple_chat_guid', 'chat_id', 'destination_id', 'date_deleted_us'])
                    key: row[key],
                },
            ],
          }),
        ];
        await tx.execute('INSERT INTO history_recovery_journal VALUES (?, ?, ?, ?, ?)', journalValues);
        const expectedJournal = 'SELECT * FROM recovery_before.history_recovery_journal UNION ALL SELECT ?, ?, ?, ?, ?';
        for (final query in [
          'SELECT * FROM main.history_recovery_journal EXCEPT SELECT * FROM ($expectedJournal)',
          '$expectedJournal EXCEPT SELECT * FROM main.history_recovery_journal',
        ]) {
          if ((await tx.select('SELECT 1 FROM ($query) LIMIT 1', journalValues)).isNotEmpty) {
            throw StateError('Unexpected recovery journal change');
          }
        }
        await _verifyPreserved(tx, rows);
        if (await _stamp(tx) != afterStamp) throw StateError('Journal changed recovery clock');
        // Last check after ALL application writes. Db.write's post-callback
        // regroup therefore has no work; subsequent statements only COMMIT.
        await _stable(tx);
      });
    } finally {
      await reservation.parent.delete(recursive: true);
    }
    return committed;
  }
}
