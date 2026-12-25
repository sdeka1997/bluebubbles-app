import 'package:bluebubbles/models/models.dart' show AttachmentUploadProgress;
import 'package:bluebubbles/services/backend/accepted_message.dart';
import 'package:bluebubbles/services/backend/notification_reply.dart';
import 'dart:async';
import 'dart:collection';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/interfaces/send_message_interface.dart';
import 'package:bluebubbles/services/backend/send_target_resolver.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/file_utils.dart';
import 'package:path/path.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';
import 'package:universal_io/io.dart';

// ─── Singleton accessor ───────────────────────────────────────────────────────

const _tag = 'OutgoingMessageHandler';

/// Outgoing-prep retry policy: retry a transient prep failure up to
/// [_maxPrepAttempts] times, backing off [_retryBackoffMs] ms times the attempt.
const _maxPrepAttempts = 3;
const _retryBackoffMs = 250;

// ignore: non_constant_identifier_names
OutgoingMessageHandler get OutgoingMsgHandler => GetIt.I<OutgoingMessageHandler>();

// ─── Internal queue entry ─────────────────────────────────────────────────────

enum ReplySendOutcome { confirmed, rejected, unconfirmed, inProgress, retryable }

class _OutgoingEntry {
  final OutgoingQueueItem item;
  final Completer<ReplySendOutcome>? replyOutcome;

  final NotificationReply? durableReply;

  _OutgoingEntry(this.item, [this.replyOutcome, this.durableReply]);

  void settleReply(ReplySendOutcome outcome) {
    if (replyOutcome case final result? when !result.isCompleted) result.complete(outcome);
  }
}

// ─── Handler ─────────────────────────────────────────────────────────────────

/// Processes all outgoing message events — text, multipart, and attachments.
///
/// ## Responsibilities
///
/// 1. **Serial send queue** — all sends are queued and processed one at a time
///    so messages always arrive in the order the user sent them.
///
/// 2. **Pre-send preparation** — `_buildOutgoingMessages` / `_persistOutgoingMessages`
///    / `prepAttachment` write the temp message/attachment to the DB and the
///    MessagesService *before* the HTTP call is made, so the UI shows the
///    outgoing bubble immediately.
///
/// 3. **GUID replacement** — when the HTTP response arrives with the server's
///    real GUID, replaces the temp record in the DB and notifies [MessagesService]
///    so the bubble transitions from the temp ID to the permanent one.
///
/// 4. **Send-progress coordination** — exposes [completeSendProgressIfExists]
///    so [IncomingMessageHandler] can complete a send-progress tracker early
///    when a socket event for our own message arrives before the HTTP response.
///
/// 5. **Error marking** — failed sends update the message's GUID and error code
///    so the UI can show a retry/error badge.
class _SendProgressTracker {
  final Chat chat;
  final Completer<void> completer;

  _SendProgressTracker(this.chat, this.completer);
}

class OutgoingMessageHandler {
  OutgoingMessageHandler() {
    if (GetIt.I.isRegistered<GlobalIsolate>()) {
      GetIt.I<GlobalIsolate>().addEventListener(
        IsolateEvent.attachmentUploadProgress,
        _handleAttachmentUploadProgressEvent,
      );
    }
  }

  // ── Attachment upload progress ───────────────────────────────────────────

  /// Observable list of (attachmentGuid, uploadProgress) pairs.
  /// Read by [AttachmentsService] to drive progress indicators in the UI.
  final RxList<AttachmentUploadProgress> attachmentProgress = <AttachmentUploadProgress>[].obs;

  /// The active [CancelToken] for the most-recently-started attachment upload.
  /// The UI cancels this when the user presses the cancel button in the
  /// attachment bubble.
  CancelToken? latestCancelToken;

  void _handleAttachmentUploadProgressEvent(dynamic data) {
    if (data is! Map<String, dynamic>) return;

    final chatGuid = data['chatGuid'] as String?;
    final messageGuid = data['messageGuid'] as String?;
    final rawProgress = data['progress'];
    final progress = rawProgress is num ? rawProgress.toDouble().clamp(0.0, 1.0) : null;

    if (chatGuid == null || messageGuid == null || progress == null) {
      Logger.warn('Ignoring malformed attachment upload progress event: $data', tag: _tag);
      return;
    }

    final inFlight = attachmentProgress.firstWhereOrNull((entry) => entry.guid == messageGuid);
    if (inFlight != null) {
      inFlight.progress.value = progress;
    } else {
      attachmentProgress.add(AttachmentUploadProgress(messageGuid, progress.obs));
    }

    if (Get.isRegistered<MessagesService>(tag: chatGuid)) {
      MessagesSvc(chatGuid).notifyAttachmentUploadProgress(messageGuid, messageGuid, progress);
    }
  }

  // ── Send-progress trackers ───────────────────────────────────────────────

  /// tempGuid → (Chat, Completer) for the in-flight send futures.
  ///
  /// Allows [IncomingMessageHandler] to complete a send early when a socket
  /// event echoing our own message arrives before the HTTP response.
  final Map<String, _SendProgressTracker> _sendProgressTrackers = {};

  /// Exact operation count per GUID that is being prepared or persisted but
  /// has not yet transferred to queue ownership.
  final Map<String, int> _activePreparationCounts = {};

  /// Exact operation count per GUID whose HTTP result/finalizer has not
  /// completed yet. This outlives the socket race tracker, which is
  /// intentionally removed as soon as a socket echo unblocks the serial queue.
  final Map<String, int> _activeDispatchCounts = {};
  final Set<_OutgoingEntry> _unsettledReplyEntries = {};
  bool _disposed = false;

  void _trackReplyEntry(_OutgoingEntry entry) {
    final outcome = entry.replyOutcome;
    if (outcome == null) return;
    _unsettledReplyEntries.add(entry);
    unawaited(outcome.future.whenComplete(() => _unsettledReplyEntries.remove(entry)));
  }

  void _markPreparationActive(String tempGuid) {
    _activePreparationCounts.update(tempGuid, (count) => count + 1, ifAbsent: () => 1);
  }

  void _markPreparationInactive(String tempGuid) {
    final count = _activePreparationCounts[tempGuid];
    if (count == null || count <= 1) {
      _activePreparationCounts.remove(tempGuid);
    } else {
      _activePreparationCounts[tempGuid] = count - 1;
    }
  }

  void _releasePreparation(Iterable<Message> messages) {
    for (final message in messages) {
      _markPreparationInactive(message.guid!);
    }
  }

  void _markDispatchActive(String tempGuid) {
    _activeDispatchCounts.update(tempGuid, (count) => count + 1, ifAbsent: () => 1);
  }

  void _markDispatchInactive(String tempGuid) {
    final count = _activeDispatchCounts[tempGuid];
    if (count == null || count <= 1) {
      _activeDispatchCounts.remove(tempGuid);
    } else {
      _activeDispatchCounts[tempGuid] = count - 1;
    }
  }

  bool hasActiveSend(String tempGuid) =>
      _queue.any((entry) => entry.item.message.guid == tempGuid) ||
      (_activePreparationCounts[tempGuid] ?? 0) > 0 ||
      (_activeDispatchCounts[tempGuid] ?? 0) > 0;

  /// Registers a tracker so that [completeSendProgressIfExists] can complete
  /// [completer] and update [chat.sendProgress] if the socket event wins the
  /// HTTP vs. socket race.
  void registerSendProgressTracker(String tempGuid, Chat chat, Completer<void> completer) {
    _sendProgressTrackers[tempGuid] = _SendProgressTracker(chat, completer);
  }

  /// Called by [IncomingMessageHandler] when it receives a socket event for a
  /// message we just sent (i.e. [tempGuid] is in the tracker map).
  ///
  /// Completes the registered completer early and drives the progress
  /// animation to its final state so the UI doesn't wait for the HTTP
  /// response.
  void completeSendProgressIfExists(String tempGuid, Origin origin, {Object? error, StackTrace? stack}) {
    final tracker = _sendProgressTrackers.remove(tempGuid);
    if (tracker == null) return;

    if (origin == Origin.incomingMessageHandler) {
    } else if (origin == Origin.outgoingMessageHandler) {
    } else {
      Logger.warn('Unknown origin $origin for send progress completion of $tempGuid', tag: _tag);
    }

    final chat = tracker.chat;
    final completer = tracker.completer;
    if (chat.sendProgress.value != 0) {
      chat.sendProgress.value = 1;
      Timer(const Duration(milliseconds: 500), () {
        chat.sendProgress.value = 0;
      });
    }
    if (!completer.isCompleted) {
      if (error != null) {
        completer.completeError(error, stack);
      } else {
        completer.complete();
      }
    }
  }

  // ── Serial outgoing queue ────────────────────────────────────────────────

  final Queue<_OutgoingEntry> _queue = Queue();
  bool _isProcessing = false;

  /// Reactive set of chat GUIDs that currently have one or more items waiting
  /// in the queue.  Widgets can wrap reads of this inside [Obx] to show or
  /// hide UI controls (e.g. a "Cancel Outgoing Messages" action) only when
  /// there is actually something pending for a given chat.
  final pendingChatGuids = <String>{}.obs;

  /// Enqueues [item] for sending.  Preparation (DB write / file copy) is
  /// performed synchronously before the item enters the queue, so the
  /// outgoing bubble appears in the UI immediately.  The actual HTTP call
  /// happens when the queue reaches this item.
  ///
  /// Returns a [Future] that completes (or errors) when the item's
  /// [OutgoingQueueItem.completer] resolves — i.e. when the HTTP response arrives
  /// or an error is surfaced.
  Future<void> queue(OutgoingQueueItem item) async {
    // Every item must have a stable temp GUID before prep/retry begins — see
    // [_ensureTempGuid]. Centralized here so individual UI call sites can't
    // forget it (several did, historically — that's what caused this to be
    // centralized rather than left to convention).
    _ensureTempGuid(item);

    // Prep the item (writes temp messages / copies attachment files to disk),
    // retrying a transient failure and surfacing a terminal one as a failed
    // message so it is never silently dropped. See [_prepItemWithRetry].
    final prepared = await _prepItemWithRetry(item);
    if (prepared == null) return;
    try {
      _enqueuePrepared(item.chat, prepared.map((message) => _OutgoingEntry(_copyWithMessage(item, message))));
    } finally {
      _releasePreparation(prepared);
    }
  }

  /// A native reply waits for finalization, not for the queue's move-on race.
  /// If legacy send prep splits the reply, every part must be confirmed.
  Future<ReplySendOutcome> queueNotificationReply(Chat chat, Message message) async {
    final item = OutgoingMessage(chat: chat, message: message, clearNotificationsIfFromMe: false);
    _ensureTempGuid(item);
    final prepared = await _prepItemWithRetry(item);
    if (prepared == null || prepared.isEmpty) return ReplySendOutcome.unconfirmed;
    final entries = [
      for (final saved in prepared) _OutgoingEntry(_copyWithMessage(item, saved), Completer<ReplySendOutcome>()),
    ];
    for (final entry in entries) {
      _trackReplyEntry(entry);
    }
    try {
      _enqueuePrepared(chat, entries);
    } finally {
      _releasePreparation(prepared);
    }
    final outcomes = await Future.wait(entries.map((entry) => entry.replyOutcome!.future));
    if (outcomes.contains(ReplySendOutcome.rejected)) return ReplySendOutcome.rejected;
    if (outcomes.contains(ReplySendOutcome.unconfirmed)) return ReplySendOutcome.unconfirmed;
    return ReplySendOutcome.confirmed;
  }

  Future<({String phase, Chat? chat, Message? message})> prepareDurableReply(
    NotificationReply reply,
    String text,
  ) async {
    String? ownedGuid;
    void own(String guid) {
      if (ownedGuid == guid) return;
      if (ownedGuid != null) _markPreparationInactive(ownedGuid!);
      ownedGuid = guid;
      _markPreparationActive(guid);
    }

    try {
      final prepared = await reply.prepare((chat) {
        final message = Message(
          text: text,
          dateCreated: DateTime.now(),
          hasAttachments: false,
          isFromMe: true,
          handleId: 0,
          appleChatGuid: chat.guid,
        )..generateTempGuid();
        final built = _buildOutgoingMessages(chat, message, null, isRetry: false);
        if (built.length != 1) return null;
        final owned = built.single;
        own(owned.guid!);
        return owned;
      }, onPreparedGuid: own);

      final preparedMessage = prepared.message;
      if (prepared.phase == 'prepared' && preparedMessage != null) {
        own(preparedMessage.guid!);
        return prepared;
      }

      if (ownedGuid != null) _markPreparationInactive(ownedGuid!);
      return prepared;
    } catch (_) {
      if (ownedGuid != null) _markPreparationInactive(ownedGuid!);
      rethrow;
    }
  }

  Future<ReplySendOutcome> queueDurableReply(NotificationReply reply, Chat chat, Message message) async {
    final result = Completer<ReplySendOutcome>();
    final entry = _OutgoingEntry(
      OutgoingMessage(chat: chat, message: message, clearNotificationsIfFromMe: false),
      result,
      reply,
    );
    _trackReplyEntry(entry);
    try {
      if (_disposed) {
        entry.settleReply(ReplySendOutcome.unconfirmed);
      }
      if (!_disposed && !result.isCompleted) {
        _enqueuePrepared(chat, [entry]);
      } else {
        entry.settleReply(ReplySendOutcome.unconfirmed);
      }
    } finally {
      _markPreparationInactive(message.guid!);
    }
    return result.future;
  }

  void _enqueuePrepared(Chat chat, Iterable<_OutgoingEntry> entries) {
    if (_disposed) {
      final error = StateError('OutgoingMessageHandler disposed before item was queued');
      for (final entry in entries) {
        final completer = entry.item.completer;
        if (completer != null && !completer.isCompleted) completer.completeError(error);
        entry.settleReply(ReplySendOutcome.unconfirmed);
      }
      return;
    }
    // Every dispatch carries the saved row, including uploads.
    _queue.addAll(entries);
    pendingChatGuids.add(chat.guid);
    unawaited(_processNext());
  }

  /// Ensures [item.message] has a stable temp GUID before prep/retry begins.
  ///
  /// A no-op if the caller (or a retry-flow like `retryFailedMessage`, which
  /// reuses the original failed message's GUID) already set one. Centralizing
  /// this here — rather than trusting every UI call site to call
  /// `generateTempGuid()` itself — is deliberate: several call sites forgot to,
  /// which crashed [_prepItemWithRetry]'s old null-check assertion.
  void _ensureTempGuid(OutgoingQueueItem item) {
    if (item.message.guid == null) item.message.generateTempGuid();
    if (item is OutgoingAttachment) item.attachment.guid = item.message.guid;
  }

  /// Prep [item] with a bounded retry on transient failure.
  ///
  /// The prep phase writes the temp record via the GlobalIsolate, which can
  /// throw if the isolate is mid-restart. If that escaped [queue] (usually a
  /// fire-and-forget call) the message would be *silently dropped* — never
  /// queued, sent, nor marked failed. So retry a transient failure, then surface
  /// a terminal one as a failed message that is visible + retryable.
  ///
  /// The message object(s) this item resolves to are built exactly ONCE (via
  /// [_buildOutgoingMessages]) before any retry attempt, so every attempt
  /// retries persistence of the *same* GUID(s) — this is what makes the
  /// "already saved?" dedup check below sound (previously, `prepMessage`
  /// regenerated the GUID on every attempt, which desynced it from the GUID
  /// this loop was checking, so retries could silently duplicate a message).
  ///
  /// Returns the saved messages on success, or null after a terminal prep failure.
  Future<List<Message>?> _prepItemWithRetry(OutgoingQueueItem item) async {
    final isAttachment = item is OutgoingAttachment;

    List<Message>? built;
    if (!isAttachment) {
      built = _buildOutgoingMessages(item.chat, item.message, item.reaction, isRetry: item.isRetry);
      if (built.isEmpty) return const <Message>[];
    }

    final preparationMessages = isAttachment ? <Message>[item.message] : built!;
    for (final message in preparationMessages) {
      _markPreparationActive(message.guid!);
    }
    var transferredToQueue = false;

    try {
      Object? lastError;
      StackTrace? lastStack;
      int attempts = 0;
      for (int attempt = 1; attempt <= _maxPrepAttempts; attempt++) {
        attempts = attempt;
        try {
          final List<Message> saved;
          if (isAttachment) {
            saved = [await prepAttachment(item.chat, item.message, item.attachment)];
          } else {
            saved = await _persistOutgoingMessages(
              item.chat,
              preparationMessages,
              item.reaction,
              clearNotificationsIfFromMe: item.clearNotificationsIfFromMe,
            );
          }
          transferredToQueue = true;
          return saved;
        } catch (ex, st) {
          lastError = ex;
          lastStack = st;
          // Only retry while at least one unit of work (the single message, the
          // attachment, or one of the up-to-2 split messages) is still unsaved.
          final bool stillUnsaved;
          if (isAttachment) {
            stillUnsaved = await MessagingStore.current.messageByGuid(item.message.guid!) == null;
          } else {
            var missing = false;
            for (final message in preparationMessages) {
              if (await MessagingStore.current.messageByGuid(message.guid!) == null) {
                missing = true;
                break;
              }
            }
            stillUnsaved = missing;
          }
          if (!stillUnsaved || attempt >= _maxPrepAttempts) break;
          Logger.warn('Outgoing prep attempt $attempt failed; retrying', error: ex, trace: st, tag: _tag);
          await Future.delayed(Duration(milliseconds: _retryBackoffMs * attempt));
        }
      }

      // Retries exhausted (or nothing left unsaved to retry): surface the
      // failure(s) as failed messages so they're visible + retryable rather than
      // silently dropped. For a split send, both halves are failed together —
      // it's one logical send, so a half-sent result would be confusing and
      // would strand the successful half in "sending" state forever (queue()
      // only enqueues what this function returns).
      for (final message in preparationMessages) {
        await _finalizeOutgoingFailure(
          item.chat,
          message,
          message.guid!,
          logMessage: 'Failed to prepare outgoing message after $attempts attempt(s)',
          error: lastError,
          stack: lastStack,
        );
      }
      item.completer?.completeError(lastError ?? StateError('Outgoing prep failed'));
      return null;
    } finally {
      if (!transferredToQueue) _releasePreparation(preparationMessages);
    }
  }

  OutgoingQueueItem _copyWithMessage(OutgoingQueueItem item, Message message) {
    if (item is OutgoingReaction) {
      return OutgoingReaction(
        chat: item.chat,
        message: message,
        selectedMessage: item.selectedMessage,
        reaction: item.reaction,
        isRetry: item.isRetry,
        clearNotificationsIfFromMe: item.clearNotificationsIfFromMe,
        completer: item.completer,
      );
    }
    if (item is OutgoingMultipartMessage) {
      return OutgoingMultipartMessage(
        chat: item.chat,
        message: message,
        isRetry: item.isRetry,
        clearNotificationsIfFromMe: item.clearNotificationsIfFromMe,
        completer: item.completer,
      );
    }
    if (item is OutgoingMessage) {
      return OutgoingMessage(
        chat: item.chat,
        message: message,
        isRetry: item.isRetry,
        clearNotificationsIfFromMe: item.clearNotificationsIfFromMe,
        completer: item.completer,
      );
    }
    if (item is OutgoingAttachment) {
      return OutgoingAttachment(
        chat: item.chat,
        message: message,
        attachment: item.attachment,
        isAudioMessage: item.isAudioMessage,
        isRetry: item.isRetry,
        completer: item.completer,
      );
    }
    throw StateError('Unsupported outgoing item type: ${item.runtimeType}');
  }

  Future<void> _processNext() async {
    if (_isProcessing) return;
    _isProcessing = true;

    while (_queue.isNotEmpty) {
      final entry = _queue.removeFirst();
      final item = entry.item;

      try {
        await _handleSend(() => _dispatchItem(entry), item.chat).catchError((err) async {
          if (entry.durableReply == null && !isUnansweredSend(err) && SettingsSvc.settings.cancelQueuedMessages.value) {
            // Cancel all subsequent messages for the same chat.
            final toCancel = _queue.where((e) => e.item.chat.guid == item.chat.guid).toList();
            for (final pending in toCancel) {
              await _cancelEntry(pending, MessageError.BAD_REQUEST.code, 'Canceled due to previous failure');
            }
          }
        });
        item.completer?.complete();
      } catch (ex, st) {
        entry.settleReply(ReplySendOutcome.unconfirmed);
        Logger.error('Failed to handle outgoing queue item', error: ex, trace: st, tag: _tag);
        item.completer?.completeError(ex);
      }

      // Recompute the reactive pending set after each item is fully processed.
      pendingChatGuids.assignAll(_queue.map((e) => e.item.chat.guid).toSet());
    }

    _isProcessing = false;
  }

  /// Queues [item] without [queue]'s DB prep, for tests of the queue itself.
  @visibleForTesting
  void debugEnqueuePrepared(OutgoingQueueItem item) {
    _queue.add(_OutgoingEntry(item));
    pendingChatGuids.add(item.chat.guid);
    unawaited(_processNext());
  }

  /// Returns `true` if the message with [tempGuid] is currently waiting in the
  /// queue and has not yet been handed off to the HTTP dispatch layer.
  bool hasPendingMessage(String tempGuid) => _queue.any((e) => e.item.message.guid == tempGuid);

  /// Removes [entries] from the queue, marks each message with
  /// [ClientMessageError.userCanceled], finalizes them via
  /// [_finalizeOutgoingFailure], and recomputes [pendingChatGuids].
  ///
  /// Callers must snapshot the relevant entries *before* passing them in,
  /// since the iterable is evaluated lazily against the live queue.
  Future<void> _cancelEntries(Iterable<_OutgoingEntry> entries) async {
    final toCancel = entries.toList();
    for (final pending in toCancel) {
      await _cancelEntry(pending, ClientMessageError.userCanceled.code, 'Canceled by user');
    }
    if (toCancel.isNotEmpty) {
      pendingChatGuids.assignAll(_queue.map((e) => e.item.chat.guid).toSet());
    }
  }

  Future<void> _cancelEntry(_OutgoingEntry entry, int error, String reason) async {
    if (!_queue.remove(entry)) return;
    final item = entry.item;
    final message = item.message;
    message.error = error;
    message.errorMessage = reason;
    try {
      await _finalizeOutgoingFailure(item.chat, message, message.guid!);
    } finally {
      entry.settleReply(ReplySendOutcome.unconfirmed);
    }
  }

  /// Cancels the single queued message identified by [tempGuid].
  ///
  /// If the message has already been dequeued for dispatch this is a no-op.
  Future<void> cancelMessage(String tempGuid) => _cancelEntries(_queue.where((e) => e.item.message.guid == tempGuid));

  /// Cancels all pending (not-yet-dispatched) outgoing messages for [chatGuid].
  ///
  /// The currently-dispatching item (if any) is left to complete on its own —
  /// only items still waiting in the queue are affected.
  Future<void> cancelPendingForChat(String chatGuid) =>
      _cancelEntries(_queue.where((e) => e.item.chat.guid == chatGuid));

  /// Wraps a send [process] with the send-progress animation:
  ///
  /// * A 5-second timer sets [chat.sendProgress] to 0.9 to signal a long
  ///   send.
  /// * When [process] completes (success or error), the timer is cancelled
  ///   and progress is driven to 1 → 0 (unless an early socket event already
  ///   did so via [completeSendProgressIfExists]).
  Future<T> _handleSend<T>(Future<T> Function() process, Chat chat) {
    final timer = Timer(const Duration(seconds: 5), () {
      chat.sendProgress.value = .9;
    });
    final t = process();
    void _finalize(dynamic _) {
      timer.cancel();
      if (chat.sendProgress.value != 0 && chat.sendProgress.value != 1) {
        chat.sendProgress.value = 1;
        Timer(const Duration(milliseconds: 500), () {
          chat.sendProgress.value = 0;
        });
      }
    }

    t.then(_finalize, onError: _finalize);
    return t;
  }

  /// Fires [httpCall] and races the response against the socket echo for
  /// [tempGuid], and against the usual request timeout (`apiTimeout`), since
  /// send routes wait minutes for iMessage.  Whichever comes first unblocks
  /// the queue; the HTTP work (GUID replacement, error marking, etc.) still
  /// runs to completion afterwards in the background.
  ///
  /// When the timeout wins, the queue has moved on, so a later failure of
  /// this send marks only this message failed: it no longer cancels the
  /// chat's queued messages (`cancelQueuedMessages`), which may already have
  /// been sent.
  ///
  /// [onSuccess] receives the decoded server response body (the full response
  /// map, i.e. `response.data`). Callers extract a [Message] via
  /// `Message.fromMap(data['data'])`.
  /// [onError] receives the original error and stack-trace so the caller can
  /// mark the message as failed and persist the error state.
  /// Both callbacks are wrapped in a try/catch so an internal failure (e.g.,
  /// a transient DB write error) never leaves the queue permanently blocked.
  Future<void> _sendWithRace({
    required String tempGuid,
    required Chat chat,
    required Future<Map<String, dynamic>> Function() httpCall,
    required Future<void> Function(Map<String, dynamic> data) onSuccess,
    required Future<void> Function(Object error, StackTrace stack) onError,
    void Function()? onFinalizationError,
  }) {
    final race = Completer<void>();
    registerSendProgressTracker(tempGuid, chat, race);
    _markDispatchActive(tempGuid);

    // The server holds a send's response until iMessage has acted, which can take minutes. The queue is shared by
    // every chat, so it doesn't wait that long behind one message: after the usual request timeout (what it waited
    // before send routes got a longer one) the next send goes, and this one's result still lands when it comes.
    final moveOn = Timer(Duration(milliseconds: SettingsSvc.settings.apiTimeout.value), () {
      if (race.isCompleted) return;
      Logger.info('Send $tempGuid is still waiting on the server; sending what is queued after it', tag: _tag);
      race.complete();
    });

    Future<Map<String, dynamic>>.sync(httpCall).then(
      (data) async {
        moveOn.cancel();
        completeSendProgressIfExists(tempGuid, Origin.outgoingMessageHandler);
        try {
          await onSuccess(data);
        } catch (ex, st) {
          onFinalizationError?.call();
          Logger.warn('Send success handler threw for $tempGuid', error: ex, trace: st, tag: _tag);
        } finally {
          _markDispatchInactive(tempGuid);
        }
        if (!race.isCompleted) race.complete();
      },
      onError: (Object error, StackTrace stack) async {
        moveOn.cancel();
        completeSendProgressIfExists(tempGuid, Origin.outgoingMessageHandler, error: error, stack: stack);
        try {
          await onError(error, stack);
        } catch (ex, st) {
          onFinalizationError?.call();
          Logger.warn('Send error handler threw for $tempGuid', error: ex, trace: st, tag: _tag);
        } finally {
          _markDispatchInactive(tempGuid);
        }
        if (!race.isCompleted) race.completeError(error, stack);
      },
    );

    return race.future;
  }

  /// [_sendWithRace], for tests that stand in for a send method.
  @visibleForTesting
  Future<void> debugSendWithRace({
    required String tempGuid,
    required Chat chat,
    required Future<Map<String, dynamic>> Function() httpCall,
    required Future<void> Function(Map<String, dynamic> data) onSuccess,
    required Future<void> Function(Object error, StackTrace stack) onError,
  }) => _sendWithRace(tempGuid: tempGuid, chat: chat, httpCall: httpCall, onSuccess: onSuccess, onError: onError);

  Future<void> _dispatchItem(_OutgoingEntry entry) {
    final item = entry.item;
    switch (item.type) {
      case QueueType.sendMessage:
        final typed = item as OutgoingMessage;
        return entry.replyOutcome == null
            ? sendMessage(typed.chat, typed.message, null, null)
            : _sendMessage(
                typed.chat,
                typed.message,
                null,
                null,
                replyOutcome: entry.settleReply,
                durableReply: entry.durableReply,
              );
      case QueueType.sendReaction:
        final typed = item as OutgoingReaction;
        return sendMessage(typed.chat, typed.message, typed.selectedMessage, typed.reaction);
      case QueueType.sendMultipart:
        final typed = item as OutgoingMultipartMessage;
        return sendMultipart(typed.chat, typed.message, null, null);
      case QueueType.sendAttachment:
        final typed = item as OutgoingAttachment;
        return sendAttachment(typed.chat, typed.message, typed.isAudioMessage, typed.attachment);
    }
  }

  // ── Preparation ──────────────────────────────────────────────────────────

  /// Determines the [Message] object(s) that a text/multipart/reaction send
  /// resolves to, assigning a temp GUID to any newly-constructed message.
  ///
  /// On macOS < Big Sur, long messages containing a URL are split into two
  /// separate messages to prevent server-side matching glitches — this is the
  /// only case that produces more than one message.
  ///
  /// Pure and synchronous: no DB or file I/O happens here, so it can't itself
  /// throw a transient error that needs retrying. Must be called exactly ONCE
  /// per [queue] invocation, never inside a retry loop — it mutates `m.text`
  /// in place on the split path and hands out a fresh GUID for the secondary
  /// message, so re-running it would desync message identity from whatever a
  /// prior attempt already persisted (see [_persistOutgoingMessages]).
  List<Message> _buildOutgoingMessages(Chat c, Message m, String? r, {required bool isRetry}) {
    // If it's a retry, the message should already be in the correct format
    // and already carries the GUID of the DB row the caller re-persists.
    if (isRetry) return [m];
    if ((m.text?.isEmpty ?? true) && (m.subject?.isEmpty ?? true) && r == null) return [];

    if (!SettingsSvc.serverDetails.isMinBigSur && r == null) {
      // Split URL messages on OS X to prevent message matching glitches.
      String mainText = m.text!;
      String? secondaryText;
      final match = parseLinks(m.text!.replaceAll('\n', ' ')).firstOrNull;
      if (match != null) {
        if (match.start == 0) {
          mainText = m.text!.substring(0, match.end).trimRight();
          secondaryText = m.text!.substring(match.end).trimLeft();
        } else if (match.end == m.text!.length) {
          mainText = m.text!.substring(0, match.start).trimRight();
          secondaryText = m.text!.substring(match.start).trimLeft();
        }
      }

      // m already has a stable GUID, assigned by _ensureTempGuid before prep began.
      final messages = <Message>[m..text = mainText];
      if (!isNullOrEmpty(secondaryText)) {
        final secondary = Message(
          text: secondaryText,
          threadOriginatorGuid: m.threadOriginatorGuid,
          threadOriginatorPart: '${m.threadOriginatorPart ?? 0}:0:0',
          expressiveSendStyleId: m.expressiveSendStyleId,
          dateCreated: DateTime.now(),
          hasAttachments: false,
          isFromMe: true,
          handleId: 0,
        );
        secondary.generateTempGuid();
        messages.add(secondary);
      }
      return messages;
    }

    // m already has a stable GUID, assigned by _ensureTempGuid before prep began.
    return [m];
  }

  /// Persists [messages] (already built by [_buildOutgoingMessages], GUIDs
  /// stable) to the DB and wires them into [MessagesService]/[ChatState].
  ///
  /// Safe to call repeatedly across retry attempts against the same
  /// [messages] list: each message's DB write is skipped if a row with its
  /// GUID already exists (a prior attempt saved it), but the UI-wiring calls
  /// are always (re-)run — they're idempotent (`addNewMessage` no-ops if the
  /// struct already has the GUID; `addAssociatedMessageInternal` updates an
  /// existing entry in place rather than duplicating it).
  Future<List<Message>> _persistOutgoingMessages(
    Chat c,
    List<Message> messages,
    String? r, {
    required bool clearNotificationsIfFromMe,
  }) async {
    final List<Message> saved = [];
    for (final message in messages) {
      final existing = await MessagingStore.current.messageByGuid(message.guid!);
      final Message hydrated =
          existing ?? (await c.addMessage(message, clearNotificationsIfFromMe: clearNotificationsIfFromMe)).message;
      saved.add(hydrated);

      final msgSvcRegistered = Get.isRegistered<MessagesService>(tag: c.guid);
      if (r != null && message.associatedMessageGuid != null && msgSvcRegistered) {
        // Add temp reaction to UI immediately during prep so it appears without
        // waiting for the serial queue (fixes back-to-back text+reaction send delay).
        final parentState = MessagesSvc(c.guid).getMessageStateIfExists(message.associatedMessageGuid!);
        parentState?.addAssociatedMessageInternal(hydrated);
      } else if (message.associatedMessageGuid == null && msgSvcRegistered) {
        await MessagesSvc(c.guid).addNewMessage(hydrated);
      }
    }
    // Update ChatState immediately so the tile reflects the outgoing message(s)
    // before the queue dispatches the HTTP call.
    if (saved.isNotEmpty) {
      ChatsSvc.updateChatLatestMessage(c.guid, saved.last);
    }
    return saved;
  }

  /// Copies the attachment file to the local storage directory and saves the
  /// message to the DB.
  ///
  /// Attachment metadata carries the original source path so the file can be
  /// copied without loading it into memory (except GIFs, which need
  /// optimisation).
  Future<Message> prepAttachment(Chat c, Message m, Attachment? attachment) async {
    if (attachment == null) {
      throw StateError('Missing attachment for sendAttachment prep on message ${m.guid}');
    }

    final progress = AttachmentUploadProgress(attachment.guid!, 0.0.obs);
    attachmentProgress.add(progress);

    if (!kIsWeb) {
      final sourcePath = attachment.metadata?['source_path'] as String?;
      if (sourcePath == null && attachment.bytes == null) {
        throw Exception('Attachment has no source_path in metadata or bytes');
      }

      final destinationPath = attachment.path;
      final destinationFile = await File(destinationPath).create(recursive: true);

      if (sourcePath != null) {
        if (attachment.mimeType == 'image/gif') {
          final bytes = await File(sourcePath).readAsBytes();
          final optimizedBytes = await fixSpeedyGifs(bytes);
          await destinationFile.writeAsBytes(optimizedBytes);
        } else {
          await File(sourcePath).copy(destinationPath);
        }
        // For interactive messages (any balloonBundleId), also stage the media
        // at interactiveMediaPath so EmbeddedMedia can display it on first
        // render without waiting for a server download.
        if (m.balloonBundleId != null) {
          final mediaPath = m.interactiveMediaPath;
          if (mediaPath != null) {
            await File(mediaPath).create(recursive: true);
            await File(destinationPath).copy(mediaPath);
          }
        }
      } else {
        Uint8List bytesToWrite = attachment.bytes!;
        if (attachment.mimeType == 'image/gif') {
          bytesToWrite = await fixSpeedyGifs(bytesToWrite);
        }
        await destinationFile.writeAsBytes(bytesToWrite);

        // For interactive messages (any balloonBundleId), also stage the media
        // at interactiveMediaPath so EmbeddedMedia can display it on first
        // render without waiting for a server download.
        if (m.balloonBundleId != null) {
          final mediaPath = m.interactiveMediaPath;
          if (mediaPath != null) {
            await File(mediaPath).create(recursive: true);
            await File(mediaPath).writeAsBytes(bytesToWrite);
          }
        }

        attachment.bytes = null;
      }

      if (attachment.mimeStart == 'image') {
        try {
          await AttachmentsSvc.loadImageProperties(attachment, actualPath: destinationPath);
        } catch (ex) {
          Logger.warn('Failed to load image properties for outgoing attachment', error: ex, tag: _tag);
        }
      }

      attachment.isDownloaded = true;
    }

    // ChatInterface.addMessageToChat returns a DB-hydrated Message loaded from
    // the main isolate's MessagingStore after its write commits. This object
    // has its id set and its attachments linked to the main store, so
    // _handleNewMessage can reload attachments without racing the cross-isolate write.
    final savedMessage = (await c.addMessage(m, attachments: [attachment])).message;

    // The DB write goes through the GlobalIsolate, so the main-isolate OB watch
    // subscription won't fire for it.  Explicitly push the message into the view
    // using the Store-hydrated object so _handleNewMessage can load dbAttachments.
    if (Get.isRegistered<MessagesService>(tag: c.guid)) {
      await MessagesSvc(c.guid).addNewMessage(savedMessage);
      // Register upload-in-progress state.  Must come after addNewMessage so the
      // MessageState already exists.
      MessagesSvc(c.guid).notifyAttachmentUploadStarted(savedMessage, attachment);
    }
    // Update ChatState immediately so the tile reflects the outgoing attachment
    // before the queue dispatches the HTTP call.
    ChatsSvc.updateChatLatestMessage(c.guid, savedMessage);
    return savedMessage;
  }

  // ── Send methods ─────────────────────────────────────────────────────────

  /// Returns `'private-api'` if [m] must be sent via the Private API,
  /// `'apple-script'` otherwise.
  ///
  /// Private API is required when:
  /// - the user has it globally enabled AND the per-type setting is on, OR
  /// - the message uses a feature only pAPI supports (subject, thread
  ///   originator, or expressive effect).
  String _resolveMethod(Message m, {bool forAttachment = false, Chat? chat}) {
    final papiEnabled = SettingsSvc.settings.enablePrivateAPI.value;
    final provisionalGroupAttachment =
        forAttachment && chat != null && chat.guid.startsWith('new-group;-;');
    if (provisionalGroupAttachment && !papiEnabled) {
      throw StateError('Private API is required to send the first attachment to a new group');
    }
    final papiSend = forAttachment
        ? SettingsSvc.settings.privateAPIAttachmentSend.value
        : SettingsSvc.settings.privateAPISend.value;
    if (provisionalGroupAttachment ||
        (papiEnabled && papiSend) ||
        (m.subject?.isNotEmpty ?? false) ||
        m.threadOriginatorGuid != null ||
        m.expressiveSendStyleId != null) {
      return 'private-api';
    }
    return 'apple-script';
  }

  @visibleForTesting
  String debugResolveMethod(Message message, {bool forAttachment = false, Chat? chat}) =>
      _resolveMethod(message, forAttachment: forAttachment, chat: chat);

  /// Sends a text message (or a reaction/tapback) to [c].
  Future<void> sendMessage(Chat c, Message m, Message? selected, String? r) => _sendMessage(c, m, selected, r);

  Future<void> _sendMessage(
    Chat c,
    Message m,
    Message? selected,
    String? r, {
    void Function(ReplySendOutcome)? replyOutcome,
    NotificationReply? durableReply,
  }) {
    ChatsSvc.updateChat(c);

    // Only update latest message if the failed message is the current latest message.
    // Prep message should have already updated the latest message.
    if (ChatsSvc.getChatState(c.guid)?.latestMessage.value?.guid == m.guid) {
      ChatsSvc.updateChatLatestMessage(c.guid, m);
    }

    final tempGuid = m.guid!;

    return _sendWithRace(
      tempGuid: tempGuid,
      chat: c,
      httpCall: () async {
        // A Tapback with no selected GUID is still anchored, not a fresh send.
        final anchorGuid = r == null ? m.threadOriginatorGuid : (selected?.guid ?? '');
        // A notification reply has already pinned its destination. The claim
        // still checks this exact chat against the durable envelope.
        final t = durableReply != null && anchorGuid == null
            ? c
            : await SendTargetResolver.resolve(c, anchorGuid: anchorGuid);
        return r == null
            ? SendMessageInterface.sendTextMessage(
                chatGuid: t.guid,
                tempGuid: tempGuid,
                message: m.text!,
                method: _resolveMethod(m),
                selectedMessageGuid: m.threadOriginatorGuid,
                effectId: m.expressiveSendStyleId,
                subject: m.subject,
                partIndex: int.tryParse(m.threadOriginatorPart?.split(':').firstOrNull ?? ''),
                // Messages builds the link card before sending, as for links typed on the Mac.
                ddScan: m.text!.hasUrl,
                chatLookup: SendMessageInterface.chatLookup(t),
                durableReply: durableReply,
              )
            : SendMessageInterface.sendTapback(
                chatGuid: t.guid,
                selectedMessageText: selected!.text ?? '',
                selectedMessageGuid: selected.guid!,
                reaction: r,
                partIndex: m.associatedMessagePart,
                chatLookup: SendMessageInterface.chatLookup(t),
              );
      },
      onFinalizationError: () => replyOutcome?.call(ReplySendOutcome.unconfirmed),
      onSuccess: (data) async {
        if (durableReply != null) {
          if (data['data'] == null && data['notificationReplyDisposition'] != null) {
            replyOutcome?.call(await _projectDurableReplyDisposition(c, tempGuid, data));
            return;
          }
          final Message accepted;
          try {
            accepted = await durableReply.accept(c, tempGuid, Message.fromMap(data['data']));
          } catch (error) {
            final settlement = await durableReply.settleFailure(error);
            replyOutcome?.call(await _projectDurableReplyDisposition(c, tempGuid, settlement));
            return;
          }
          replyOutcome?.call(ReplySendOutcome.confirmed);
          _projectAcceptedMessage(c, tempGuid, accepted);
          return;
        }
        final accepted = await _finalizeOutgoingSuccess(
          c,
          tempGuid,
          data,
          // Reactions live in the parent's associatedMessages list, not as
          // top-level MessagesService entries.  Once the GUID is confirmed,
          // explicitly update the parent so the badge reflects the real reaction.
          onExtra: r != null
              ? (confirmed) async {
                  if (confirmed.associatedMessageGuid != null) {
                    final parentState = maybeFindMessagesSvc(
                      c.guid,
                    )?.getMessageStateIfExists(confirmed.associatedMessageGuid!);
                    if (parentState != null) {
                      parentState.updateAssociatedMessageInternal(confirmed, tempGuid: tempGuid);
                    } else {
                      Logger.warn(
                        'Parent MessageState not found for ${confirmed.associatedMessageGuid} when updating reaction',
                        tag: _tag,
                      );
                    }
                  }
                }
              : null,
        );
        replyOutcome?.call(_replyOutcome(accepted));
      },
      onError: (error, stack) async {
        if (durableReply != null) {
          replyOutcome?.call(ReplySendOutcome.unconfirmed);
          return;
        }
        final accepted = await _finalizeOutgoingFailure(
          c,
          m,
          tempGuid,
          logMessage: r == null ? 'Failed to send message' : 'Failed to send reaction',
          error: error,
          stack: stack,
          // Reactions live in the parent's associatedMessages list, not as
          // top-level MessagesService entries, so the standard updateMessage call
          // inside _finalizeOutgoingFailure is a no-op for them.  Explicitly
          // update the parent so the error badge propagates to the UI.
          onExtra: r != null && m.associatedMessageGuid != null
              ? (errorMsg) async {
                  maybeFindMessagesSvc(c.guid)
                      ?.getMessageStateIfExists(m.associatedMessageGuid!)
                      ?.updateAssociatedMessageInternal(errorMsg, tempGuid: tempGuid);
                }
              : null,
        );
        replyOutcome?.call(_replyOutcome(accepted));
      },
    );
  }

  Future<ReplySendOutcome> _projectDurableReplyDisposition(
    Chat chat,
    String tempGuid,
    Map<String, dynamic> data,
  ) async {
    if (data['settledGuid'] case final String guid) {
      final row = await MessagingStore.current.messageByGuid(guid);
      if (row != null &&
          row.id == data['settledId'] &&
          row.isFromMe == true &&
          row.appleChatGuid == chat.guid &&
          row.dateDeleted == null &&
          row.chat.target != null &&
          row.chat.target!.dateDeleted == null) {
        final destination = row.chat.target!;
        final failed = data['settledFailure'] == true && row.error != 0 && !row.isSendUnconfirmed;
        _projectFailedSend(chat, destination, tempGuid, row, failed: failed);
        if (failed) await _notifyFailedSend(destination);
      }
    }
    return switch (data['notificationReplyDisposition']) {
      'accepted' => ReplySendOutcome.confirmed,
      'inProgress' => ReplySendOutcome.inProgress,
      'retryable' => ReplySendOutcome.retryable,
      _ => ReplySendOutcome.unconfirmed,
    };
  }

  ReplySendOutcome _replyOutcome(Message accepted) {
    if (accepted.isSendUnconfirmed) return ReplySendOutcome.unconfirmed;
    if (accepted.error != 0) return ReplySendOutcome.rejected;
    // A validated HTTP acknowledgement, or existing evidence selected by the
    // failure finalizer, has an accepted permanent identity. It is not a receipt.
    return accepted.guid?.startsWith('temp-') == false ? ReplySendOutcome.confirmed : ReplySendOutcome.unconfirmed;
  }

  /// Sends a multipart (mention / mixed-content) message.
  Future<void> sendMultipart(Chat c, Message m, Message? selected, String? r) {
    ChatsSvc.updateChat(c);

    // Only update latest message if the failed message is the current latest message.
    // Prep message should have already updated the latest message.
    if (ChatsSvc.getChatState(c.guid)?.latestMessage.value?.guid == m.guid) {
      ChatsSvc.updateChatLatestMessage(c.guid, m);
    }

    final tempGuid = m.guid!;
    final parts = m.attributedBody.first.runs
        .map(
          (e) => {
            'text': m.attributedBody.first.string.substring(e.range.first, e.range.first + e.range.last),
            'mention': e.attributes!.mention,
            'partIndex': e.attributes!.messagePart,
          },
        )
        .toList();

    return _sendWithRace(
      tempGuid: tempGuid,
      chat: c,
      httpCall: () async {
        final t = await SendTargetResolver.resolve(c, anchorGuid: m.threadOriginatorGuid);
        return SendMessageInterface.sendMultipartMessage(
          chatGuid: t.guid,
          tempGuid: tempGuid,
          parts: parts,
          subject: m.subject,
          selectedMessageGuid: m.threadOriginatorGuid,
          effectId: m.expressiveSendStyleId,
          partIndex: int.tryParse(m.threadOriginatorPart?.split(':').firstOrNull ?? ''),
          ddScan: parts.any((e) => e['text'].toString().hasUrl),
          chatLookup: SendMessageInterface.chatLookup(t),
        );
      },
      onSuccess: (data) async {
        await _finalizeOutgoingSuccess(c, tempGuid, data);
      },
      onError: (error, stack) => _finalizeOutgoingFailure(
        c,
        m,
        tempGuid,
        logMessage: 'Failed to send multipart message',
        error: error,
        stack: stack,
      ),
    );
  }

  /// Sends an attachment message.
  Future<void> sendAttachment(Chat c, Message m, bool isAudioMessage, Attachment? attachment) async {
    if (attachment == null) {
      throw StateError('Missing attachment for sendAttachment on message ${m.guid}');
    }

    // Save both GUIDs before any mutation — attachment.guid == m.guid by design
    // (set in send_animation.dart: attachment.guid = message.guid).
    final tempGuid = m.guid!;
    // The temp message was already saved to DB in prepAttachment; update ChatState
    // subtitle immediately so the tile reflects the outgoing attachment.

    // Only update latest message if the attachment message is the current latest message.
    // Prep attachment should have already updated the latest message.
    if (ChatsSvc.getChatState(c.guid)?.latestMessage.value?.guid == m.guid) {
      ChatsSvc.updateChatLatestMessage(c.guid, m);
    }

    // On web the isolate path is not supported (web is deprecated).
    if (kIsWeb) return;

    // Fail fast if the file was not staged correctly during prepAttachment.
    if (!File(attachment.path).existsSync()) {
      Logger.error('Attachment file not found at ${attachment.path}', tag: _tag);
      return;
    }

    return _sendWithRace(
      tempGuid: tempGuid,
      chat: c,
      httpCall: () async {
        final t = await SendTargetResolver.resolve(c, anchorGuid: m.threadOriginatorGuid);
        return SendMessageInterface.sendAttachmentMessage(
          chatGuid: t.guid,
          tempGuid: attachment.guid!,
          filePath: attachment.path,
          fileName: attachment.transferName!,
          fileSize: attachment.totalBytes ?? 0,
          method: _resolveMethod(m, forAttachment: true, chat: t),
          selectedMessageGuid: m.threadOriginatorGuid,
          effectId: m.expressiveSendStyleId,
          partIndex: int.tryParse(m.threadOriginatorPart?.split(':').firstOrNull ?? ''),
          isAudioMessage: isAudioMessage,
          chatLookup: SendMessageInterface.chatLookup(t),
        );
      },
      onSuccess: (data) => _finalizeAttachmentSuccess(c, tempGuid, data),
      onError: (error, stack) => _finalizeAttachmentFailure(c, m, tempGuid, attachment, error, stack),
    );
  }

  @visibleForTesting
  Future<void> debugFinalizeAttachmentSuccess(Chat chat, String tempGuid, Map<String, dynamic> data) =>
      _finalizeAttachmentSuccess(chat, tempGuid, data);

  Future<void> _finalizeAttachmentSuccess(Chat c, String tempGuid, Map<String, dynamic> data) async {
    final newMessage = Message.fromMap(data['data']);
    final responseAttachments = ((data['data']?['attachments'] as List?) ?? <dynamic>[])
        .whereType<Map>()
        .map((e) => Attachment.fromMap(e.cast<String, Object>()))
        .toList();
    // Swap attachment GUIDs first, then swap the message GUID.
    for (final a in responseAttachments) {
      try {
        await _matchAttachmentWithExisting(c, tempGuid, a);
        // Complete the attachment state.  We pass both the temp and real
        // message GUIDs because the socket event may have already moved
        // the MessageState to the real key before the HTTP response arrived.
        // The state key is intentionally left at the temp attachment GUID
        // so the Obx can still find it; _syncAttachmentStates promotes it
        // to the real key when updateMessage delivers the updated struct.
        if (Get.isRegistered<MessagesService>(tag: c.guid)) {
          MessagesSvc(c.guid).notifyAttachmentSendComplete(tempGuid, newMessage.guid!, tempGuid, a);
        }
      } catch (e, st) {
        Logger.warn('Failed to replace attachment ${a.guid}', error: e, trace: st, tag: _tag);
      }
    }
    await _matchMessageWithExisting(c, tempGuid, newMessage);
    attachmentProgress.removeWhere((e) => e.guid == tempGuid);
  }

  Future<Message> _finalizeAttachmentFailure(
    Chat c,
    Message m,
    String tempGuid,
    Attachment attachment,
    Object error,
    StackTrace stack,
  ) => _finalizeOutgoingFailure(
    c,
    m,
    tempGuid,
    logMessage: 'Failed to send attachment',
    error: error,
    stack: stack,
    onFailure: (errorMsg) async {
      // updateMessage (inside _finalizeOutgoingFailure) has already
      // re-keyed MessageState to errorMsg.guid, so notifyAttachmentTransferError
      // can use that key directly.
      if (Get.isRegistered<MessagesService>(tag: c.guid)) {
        MessagesSvc(c.guid).notifyAttachmentTransferError(errorMsg.guid!, attachment.guid!);
      }
    },
  ).whenComplete(() => attachmentProgress.removeWhere((e) => e.guid == tempGuid));

  @visibleForTesting
  Future<Message> debugFinalizeAttachmentFailure(
    Chat chat,
    Message message,
    String tempGuid,
    Attachment attachment,
    Object error,
  ) => _finalizeAttachmentFailure(chat, message, tempGuid, attachment, error, StackTrace.current);

  /// Reclassifies a local temp row loaded without its originating operation.
  ///
  /// Process-local queues and requests cannot survive a restart. The exact row
  /// therefore remains removable evidence of an ambiguous send, not proof of a
  /// terminal failure or a completed submission.
  Future<Message> reconcileLoadedSend(Chat chat, Message message, {bool Function()? isCurrent}) async {
    final guid = message.guid;
    if (guid == null ||
        message.id == null ||
        !guid.startsWith('temp-') ||
        isCurrent?.call() == false ||
        hasActiveSend(guid) ||
        message.isFromMe != true ||
        message.dateDeleted != null ||
        message.sendStatus != MessageSendStatus.pending) {
      return message;
    }
    final outcome = describeSendFailure(
      const SendTransportFailure('The send is no longer active. It may still have gone through.'),
      unanswered: true,
    );
    try {
      final result = await MessagingStore.current.db.writeSendOutcome((tx) async {
        if (isCurrent?.call() == false || hasActiveSend(guid)) return null;
        final current = await readSendAttempt(tx, MessagingStore.current, message.id!, guid, message);
        if (isCurrent?.call() == false || hasActiveSend(guid) || current == null) return null;
        return settleSendFailure(tx, current, outcome, unanswered: true);
      });
      if (isCurrent?.call() == false) return message;
      return result?.message ?? message;
    } catch (error, stack) {
      Logger.warn('Unable to reconcile loaded send', error: error, trace: stack, tag: _tag);
      return message;
    }
  }

  // ── Finalization helpers ─────────────────────────────────────────────────

  /// Centralises the post-success steps shared by text and multipart send paths:
  ///
  /// 1. Parses the server-confirmed [Message] from [data].
  /// 2. Calls [_matchMessageWithExisting] to swap the temp DB record and update
  ///    [ChatState] with the confirmed message.
  /// 3. Calls [onExtra] with the confirmed message for type-specific
  ///    side-effects (e.g. updating a reaction parent's UI state).
  ///
  /// Note: attachment success is finalized separately because
  /// attachment GUID swaps must complete *before* the message GUID swap — an
  /// ordering constraint that doesn't fit the [onExtra] model.
  Future<Message> _finalizeOutgoingSuccess(
    Chat c,
    String tempGuid,
    Map<String, dynamic> data, {
    Future<void> Function(Message confirmed)? onExtra,
  }) async {
    final serverMessage = Message.fromMap(data['data']);
    final accepted = await _matchMessageWithExisting(c, tempGuid, serverMessage);
    await onExtra?.call(accepted);
    return accepted;
  }

  /// Centralises the post-failure steps shared by every outgoing send path:
  ///
  /// 1. Logs at error level when [logMessage] is non-null.
  /// 2. When [error] is non-null: classifies it via [handleSendError] and
  ///    posts a "failed to send" notification if the UI is no longer alive.
  /// 3. Replaces the temp DB record with the error-state message.
  /// 4. Propagates the update to [MessagesService] and [ChatState].
  /// 5. Calls [onExtra] for state updates needed for either outcome (e.g.
  ///    reaction parent update), then [onFailure] for failure-only side-effects.
  ///
  /// An already-confirmed delivery calls only [onExtra]. Unconditional cleanup
  /// belongs in the caller's whenComplete, not a failure-only callback.
  /// Returns the DB-hydrated error or already-confirmed [Message].
  Future<Message> _finalizeOutgoingFailure(
    Chat c,
    Message m,
    String tempGuid, {
    String? logMessage,
    Object? error,
    StackTrace? stack,
    Future<void> Function(Message message)? onExtra,
    Future<void> Function(Message errorMsg)? onFailure,
  }) async {
    if (error != null) {
      return _finalizeSendOutcome(
        c,
        m,
        tempGuid,
        error,
        logMessage: logMessage,
        stack: stack,
        onExtra: onExtra,
        onFailure: onFailure,
      );
    }

    try {
      // Replace may fail, meaning it's already been replaced (likely by a socket event)
      final errorMsg = await Message.replaceMessage(tempGuid, m);
      if (Get.isRegistered<MessagesService>(tag: c.guid)) {
        MessagesSvc(c.guid).updateMessage(errorMsg, oldGuid: tempGuid);
      }

      // Only update latest message if the failed message is the current latest message.
      if (ChatsSvc.getChatState(c.guid)?.latestMessage.value?.guid == tempGuid) {
        ChatsSvc.updateChatLatestMessage(c.guid, errorMsg);
      }

      await onExtra?.call(errorMsg);
      await onFailure?.call(errorMsg);
      return errorMsg;
    } catch (ex, st) {
      Logger.warn(ex.toString(), error: ex, trace: st, tag: _tag);
      return m;
    }
  }

  Future<Message> _finalizeSendOutcome(
    Chat chat,
    Message original,
    String tempGuid,
    Object error, {
    String? logMessage,
    StackTrace? stack,
    Future<void> Function(Message)? onExtra,
    Future<void> Function(Message)? onFailure,
  }) async {
    final unanswered = isUnansweredSend(error);
    final outcome = describeSendFailure(error, unanswered: unanswered);
    final store = MessagingStore.current;
    Message? accepted;
    var failed = false;
    var updated = false;
    if (original.id case final int id) {
      try {
        final result = await store.db.writeSendOutcome((tx) async {
          final current = await readSendAttempt(tx, store, id, tempGuid, original);
          if (current == null ||
              current.dateDeleted != null ||
              current.isFromMe != true ||
              current.guid == null ||
              (current.guid!.startsWith('temp-') && current.guid != tempGuid)) {
            return (message: null as Message?, failed: !unanswered, updated: false);
          }
          return settleSendFailure(tx, current, outcome, unanswered: unanswered);
        });
        accepted = result.message;
        failed = result.failed;
        updated = result.updated;
      } catch (error, stack) {
        Logger.warn('Unable to persist send outcome', error: error, trace: stack, tag: _tag);
      }
    } else {
      failed = !unanswered;
    }
    final message = accepted ?? original;
    if (accepted == null) {
      message.error = outcome.error;
      if (unanswered) message.isSent = null;
      message.errorMessage = outcome.errorMessage;
    }
    final destination = accepted?.chat.target ?? chat;
    if (updated) _projectFailedSend(chat, destination, tempGuid, message, failed: failed);
    if (failed) {
      if (logMessage != null) Logger.error(logMessage, error: error, trace: stack, tag: _tag);
      await _notifyFailedSend(destination);
    }
    await onExtra?.call(message);
    if (failed) await onFailure?.call(message);
    return message;
  }

  void _projectFailedSend(Chat chat, Chat destination, String tempGuid, Message message, {required bool failed}) {
    for (final guid in {chat.guid, destination.guid}) {
      if (Get.isRegistered<MessagesService>(tag: guid)) {
        MessagesSvc(guid).updateMessage(message, oldGuid: tempGuid);
      }
      final chatState = ChatsSvc.getChatState(guid);
      final latest = chatState?.latestMessage.value;
      if (latest != null &&
          (latest.guid == tempGuid || latest.guid == message.guid) &&
          (latest.error == 0 || latest.isSendUnconfirmed) &&
          !latest.isDelivered &&
          latest.dateRead == null &&
          (failed || !latest.hasSendSuccess)) {
        chatState!.updateLatestMessageInternal(message);
      }
    }
  }

  Future<void> _notifyFailedSend(Chat destination) async {
    if (!LifecycleSvc.isAlive || !(ChatsSvc.getChatController(destination.guid)?.isAlive.value ?? false)) {
      await NotificationsSvc.createFailedToSend(destination);
    }
  }

  @visibleForTesting
  Future<Message> debugFinalizeOutgoingFailure(Chat chat, Message message, String tempGuid, Object error) =>
      _finalizeOutgoingFailure(chat, message, tempGuid, error: error);

  @visibleForTesting
  Future<void> debugFinalizeOutgoingSuccess(
    Chat chat,
    String tempGuid,
    Map<String, dynamic> data, {
    Future<void> Function(Message)? onExtra,
  }) => _finalizeOutgoingSuccess(chat, tempGuid, data, onExtra: onExtra);

  @visibleForTesting
  Future<void> debugMatchMessageWithExisting(Chat chat, String guid, Message replacement) =>
      _matchMessageWithExisting(chat, guid, replacement);

  // ── DB helpers ──────────────────────────────────────────────────────────

  /// Replaces the temp message record ([existingGuid]) with [replacement] in
  /// the DB and notifies [MessagesService] so the UI bubble transitions.
  ///
  /// Handles the parallel-delivery race where [IncomingMessageHandler] may
  /// have already processed the socket echo:
  ///
  /// * If [replacement.guid] is already in the DB (socket beat HTTP): update
  ///   the existing record if [replacement] is newer, clean up the stale temp,
  ///   and update the controller.
  /// * Otherwise: call [Message.replaceMessage] to rename the temp record to
  ///   the real GUID.
  Future<Message> _matchMessageWithExisting(Chat chat, String existingGuid, Message replacement) async {
    final _confirmedMessage = await reconcileAcceptedMessage(chat, existingGuid, replacement);
    _projectAcceptedMessage(chat, existingGuid, _confirmedMessage);

    // Move the interactive media directory (for handwriten / digital-touch
    // messages) from the temp-GUID path to the real-GUID path so that
    // EmbeddedMedia.getContent finds the pre-staged local file immediately
    // instead of falling back to a server download.
    if (!kIsWeb && existingGuid != replacement.guid && existingGuid.startsWith('temp')) {
      try {
        final oldMessageDir = Directory(join(FilesystemSvc.messagesPath, existingGuid));
        final newMessageDir = Directory(join(FilesystemSvc.messagesPath, replacement.guid!));
        if (oldMessageDir.existsSync() && !newMessageDir.existsSync()) {
          oldMessageDir.renameSync(newMessageDir.path);
        }
      } catch (ex) {
        Logger.warn(
          '[_matchMessageWithExisting] failed to move message media dir $existingGuid → ${replacement.guid}',
          error: ex,
          tag: _tag,
        );
      }
    }
    return _confirmedMessage;
  }

  void _projectAcceptedMessage(Chat chat, String existingGuid, Message accepted) {
    if (Get.isRegistered<MessagesService>(tag: chat.guid)) {
      MessagesSvc(chat.guid).updateMessage(accepted, oldGuid: existingGuid);
    }
    final latestGuid = ChatsSvc.getChatState(chat.guid)?.latestMessage.value?.guid;
    if (latestGuid == existingGuid || latestGuid == accepted.guid) {
      ChatsSvc.updateChatLatestMessage(chat.guid, accepted);
    }
  }

  /// Swaps a temp attachment GUID for the real one after the server confirms
  /// the upload.
  Future<void> _matchAttachmentWithExisting(Chat chat, String existingGuid, Attachment replacement) async {
    final replacementId = await MessagingStore.current.findAttachmentId(replacement.guid!);
    final alreadyPresent = replacementId == null ? null : await MessagingStore.current.attachmentById(replacementId);
    if (alreadyPresent != null) {
      await Attachment.replaceAttachmentAsync(replacement.guid, replacement);
      if (existingGuid != replacement.guid) {
        final staleId = await MessagingStore.current.findAttachmentId(existingGuid);
        final stale = staleId == null ? null : await MessagingStore.current.attachmentById(staleId);
        if (stale != null) {
          await Attachment.deleteAsync(stale.guid!);
        }
      } else {}
    } else {
      try {
        await Attachment.replaceAttachmentAsync(existingGuid, replacement);
      } catch (ex) {
        Logger.warn(
          '[_matchAttachmentWithExisting] FAILED: Unable to find & replace attachment with GUID $existingGuid',
          error: ex,
          tag: _tag,
        );
      }
    }

    // Move the file directory from the temp-GUID path to the real-GUID path so that
    // getContent finds the local file immediately without triggering a server download.
    if (!kIsWeb && existingGuid != replacement.guid && existingGuid.startsWith('temp')) {
      try {
        final oldDir = Directory('${Attachment.baseDirectory}/$existingGuid');
        final newDir = Directory(replacement.directory);
        if (oldDir.existsSync() && !newDir.existsSync()) {
          oldDir.renameSync(newDir.path);
        }
      } catch (ex) {
        Logger.warn(
          '[_matchAttachmentWithExisting] failed to move attachment dir $existingGuid → ${replacement.guid}',
          error: ex,
          tag: _tag,
        );
      }
    }
  }

  // ── Service lifecycle ────────────────────────────────────────────────────

  /// Cancels pending progress timers and fails any queued items.
  ///
  /// Called by GetIt when the singleton is unregistered.
  void dispose() {
    if (_disposed) return;
    _disposed = true;

    if (GetIt.I.isRegistered<GlobalIsolate>()) {
      GetIt.I<GlobalIsolate>().removeEventListener(
        IsolateEvent.attachmentUploadProgress,
        _handleAttachmentUploadProgressEvent,
      );
    }

    latestCancelToken?.cancel('OutgoingMessageHandler disposed');
    latestCancelToken = null;
    _sendProgressTrackers.clear();

    while (_queue.isNotEmpty) {
      final entry = _queue.removeFirst();
      final completer = entry.item.completer;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(StateError('OutgoingMessageHandler disposed before item was processed'));
      }
      entry.settleReply(ReplySendOutcome.unconfirmed);
    }
    for (final entry in _unsettledReplyEntries) {
      entry.settleReply(ReplySendOutcome.unconfirmed);
    }
    _unsettledReplyEntries.clear();
    _activePreparationCounts.clear();

    _isProcessing = false;
  }
}
