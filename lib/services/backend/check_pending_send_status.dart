import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repair_inventory.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/refresh_send_status.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:dio/dio.dart';

class SendStatusCheckCounts {
  const SendStatusCheckCounts({
    this.updated = 0,
    this.alreadyOnDevice = 0,
    this.unchanged = 0,
    this.unavailable = 0,
    this.displayFailures = 0,
    this.cancelled = false,
  });

  final int updated, alreadyOnDevice, unchanged, unavailable, displayFailures;
  final bool cancelled;
  int get checked => updated + alreadyOnDevice + unchanged + unavailable;
}

/// One exact GET at a time; each target is independently revalidated. A run
/// never holds a batch write transaction across network or projection work.
Future<SendStatusCheckCounts> checkPendingSendStatus(
  MessageApi api,
  MessagingStore store,
  int ceiling, {
  required CancelToken cancelToken,
  int pageSize = MessageRepairInventory.pageLimit,
  void Function(String chatGuid, Message message)? applyToDisplay,
  void Function(SendStatusCheckCounts)? onProgress,
}) async {
  final counts = <RefreshSendStatusOutcome, int>{};
  var displayFailures = 0;
  SendStatusCheckCounts snapshot() => SendStatusCheckCounts(
    updated: counts[RefreshSendStatusOutcome.updated] ?? 0,
    alreadyOnDevice: counts[RefreshSendStatusOutcome.alreadyOnDevice] ?? 0,
    unchanged: counts[RefreshSendStatusOutcome.unchanged] ?? 0,
    unavailable: counts[RefreshSendStatusOutcome.unavailable] ?? 0,
    displayFailures: displayFailures,
    cancelled: cancelToken.isCancelled,
  );
  int? afterId = 0;
  while (afterId != null && !cancelToken.isCancelled) {
    final page = await pagePendingRepair(store.db, ceiling: ceiling, afterId: afterId, pageSize: pageSize);
    for (final target in page.items) {
      if (cancelToken.isCancelled) break;
      RefreshSendStatusResult result;
      try {
        result = await refreshSendStatus(
          api,
          target.chatId,
          target.guid,
          source: store,
          expectedId: target.id,
          cancelToken: cancelToken,
        );
      } catch (_) {
        result = const RefreshSendStatusResult(RefreshSendStatusOutcome.unavailable);
      }
      if (cancelToken.isCancelled && result.outcome == RefreshSendStatusOutcome.unavailable) break;
      counts.update(result.outcome, (count) => count + 1, ifAbsent: () => 1);
      if (result.message case final message?) {
        try {
          applyToDisplay?.call(target.chatGuid, message);
        } catch (_) {
          // Persistence already completed; do not report the repair as failed.
          displayFailures++;
        }
      }
      onProgress?.call(snapshot());
    }
    afterId = page.nextAfterId;
  }
  return snapshot();
}
