import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:dio/dio.dart';

enum RefreshSendStatusOutcome { updated, alreadyOnDevice, unchanged, unavailable }

class RefreshSendStatusResult {
  const RefreshSendStatusResult(this.outcome, [this.message]);
  final RefreshSendStatusOutcome outcome;
  final Message? message;
}

const _unavailable = RefreshSendStatusResult(RefreshSendStatusOutcome.unavailable);
const _unchanged = RefreshSendStatusResult(RefreshSendStatusOutcome.unchanged);
final _permanentGuid = RegExp(r'^[A-Za-z0-9_-]+$');

bool _isPermanent(String guid) => !guid.startsWith('temp') && _permanentGuid.hasMatch(guid);

/// The popup only offers this for a real outgoing message with explicit pending evidence.
/// The database checks are authoritative; the popup's snapshot can be stale.
bool canRefreshSendStatus(Message message, int? chatId) =>
    chatId != null &&
    _isPermanent(message.guid ?? '') &&
    message.chat.targetId == chatId &&
    message.dateDeleted == null &&
    message.error == 0 &&
    message.associatedMessageGuid == null &&
    message.isTranscriptVisible &&
    (message.appleChatGuid?.isNotEmpty ?? false) &&
    message.sendStatus == MessageSendStatus.pending;

/// Explicit, exact-GUID refresh. This is not a send, sync, or history recovery path.
Future<RefreshSendStatusResult> refreshSendStatus(
  MessageApi api,
  int chatId,
  String guid, {
  MessagingStore? source,
  int? expectedId,
  CancelToken? cancelToken,
}) async {
  if (!_isPermanent(guid) || cancelToken?.isCancelled == true) return _unavailable;
  final store = source ?? MessagingStore.current;
  final before = await MessageRepo(store.db).sendStatusTarget(guid, chatId);
  if (before == null || (expectedId != null && before.id != expectedId) || cancelToken?.isCancelled == true) {
    return _unavailable;
  }
  if (before.hasSendSuccess) return RefreshSendStatusResult(RefreshSendStatusOutcome.alreadyOnDevice, before);
  if (before.sendStatus != MessageSendStatus.pending) return _unchanged;

  final evidence = await _fetchSendEvidence(api, before, cancelToken);
  if (cancelToken?.isCancelled == true) return _unavailable;
  bool isSameTarget(Message? row) => row != null && row.id == before.id && row.appleChatGuid == before.appleChatGuid;
  RefreshSendStatusResult withoutWrite(Message? current) {
    if (!isSameTarget(current)) return _unavailable;
    if (current!.hasSendSuccess) {
      return RefreshSendStatusResult(RefreshSendStatusOutcome.alreadyOnDevice, current);
    }
    return evidence == null ? _unavailable : _unchanged;
  }

  // Local live updates may have landed during the GET, including when the server
  // returned no usable evidence. Avoid opening a write unless it could advance status.
  final afterFetch = await MessageRepo(store.db).sendStatusTarget(guid, chatId);
  if (!isSameTarget(afterFetch) ||
      evidence == null ||
      !evidence.hasSendSuccess ||
      !evidence.hasNewerSendEvidenceThan(afterFetch!)) {
    return withoutWrite(afterFetch);
  }

  final result = await store.db.writeUnlessRegroupPending((tx) async {
    final repo = MessageRepo(tx);
    final current = await repo.sendStatusTarget(guid, chatId);
    if (cancelToken?.isCancelled == true) return _unavailable;
    if (!isSameTarget(current) || !evidence.hasNewerSendEvidenceThan(current!)) return withoutWrite(current);
    Message.reconcileFields(current, evidence);
    await repo.writeSendStatus(tx, current.id!, evidence);
    final updated = (await store.messageByGuid(guid))!;
    return RefreshSendStatusResult(RefreshSendStatusOutcome.updated, updated);
  });
  return result ?? _unavailable;
}

Future<Message?> _fetchSendEvidence(MessageApi api, Message target, CancelToken? cancelToken) async {
  final guid = target.guid!;
  final Response response;
  try {
    response = await api.fetchOne(guid, withQuery: 'chat', cancelToken: cancelToken);
  } on DioException {
    return null;
  } on Response {
    return null;
  }
  final body = response.data;
  if (response.statusCode != 200 || body is! Map || body['status'] != 200) return null;
  final data = body['data'];
  if (data is! Map || data['guid'] != guid || data['isFromMe'] != true) return null;
  final chats = data['chats'];
  if (chats is! List || !chats.any((chat) => chat is Map && chat['guid'] == target.appleChatGuid)) {
    return null;
  }
  final error = data['error'];
  final legacyError = data['_error'];
  if ((error ?? legacyError) != 0 || (error != null && error != 0) || (legacyError != null && legacyError != 0)) {
    return null;
  }
  final sent = data['isSent'];
  final delivered = data['isDelivered'];
  final dateDelivered = data['dateDelivered'];
  final dateRead = data['dateRead'];
  if ((sent != null && sent is! bool) ||
      (delivered != null && delivered is! bool) ||
      !_validDate(dateDelivered) ||
      !_validDate(dateRead)) {
    return null;
  }
  return Message(
    guid: guid,
    isFromMe: true,
    isSent: sent as bool?,
    isDelievered: delivered as bool?,
    dateDelivered: _receiptDate(dateDelivered as int?),
    dateRead: _receiptDate(dateRead as int?),
  );
}

// The message endpoint uses millisecond epochs, with zero meaning no receipt.
bool _validDate(Object? value) => value == null || (value is int && value >= 0 && value <= 8640000000000000);
DateTime? _receiptDate(int? value) => value == null || value == 0 ? null : DateTime.fromMillisecondsSinceEpoch(value);
