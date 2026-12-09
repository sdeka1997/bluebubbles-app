import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_preview.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';

class RepairPage<T> {
  const RepairPage(this.items, this.nextAfterId);
  final List<T> items;
  final int? nextAfterId;
}

class RepairConversation {
  const RepairConversation(this.chatId, this.chatGuid, this.label, this.count);
  final int chatId;
  final String chatGuid;
  final String label;
  final int count;
}

class PendingRepairTarget {
  const PendingRepairTarget(this.id, this.chatId, this.guid, this.chatGuid);
  final int id;
  final int chatId;
  final String guid;
  final String chatGuid;
}

typedef RepairScan = ({
  RepairPage<RepairConversation> history,
  int ceiling,
  int pending,
  int excluded,
  int unknownOrigin,
});

// Only scalar counts and keyset pages cross the isolate boundary. Every call
// owns its read snapshot; none is held while a page is displayed or a GET runs.
Future<RepairScan> scanMessageRepair(Db db) => db.readOffIsolate(null, _scan);

Future<RepairScan> _scan(DbReader reader, Null _) async {
  final inventory = MessageRepairInventory(reader);
  final ceiling = await inventory.statusCeiling();
  final history = await inventory.history();
  final pending = await inventory.pendingCount(ceiling);
  final skipped = await inventory.skippedHistory();
  return (
    history: history,
    ceiling: ceiling,
    pending: pending,
    excluded: skipped.excluded,
    unknownOrigin: skipped.unknownOrigin,
  );
}

Future<RepairPage<RepairConversation>> pageRepairHistory(Db db, int afterId) =>
    db.readOffIsolate(afterId, _pageHistory);

Future<RepairPage<RepairConversation>> _pageHistory(DbReader reader, int afterId) =>
    MessageRepairInventory(reader).history(afterId: afterId);

Future<RepairPage<PendingRepairTarget>> pagePendingRepair(
  Db db, {
  required int ceiling,
  required int afterId,
  required int pageSize,
}) => db.readOffIsolate((ceiling, afterId, pageSize), _pagePending);

Future<RepairPage<PendingRepairTarget>> _pagePending(DbReader reader, (int, int, int) args) =>
    MessageRepairInventory(reader).pending(ceiling: args.$1, afterId: args.$2, pageSize: args.$3);

/// Local discovery only. No plan, message body, hydration, network, or writes.
class MessageRepairInventory {
  MessageRepairInventory(this.db);
  final DbReader db;
  static const pageLimit = 50;

  Future<({int excluded, int unknownOrigin})> skippedHistory() async {
    final rows = await db.select('''
      WITH ${HistoryRecoveryPreview.liveRoutingSql}
      SELECT coalesce(sum(CASE WHEN r.destination_id IS NOT NULL AND p.chat_id IS NOT r.destination_id
        AND (p.date_deleted_us IS NOT NULL OR p.guid IS NULL OR p.guid = ''
          OR ${HistoryRecoveryPreview.excludedFromRecoveryTimelineSql}) THEN 1 ELSE 0 END), 0) AS excluded,
        coalesce(sum(CASE WHEN r.destination_id IS NULL AND p.chat_id IS NULL THEN 1 ELSE 0 END), 0) AS unknown_origin
      FROM messages p LEFT JOIN routing r ON r.guid = p.apple_chat_guid
      ''');
    return (excluded: rows.single['excluded'] as int, unknownOrigin: rows.single['unknown_origin'] as int);
  }

  Future<RepairPage<RepairConversation>> history({int afterId = 0, int pageSize = pageLimit}) async {
    _validatePage(afterId, pageSize);
    // Keyset over destinations, never over individual messages. Each count is
    // complete even when the candidate conversation has very many rows.
    final rows = await db.select(
      '''
      WITH ${HistoryRecoveryPreview.liveRoutingSql}, grouped AS (
        SELECT r.destination_id, count(*) AS n FROM routing r
        CROSS JOIN messages p INDEXED BY messages_apple_chat
        WHERE r.destination_id > ? AND p.apple_chat_guid = r.guid AND p.apple_chat_guid IS NOT NULL
          AND p.chat_id IS NOT r.destination_id AND p.date_deleted_us IS NULL
          AND p.guid IS NOT NULL AND p.guid != ''
          AND (${HistoryRecoveryPreview.excludedFromRecoveryTimelineSql}) IS NOT TRUE
        GROUP BY r.destination_id ORDER BY r.destination_id LIMIT ?
      )
      SELECT c.id, c.guid, g.n, substr(coalesce(nullif(trim(c.display_name), ''),
        nullif(trim(c.latest_group_title), ''), nullif(trim(c.chat_identifier), ''), c.guid), 1, 200) AS label
      FROM grouped g JOIN chats c ON c.id = g.destination_id ORDER BY c.id
      ''',
      [afterId, pageSize + 1],
    );
    final items = rows
        .take(pageSize)
        .map((r) => RepairConversation(r['id'] as int, r['guid'] as String, r['label'] as String, r['n'] as int))
        .toList(growable: false);
    return RepairPage(items, rows.length > pageSize ? items.last.chatId : null);
  }

  // Bound a run without holding a read transaction open across network calls.
  // Rows may cease to qualify: refresh revalidates the exact row before writing.
  Future<int> statusCeiling() async =>
      (await db.select('SELECT coalesce(max(id), 0) AS id FROM messages')).single['id'] as int;

  static const _pendingWhere =
      '''
      FROM messages m CROSS JOIN chats c ON c.id = m.chat_id
      WHERE m.id > ? AND m.id <= ? AND c.date_deleted_us IS NULL
        AND m.date_deleted_us IS NULL AND m.date_created_us IS NOT NULL
        AND m.associated_message_guid IS NULL AND ${MessageRepo.transcriptVisibleSql}
        AND m.apple_chat_guid != '' AND m.is_from_me = 1 AND m.error = 0
        AND m.is_sent = 0 AND m.is_delivered = 0 AND m.date_delivered_us IS NULL AND m.date_read_us IS NULL
        AND m.guid != '' AND substr(m.guid, 1, 4) != 'temp' AND m.guid NOT GLOB '*[^A-Za-z0-9_-]*'
      ''';

  Future<int> pendingCount(int ceiling) async =>
      (await db.select('SELECT count(*) AS n $_pendingWhere', [0, ceiling])).single['n'] as int;

  Future<RepairPage<PendingRepairTarget>> pending({
    required int ceiling,
    int afterId = 0,
    int pageSize = pageLimit,
  }) async {
    _validatePage(afterId, pageSize);
    // Keep the rowid range as the outer loop, including after ANALYZE. Page by
    // rowid rather than OFFSET; even sparse history is visited at most once/run.
    final rows = await db.select(
      '''
      SELECT m.id, m.chat_id, m.guid, c.guid AS chat_guid
      $_pendingWhere ORDER BY m.id LIMIT ?
      ''',
      [afterId, ceiling, pageSize + 1],
    );
    final items = rows
        .take(pageSize)
        .map(
          (r) =>
              PendingRepairTarget(r['id'] as int, r['chat_id'] as int, r['guid'] as String, r['chat_guid'] as String),
        )
        .toList(growable: false);
    return RepairPage(items, rows.length > pageSize ? items.last.id : null);
  }

  void _validatePage(int afterId, int pageSize) {
    if (afterId < 0 || pageSize < 1 || pageSize > pageLimit) throw ArgumentError('Invalid repair inventory page');
  }
}
