import 'package:bluebubbles/services/ui/message/messages_service.dart';

/// Looks only at existing UI-isolate objects. Never creates state, builds parts,
/// scrolls, requests focus, calls layout/getSize, or reloads a page.
Map<String, Object?> targetMessageRuntime(String guid, MessagesService? service) {
  if (service == null) return {'service_present': 0};
  final state = service.messageStates[guid];
  final parent = service.struct.peekThreadOriginator(guid);
  int? viewIndex;
  try {
    viewIndex = service.messagesRef.indexWhere((m) => m.guid == guid);
  } catch (_) {
    // messagesRef is late and may not have been bound by a view yet.
  }
  return {
    'service_present': 1,
    // SQLite paging uses exactly [chat.id], not all Apple thread-copy ids.
    'selected_chat_ids': [service.chat.id],
    'struct_contains': service.struct.getMessage(guid) == null ? 0 : 1,
    'view_list_available': viewIndex == null ? 0 : 1,
    'view_contains': viewIndex == null ? null : (viewIndex >= 0 ? 1 : 0),
    'view_index': viewIndex,
    'thread_parent_present': parent == null ? 0 : 1,
    'thread_parent_id': parent?.id,
    'thread_parent_is_sent': parent?.isSent == null ? null : (parent!.isSent! ? 1 : 0),
    'thread_parent_error': parent?.error,
    'thread_parent_delivered': parent == null ? null : (parent.isDelivered ? 1 : 0),
    'thread_parent_date_delivered_us': parent?.dateDelivered?.microsecondsSinceEpoch,
    'thread_parent_date_read_us': parent?.dateRead?.microsecondsSinceEpoch,
    'cached_is_sent': state?.message.isSent == null ? null : (state!.message.isSent! ? 1 : 0),
    'cached_error': state?.message.error,
    'state_present': state == null ? 0 : 1,
    'parts_count': state?.parts.length,
    'parts': state?.parts
        .take(16)
        .map(
          (part) => <String, Object?>{
            'index': part.part,
            'text_length': part.text?.length,
            'attachment_count': part.attachments.length,
            'mention_count': part.mentions.length,
            'unsent': part.isUnsent ? 1 : 0,
            'edit_count': part.edits.length,
          },
        )
        .toList(),
    'parts_truncated': state == null ? null : (state.parts.length > 16 ? 1 : 0),
    'cached_text_length': state?.message.text?.length,
    'cached_payload_present': state == null ? null : (state.message.payloadData == null ? 0 : 1),
    'cached_has_apple_payload': state == null ? null : (state.message.hasApplePayloadData ? 1 : 0),
    'cached_width': MessagesService.cachedBubbleSizes[guid]?.width,
    'cached_height': MessagesService.cachedBubbleSizes[guid]?.height,
    // Bubble-size memo is not a mounted RenderBox or current viewport proof.
    'mounted_layout_observed': 0,
    'cursor_sort_at_us': service.olderCursor?.key.sortAtUs,
    'cursor_id': service.olderCursor?.key.id,
  };
}
