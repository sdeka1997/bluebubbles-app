import 'dart:convert';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:bluebubbles/utils/target_message_diagnostic.dart';
import 'package:bluebubbles/utils/target_message_runtime.dart';

/// Opt-in build configuration, not message business logic. Max two exact targets.
/// JSON array: [{"guid":"<exact message UUID>","chat":"<exact Apple chat GUID>"}].
/// Empty in ordinary builds. No network, UI creation, store opening or migration.
class TargetMessageExport {
  static const enabled = bool.fromEnvironment('BB_MESSAGE_DIAGNOSTICS');
  static const configured = enabled ? String.fromEnvironment('BB_DIAGNOSTIC_TARGETS') : '';
  static Future<List<Map<String, Object?>>> capture(
    String config,
    DbReader db, {
    Map<int, Map<String, Object?>>? retainedRuntime,
  }) async {
    if (config.isEmpty) return [];
    late List<dynamic> targets;
    try {
      if (config.length > 2048) throw const FormatException();
      final decoded = jsonDecode(config);
      if (decoded is! List || decoded.isEmpty || decoded.length > 2) throw const FormatException();
      final uuid = RegExp(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$');
      for (final target in decoded) {
        if (target is! Map ||
            target['guid'] is! String ||
            !uuid.hasMatch(target['guid']) ||
            target['chat'] is! String ||
            (target['chat'] as String).isEmpty ||
            (target['chat'] as String).length > 256) {
          throw const FormatException();
        }
      }
      targets = decoded;
    } catch (_) {
      return [
        {'configuration_error': 1},
      ];
    }
    final output = <Map<String, Object?>>[];
    for (final target in targets) {
      final guid = target['guid'] as String;
      final chat = target['chat'] as String;
      try {
        output.add(
          await db.snapshot((reader) async {
            final chats = await reader.select(
              'SELECT c.id, c.guid FROM chats c WHERE c.guid = ? OR '
              '(c.thread_key = (SELECT thread_key FROM chats WHERE guid = ?) AND c.date_deleted_us IS NULL) '
              'ORDER BY c.id LIMIT 16',
              [chat, chat],
            );
            final retained = retainedRuntime?[output.length];
            final runtimeAt = retained?['runtime_at_us'] ?? DateTime.now().microsecondsSinceEpoch;
            late Map<String, Object?> runtime;
            int? selected;
            if (retainedRuntime != null) {
              runtime = retained?['runtime'] as Map<String, Object?>? ?? {'service_present': 0};
              selected = (runtime['selected_chat_ids'] as List?)?.first as int?;
            } else {
              var service = maybeFindMessagesSvc(chat);
              for (final row in chats) {
                service ??= maybeFindMessagesSvc(row['guid'] as String);
              }
              runtime = targetMessageRuntime(guid, service);
              selected = service?.chat.id;
            }
            final snapshot = await TargetMessageDiagnostic.capture(reader, guid, chat);
            final int? fallback = chats.isEmpty ? null : chats.first['id'] as int;
            final queryId = selected ?? fallback;
            return <String, Object?>{
              ...snapshot,
              'target_slot': output.length,
              'runtime_at_us': runtimeAt,
              'runtime': runtime,
              'thread_copy_ids': chats.map((r) => r['id']).toList(),
              'thread_copy_limit_reached': chats.length == 16 ? 1 : 0,
              'eligibility_chat_id': queryId,
              'eligibility_uses_live_selection': selected == null ? 0 : 1,
              'timeline_eligible': queryId == null
                  ? null
                  : (await MessageRepo(reader).containsTimelineGuid(queryId, guid) ? 1 : 0),
            };
          }),
        );
      } catch (_) {
        // Do not export exception strings: SQL/platform errors may contain data.
        output.add({'target_slot': output.length, 'capture_error': 1});
      }
    }
    return output;
  }
}
