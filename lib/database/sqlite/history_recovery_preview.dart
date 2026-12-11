import 'package:bluebubbles/database/sqlite/db.dart';

class HistoryRecoveryInventory {
  const HistoryRecoveryInventory(
    this.rows,
    this.unassignedUnlinkedCount, {
    this.counts = const {},
    this.hasMore = false,
    this.nextAfterId,
  });
  final List<Map<String, Object?>> rows;

  /// Complete classification counts, NOT counts of the displayed page.
  final Map<String, int> counts;
  final bool hasMore;
  final int? nextAfterId;
  final int unassignedUnlinkedCount;
  int get totalCount => counts.values.fold(0, (a, b) => a + b);
}

/// Read-only inventory, NEVER restore authority. Origin is not consent.
class HistoryRecoveryPreview {
  HistoryRecoveryPreview(this.db);
  final DbReader db;
  static const pageLimit = 100;
  static const excerptLimit = 256;

  // Shared with the app-wide local discovery. An origin, unlike a current
  // filing, identifies the destination, but never authorizes a restore.
  static const liveRoutingSql = '''live_threads AS MATERIALIZED (
      SELECT thread_key, min(id) AS id FROM chats WHERE date_deleted_us IS NULL AND thread_key IS NOT NULL GROUP BY thread_key
    ), routing AS MATERIALIZED (
      SELECT o.guid, CASE WHEN o.date_deleted_us IS NULL THEN coalesce(t.id, o.id) END AS destination_id
      FROM chats o LEFT JOIN live_threads t ON t.thread_key = o.thread_key
    )''';

  // Alias p is the message projection; destination_id is the live destination,
  // not the possibly stale chat_id. This is also used by the restore review.
  static const excludedFromRecoveryTimelineSql =
      'p.associated_message_guid IS NOT NULL OR p.date_created_us IS NULL '
      'OR (p.is_from_me = 0 AND p.handle_id IS NOT NULL AND p.handle_id != 0 '
      'AND p.original_rowid IS NOT NULL AND p.handle_relation_id IS NULL '
      'AND NOT EXISTS (SELECT 1 FROM handles h WHERE h.original_rowid = p.handle_id) '
      'AND EXISTS (SELECT 1 FROM chat_handles h WHERE h.chat_id = destination_id)) '
      'OR (coalesce(p.item_type, 0) = 3 AND coalesce(p.group_action_type, 0) = 3)';

  // The same eligibility predicate feeds discovery, bulk review, and revalidation.
  static const bulkCandidateWhere =
      "p.chat_id IS NOT r.destination_id AND p.date_deleted_us IS NULL "
      "AND p.guid IS NOT NULL AND p.guid != '' AND ($excludedFromRecoveryTimelineSql) IS NOT TRUE";
  static const _bulkFrom =
      'FROM routing r CROSS JOIN messages p INDEXED BY messages_apple_chat '
      'JOIN chats c ON c.id = r.destination_id '
      'WHERE p.apple_chat_guid = r.guid AND p.apple_chat_guid IS NOT NULL AND $bulkCandidateWhere';
  static const _bulkColumns = 'p.id, p.guid, p.chat_id, p.apple_chat_guid, p.date_deleted_us, r.destination_id';

  Future<HistoryRecoveryInventory> scanAll(DbReader r, {int afterId = 0}) async {
    if (afterId < 0) throw ArgumentError('Invalid recovery page');
    final total = (await r.select(
      'WITH $liveRoutingSql SELECT count(*) AS n, count(p.chat_id) AS misfiled $_bulkFrom',
    )).single;
    final misfiled = total['misfiled'] as int;
    // Limit the page before reading bodies. Classify on this reader (the
    // background isolate for file DBs); return only bounded display fields.
    final page = await r.select(
      'WITH $liveRoutingSql, page AS MATERIALIZED (SELECT $_bulkColumns, p.date_created_us, '
      "substr(coalesce(nullif(trim(c.display_name), ''), nullif(trim(c.latest_group_title), ''), "
      "nullif(trim(c.chat_identifier), ''), c.guid), 1, 200) AS destination_label, "
      "CASE WHEN p.chat_id IS NULL THEN 'ambiguousUnlinked' ELSE 'ambiguousMisfiled' END AS classification "
      '$_bulkFrom AND p.id > ? ORDER BY p.id LIMIT ?) '
      'SELECT page.*, m.text '
      'FROM page CROSS JOIN messages m ON m.id = page.id ORDER BY page.id',
      [afterId, pageLimit + 1],
    );
    final rows = List<Map<String, Object?>>.unmodifiable(
      page.take(pageLimit).map((row) {
        final fields = Map<String, Object?>.of(row);
        final body = (fields['text'] as String?)?.trim();
        // Bound the display excerpt after trimming; the detail read still returns the original.
        fields['text'] = body == null ? null : String.fromCharCodes(body.runes.take(excerptLimit));
        final link = _standaloneLink(body);
        if (link != null) {
          final host = link.host;
          final path = link.path;
          fields['link_host'] = host.length > excerptLimit ? host.substring(0, excerptLimit) : host;
          if (path.isNotEmpty && path != '/') {
            fields['link_path'] = path.length > excerptLimit ? path.substring(0, excerptLimit) : path;
          }
        }
        return Map<String, Object?>.unmodifiable(fields);
      }),
    );
    return HistoryRecoveryInventory(
      rows,
      0,
      counts: {'ambiguousUnlinked': (total['n'] as int) - misfiled, 'ambiguousMisfiled': misfiled},
      hasMore: page.length > pageLimit,
      nextAfterId: rows.isEmpty ? null : rows.last['id'] as int,
    );
  }

  static final _linkWhitespace = RegExp(r'\s');

  static Uri? _standaloneLink(String? body) {
    if (body == null || _linkWhitespace.hasMatch(body)) return null;
    final uri = Uri.tryParse(body);
    if (uri == null || !const {'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) return null;
    return uri;
  }

  Future<List<int>> eligibleIdsForDestination(DbReader r, int destinationId) async {
    final rows = await r.select(
      'WITH $liveRoutingSql SELECT p.id $_bulkFrom AND r.destination_id = ? ORDER BY p.id LIMIT ?',
      [destinationId, pageLimit + 1],
    );
    return [for (final row in rows) row['id'] as int];
  }

  Future<List<Map<String, Object?>>> selectedAcrossChats(DbReader r, List<int> ids) => r.select(
    'WITH $liveRoutingSql SELECT $_bulkColumns $_bulkFrom '
    'AND p.id IN (${List.filled(ids.length, '?').join(',')}) ORDER BY p.id',
    ids,
  );

  static const _destination =
      'CASE WHEN o.date_deleted_us IS NULL THEN '
      'coalesce((SELECT min(t.id) FROM chats t WHERE t.thread_key = o.thread_key '
      'AND t.date_deleted_us IS NULL AND o.thread_key IS NOT NULL), o.id) END';

  // Resolve routing once, then union two INDEXED candidate-ID ranges. No
  // correlated canonical lookup per message, and no whole-database text read.
  Future<(String, List<Object?>)> _query(DbReader r, String guid, {int afterId = 0, List<int>? onlyIds}) async {
    final selected = await r.select(
      'SELECT $_destination AS destination_id FROM chats o WHERE o.guid = ? AND o.date_deleted_us IS NULL',
      [guid],
    );
    if (selected.isEmpty) throw StateError('Conversation no longer exists. Reopen the preview.');
    final id = selected.single['destination_id'];
    final restricted = onlyIds == null ? '' : ' AND m.id IN (${List.filled(onlyIds.length, '?').join(',')})';
    return (
      '''WITH $liveRoutingSql, copies AS MATERIALIZED (
      SELECT c.id FROM chats c JOIN chats s ON s.id = ? WHERE c.id = s.id OR (s.thread_key IS NOT NULL AND c.thread_key = s.thread_key)
    ), candidates AS (
      SELECT m.id FROM routing r CROSS JOIN messages m INDEXED BY messages_apple_chat
      WHERE r.destination_id = ? AND m.apple_chat_guid = r.guid AND m.apple_chat_guid IS NOT NULL AND m.id > ?$restricted
      UNION
      SELECT m.id FROM copies c CROSS JOIN messages m INDEXED BY messages_chat_time
      WHERE m.chat_id = c.id AND +m.id > ?$restricted
    ), projected AS (
      SELECT m.id, m.guid, m.chat_id, m.apple_chat_guid, m.original_rowid,
      m.date_created_us, m.date_deleted_us, m.is_sent, m.associated_message_guid,
      m.item_type, m.group_action_type, m.is_from_me, m.handle_id, m.handle_relation_id,
      o.destination_id FROM candidates c CROSS JOIN messages m ON m.id = c.id LEFT JOIN routing o ON o.guid = m.apple_chat_guid
     ), classified AS ('''
          'SELECT p.*, CASE '
          "WHEN date_deleted_us IS NOT NULL THEN 'deletedSkipped' "
          "WHEN destination_id IS NULL THEN 'unknownOriginSkipped' "
          "WHEN destination_id != ? THEN 'otherConversationSkipped' "
          "WHEN guid IS NULL OR guid = '' THEN 'missingIdentitySkipped' "
          'WHEN $excludedFromRecoveryTimelineSql '
          "THEN 'timelineExcludedSkipped' "
          "WHEN chat_id = destination_id THEN 'alreadyAssociated' "
          "WHEN chat_id IS NULL THEN 'ambiguousUnlinked' "
          "ELSE 'ambiguousMisfiled' END AS classification "
          'FROM projected p) ',
      [id, id, afterId, ...?onlyIds, afterId, ...?onlyIds, id],
    );
  }

  Future<HistoryRecoveryInventory> scan(
    String guid, {
    int afterId = 0,
    int pageSize = pageLimit,
    bool candidatesOnly = false,
  }) => db.snapshot((r) async {
    if (pageSize < 1 || pageSize > pageLimit || afterId < 0) throw ArgumentError('Invalid recovery page');
    final all = await _query(r, guid);
    final totals = await r.select(
      '${all.$1} SELECT classification, count(*) AS n FROM classified GROUP BY classification',
      all.$2,
    );
    final query = await _query(r, guid, afterId: afterId);
    final filter = candidatesOnly ? "WHERE p.classification IN ('ambiguousUnlinked', 'ambiguousMisfiled')" : '';
    final page = await r.select(
      '${query.$1} SELECT p.*, substr(m.text, 1, $excerptLimit) AS text FROM classified p JOIN messages m ON m.id = p.id $filter ORDER BY p.id LIMIT ?',
      [...query.$2, pageSize + 1],
    );
    final rows = page.take(pageSize).map((r) => Map<String, Object?>.unmodifiable(r)).toList();
    final unassigned = await r.select(
      'SELECT count(*) AS n FROM messages m INDEXED BY messages_chat_time LEFT JOIN chats o ON o.guid = m.apple_chat_guid WHERE m.chat_id IS NULL AND (o.id IS NULL OR o.date_deleted_us IS NOT NULL)',
    );
    return HistoryRecoveryInventory(
      List.unmodifiable(rows),
      unassigned.single['n'] as int,
      counts: Map.unmodifiable({for (final row in totals) row['classification'] as String: row['n'] as int}),
      hasMore: page.length > pageSize,
      nextAfterId: rows.isEmpty ? null : rows.last['id'] as int,
    );
  });

  /// Compatibility entry point is bounded too. Restore uses explicit IDs only.
  Future<List<Map<String, Object?>>> inventory(String guid, {List<int>? onlyIds}) async {
    if (onlyIds == null) return (await scan(guid)).rows;
    if (onlyIds.isEmpty || onlyIds.length > pageLimit) throw ArgumentError('Select at most $pageLimit rows');
    return db.snapshot((r) async {
      final query = await _query(r, guid, onlyIds: onlyIds);
      return r.select('${query.$1} SELECT * FROM classified ORDER BY id', query.$2);
    });
  }
}
