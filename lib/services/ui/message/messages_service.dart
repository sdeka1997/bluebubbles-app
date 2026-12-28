import 'package:bluebubbles/utils/performance_diagnostics.dart';
import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/app/state/attachment_state.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/helpers/types/extensions/extensions.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/helpers/types/helpers/string_helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/interfaces/sync_interface.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart';
import 'package:bluebubbles/models/models.dart' show AttachmentUploadProgress, MessageReceiptInfo;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

MessagesService? maybeFindMessagesSvc(String chatGuid) =>
    Get.isRegistered<MessagesService>(tag: chatGuid) ? Get.find<MessagesService>(tag: chatGuid) : null;

MessagesService ensureMessagesSvc(String chatGuid) =>
    maybeFindMessagesSvc(chatGuid) ?? Get.put(MessagesService(chatGuid), tag: chatGuid, permanent: true);

MessagesService registerMessagesSvc(MessagesService service) =>
    maybeFindMessagesSvc(service.tag) ?? Get.put(service, tag: service.tag, permanent: true);

// ignore: non_constant_identifier_names
MessagesService MessagesSvc(String chatGuid) {
  final service = maybeFindMessagesSvc(chatGuid);
  if (service == null) {
    throw StateError('MessagesService for chat $chatGuid is not registered. Only UI owner code should create it.');
  }
  return service;
}

String? lastReloadedChat() =>
    Get.isRegistered<String>(tag: 'lastReloadedChat') ? Get.find<String>(tag: 'lastReloadedChat') : null;

class MessagesService extends GetxController {
  static final Map<String, Size> cachedBubbleSizes = {};
  late Chat chat;
  StreamSubscription? _webMessageSub;
  final ChatMessages struct = ChatMessages();
  late Function(Message) newFunc;
  late Function(Message, {String? oldGuid}) updateFunc;
  late Function(Message) removeFunc;
  late Function(String) jumpToMessage;
  late List<Message> messagesRef;

  /// Local history mutation, not incoming-message delivery. Owned by the view.
  void Function()? recoveryChanged;

  int _recoveryGeneration = 0;

  void acceptRecoveredAssociations(List<Message> accepted) {
    _recoveryGeneration++;
    _serverHistoryOffset = 0;
    final window = struct.messages..sort(Message.sort);
    for (final message in accepted) {
      final guid = message.guid!;
      struct.updateExisting(message);
      if (message.chat.targetId != chat.id) {
        struct.removeTimelineMessage(guid);
        if (struct.existingMessages(guid).isEmpty) {
          messageStates.remove(guid)?.onClose();
        } else {
          messageStates[guid]?.updateFromMessage(message);
        }
      } else {
        // Do not turn an old selected row into an isolated loaded island:
        // jumping to it must still load its surrounding history from SQLite.
        final insideWindow =
            window.isEmpty ||
            (Message.sort(message, window.last) <= 0 &&
                (!_historicalWindow || Message.sort(message, window.first) >= 0));
        if (insideWindow) struct.addMessages([message]);
        messageStates[guid]?.updateFromMessage(message);
      }
    }
    // Preserve cursor, owner, composer and reply controller. No live-message
    // callbacks: those animate, play sounds and request smart replies.
    _recomputeDeliveredIndicators();
    recoveryChanged?.call();
  }

  final String tag;
  MessagesService(this.tag);

  bool _init = false;
  bool messagesLoaded = false;
  String? method;

  /// The view (State) currently driving this service. When a second
  /// ConversationView for the same chat is pushed (e.g. from a notification tap),
  /// both routes share this tagged instance — the superseded view's dispose must
  /// not delete it out from under its successor. See MessagesServiceMixin.
  Object? owner;

  // Each mounted view owns its callback binding. A newer route temporarily
  // drives the shared service; popping it restores the preceding live binding.
  final Map<Object, void Function()> _viewBindings = {};
  bool _closeWhenUnused = false;
  bool _forceCloseWhenUnused = false;
  final Set<Object> _clients = {};
  Object? _transfer;

  /// Composers own their selected service independently of the inline preview.
  void retainClient(Object client) => _clients.add(client);

  void releaseClient(Object client) {
    if (!_clients.remove(client)) return;
    _closeWhenUnused = true;
    _forceCloseWhenUnused = true;
    _closeIfUnused();
  }

  /// The reservation holds no widget/controller reference. The receiver clears
  /// it on attachment; the returned callback cancels only this transfer on error.
  VoidCallback prepareTransfer(Object client) {
    if (!_clients.contains(client)) throw StateError('Only a retained service client can transfer it');
    final transfer = _transfer = Object();
    return () {
      if (!identical(_transfer, transfer)) return;
      _transfer = null;
      _closeIfUnused();
    };
  }

  void _closeIfUnused() {
    if (_closeWhenUnused && _viewBindings.isEmpty && _clients.isEmpty && _transfer == null) {
      close(force: _forceCloseWhenUnused);
    }
  }

  void attachView(Object view, void Function() activate) {
    if (!identical(owner, view)) _recoveryGeneration++;
    _viewBindings.remove(view);
    _viewBindings[view] = activate;
    _transfer = null;
    owner = view;
    activate();
  }

  void detachView(Object view, {bool force = false, bool onlyDetach = false}) {
    if (!_viewBindings.containsKey(view)) return;
    if (!onlyDetach) {
      _closeWhenUnused = true;
      _forceCloseWhenUnused = _forceCloseWhenUnused || force;
    }
    _viewBindings.remove(view);
    if (!identical(owner, view)) return;
    _recoveryGeneration++;
    if (_viewBindings.isNotEmpty) {
      owner = _viewBindings.keys.last;
      _viewBindings.values.last();
      recoveryChanged?.call();
      return;
    }
    owner = null;
    _detachViewCallbacks();
    _closeIfUnused();
  }

  void _detachViewCallbacks() {
    newFunc = (_) {};
    updateFunc = (_, {String? oldGuid}) {};
    removeFunc = (_) {};
    jumpToMessage = (_) {};
    recoveryChanged = null;
    messagesRef = [];
  }

  void _clearOwnership() {
    _viewBindings.clear();
    _clients.clear();
    _transfer = null;
    owner = null;
    _closeWhenUnused = false;
    _forceCloseWhenUnused = false;
    _detachViewCallbacks();
  }

  /// Map of message states for granular reactivity
  /// Key is message GUID, value is MessageState
  /// Provides O(1) lookups and granular observable fields
  final Map<String, MessageState> messageStates = {};

  /// Listeners for redacted mode settings to update all MessageStates
  StreamSubscription? _redactedModeListener;
  StreamSubscription? _hideMessageContentListener;
  StreamSubscription? _hideAttachmentsListener;

  /// Granular reactivity map to track individual message updates
  /// Key: message guid, Value: timestamp of last update
  final RxMap<String, int> messageUpdateTrigger = <String, int>{}.obs;

  // ========== Delivered Indicator Tracking ==========
  // Plain (non-reactive) fields — DeliveredIndicator widgets observe the three
  // RxBool flags on each MessageState, not these tracking objects.

  /// Tracks the outgoing message that currently owns the "Read" indicator tier.
  MessageReceiptInfo? _lastReadInfo;

  /// Tracks the outgoing message that currently owns the "Delivered" indicator tier.
  MessageReceiptInfo? _lastDeliveredInfo;

  // ========== End Delivered Indicator Tracking ==========

  Message? get mostRecentSent => (struct.messages.where((e) => e.isFromMe!).toList()..sort(Message.sort)).firstOrNull;

  Message? get mostRecent => (struct.messages.toList()..sort(Message.sort)).firstOrNull;

  Message? get mostRecentReceived =>
      (struct.messages.where((e) => !e.isFromMe!).toList()..sort(Message.sort)).firstOrNull;

  // ========== MessageState Management ==========

  /// Every reactive projection starts with the receipt ownership already known
  /// to this service, including receipts received before the row was rendered.
  MessageState _createMessageState(Message message) {
    final state = MessageState(message);
    state.onInit();
    messageStates[message.guid!] = state;
    state.updateShowReadIndicatorInternal(_lastReadInfo?.guid == message.guid);
    state.updateShowDeliveredIndicatorInternal(_lastDeliveredInfo?.guid == message.guid);
    _normalizeDeliveredVsRead();
    return state;
  }

  /// Get or create a MessageState for a specific message GUID
  /// Creates the state if it doesn't exist
  /// Throws if message doesn't exist in struct
  MessageState getOrCreateMessageState(String guid) {
    if (!messageStates.containsKey(guid)) {
      final message = struct.getMessage(guid);
      if (message == null) {
        throw Exception('Cannot create MessageState: Message $guid not found in struct');
      }
      _createMessageState(message);
      Logger.debug("Created MessageState for message $guid", tag: "MessageState");
    }
    return messageStates[guid]!;
  }

  /// Get or create a [MessageState] for [message], initialising it if new.
  /// This is the widget-facing entry point (replaces getOrCreateController).
  MessageState getOrCreateState(Message message) {
    final guid = message.guid!;
    if (!messageStates.containsKey(guid)) {
      _createMessageState(message);
      Logger.debug("Created MessageState for message $guid", tag: "MessageState");
    }
    return messageStates[guid]!;
  }

  /// Get MessageState if it exists, null otherwise
  /// Use this when you're not sure if the message exists
  MessageState? getMessageStateIfExists(String guid) {
    return messageStates[guid];
  }

  /// Reconcile local temp rows before they become reactive state. A temp row
  /// loaded without its exact process-local operation is ambiguous, not still
  /// sending and not terminally failed.
  Future<List<Message>> _reconcileLoadedSends(List<Message> messages, int generation) async {
    if (!GetIt.I.isRegistered<OutgoingMessageHandler>()) return messages;
    final reconciled = <Message>[];
    for (final message in messages) {
      reconciled.add(
        await OutgoingMsgHandler.reconcileLoadedSend(chat, message, isCurrent: () => generation == _recoveryGeneration),
      );
      if (generation != _recoveryGeneration) return const <Message>[];
    }
    return reconciled;
  }

  /// Ensure MessageStates exist for a list of messages
  /// Creates states for messages that don't have them yet
  void _ensureMessageStates(List<Message> messages) {
    for (final message in messages) {
      if (message.guid != null && !messageStates.containsKey(message.guid)) {
        _createMessageState(message);
      }
      // Re-apply uploading state for any attachment that is still actively
      // being sent.  When MessagesService is torn down (user navigates away)
      // and then re-created (user re-enters), AttachmentState is constructed
      // fresh from the persisted data.  Because prepAttachment sets
      // isDownloaded=true before the upload completes, the constructor
      // defaults those attachments to transferState=complete/isSending=false,
      // hiding the in-progress send overlay.  This call corrects that.
      _restoreInFlightAttachmentStates(message);
    }
  }

  /// For each temp-GUID attachment on [message] that is actively tracked in
  /// [OutgoingMsgHandler.attachmentProgress], transitions the [AttachmentState]
  /// to [AttachmentTransferState.uploading] and populates
  /// [AttachmentState.uploadPreviewFile] from the local file — so re-entering
  /// a chat mid-upload immediately shows the correct progress UI instead of
  /// a brief [NotLoadedContent] flash.
  ///
  /// Only called for messages whose GUID starts with `temp`; non-temp messages
  /// and stale orphaned temp records (upload progress not in tracker) are
  /// left unchanged so existing behaviour is undisturbed.
  void _restoreInFlightAttachmentStates(Message message) {
    if (kIsWeb) return;
    final msgGuid = message.guid;
    if (msgGuid == null) return;

    for (final attachment in message.dbAttachments) {
      if (attachment.guid == null || !(attachment.guid!.startsWith('temp'))) continue;
      // Only restore if the upload is actively tracked in the singleton handler.
      // This intentionally skips stale temp records from crashed/killed sessions.
      final inFlight = OutgoingMsgHandler.attachmentProgress.firstWhereOrNull((e) => e.guid == attachment.guid);
      if (inFlight == null) continue;

      final msgState = messageStates[msgGuid];
      if (msgState == null) continue;

      final attState = msgState.getOrCreateAttachmentState(attachment.guid!, attachment: attachment);
      if (attState.transferState.value != AttachmentTransferState.uploading) {
        attState.updateTransferStateInternal(AttachmentTransferState.uploading, progress: inFlight.progress.value);
      } else {
        // Already uploading (same service instance, mid-upload refresh).
        // Sync the current progress value without a full state transition.
        attState.updateUploadProgressInternal(inFlight.progress.value);
      }

      // Populate the preview file so UploadProgressContent can render the
      // image behind the progress overlay immediately on re-entry.
      if (attState.uploadPreviewFile.value == null && attachment.transferName != null) {
        final pathName = attachment.path;
        if (File(pathName).existsSync()) {
          attState.updateUploadPreviewFileInternal(
            PlatformFile(name: attachment.transferName!, path: pathName, size: attachment.totalBytes ?? 0),
          );
        }
      }

      Logger.debug(
        'Restored in-flight upload state for attachment ${attachment.guid} (msg $msgGuid)',
        tag: 'AttachmentState',
      );
    }
  }

  // ========== End MessageState Management ==========

  // ========== AttachmentState Management ==========

  /// Returns the [AttachmentState] for [attachmentGuid] within the message
  /// identified by [messageGuid], or `null` if either state does not exist.
  AttachmentState? getAttachmentState(String messageGuid, String attachmentGuid) {
    return messageStates[messageGuid]?.getAttachmentState(attachmentGuid);
  }

  /// Notifies that an attachment upload is starting (called from
  /// [OutgoingMessageHandler.prepAttachment] before the HTTP call is made).
  ///
  /// Ensures the message and attachment are registered in the state maps and
  /// transitions the attachment to [AttachmentTransferState.uploading].
  void notifyAttachmentUploadStarted(Message message, Attachment attachment) {
    if (message.guid == null || attachment.guid == null) return;

    // Ensure the message is in the struct (the ObjectBox watch debounce may
    // not have fired yet at this point).
    if (struct.getMessage(message.guid!) == null) {
      struct.addMessages([message]);
    }

    // Create MessageState if it doesn't exist yet.
    if (!messageStates.containsKey(message.guid!)) {
      _createMessageState(message);
      Logger.debug("Created MessageState for outgoing message ${message.guid}", tag: "AttachmentState");
    }

    final messageState = messageStates[message.guid!]!;
    final attachmentState = messageState.getOrCreateAttachmentState(attachment.guid!, attachment: attachment);
    attachmentState.updateTransferStateInternal(AttachmentTransferState.uploading);

    // Populate uploadPreviewFile so the UI can show the image behind the
    // progress overlay while the upload is in flight.  The file was already
    // copied to attachment.path by prepAttachment.
    if (!kIsWeb && attachment.transferName != null) {
      final path = attachment.path;
      if (path.isNotEmpty && File(path).existsSync()) {
        attachmentState.updateUploadPreviewFileInternal(
          PlatformFile(name: attachment.transferName!, path: path, size: attachment.totalBytes ?? 0),
        );
      }
    }

    Logger.debug("AttachmentState[${attachment.guid}] → uploading (msg ${message.guid})", tag: "AttachmentState");
  }

  /// Updates the upload progress for an attachment in flight.
  /// [progress] is a value in [0.0, 1.0].
  void notifyAttachmentUploadProgress(String messageGuid, String attachmentGuid, double progress) {
    messageStates[messageGuid]?.getAttachmentState(attachmentGuid)?.updateUploadProgressInternal(progress);
  }

  /// Notifies that an attachment download has started.
  ///
  /// Transitions the attachment state to [AttachmentTransferState.downloading]
  /// and wires [ctrl.progress] into [AttachmentState.downloadProgress] so the
  /// UI receives live progress updates reactively.
  void notifyAttachmentDownloadStarted(String messageGuid, String attachmentGuid, AttachmentDownloadController ctrl) {
    final messageState = messageStates[messageGuid];
    if (messageState == null) return;

    AttachmentState attachmentState;
    try {
      attachmentState = messageState.getOrCreateAttachmentState(attachmentGuid, attachment: ctrl.attachment);
    } catch (_) {
      // Message may not have the attachment object yet; create a bare state.
      attachmentState = AttachmentState(ctrl.attachment);
      messageState.attachmentStates[attachmentGuid] = attachmentState;
    }

    attachmentState.updateTransferStateInternal(AttachmentTransferState.downloading);
    attachmentState.updateActiveDownloadInternal(ctrl);
    attachmentState.syncDownloadInternal(ctrl, (PlatformFile file) {
      _onAttachmentDownloadComplete(messageGuid, attachmentGuid, file);
    });

    Logger.debug("AttachmentState[$attachmentGuid] → downloading (msg $messageGuid)", tag: "AttachmentState");
  }

  /// Marks an attachment as fully downloaded and transitions its state to
  /// [AttachmentTransferState.complete].
  void notifyAttachmentDownloadComplete(String messageGuid, String attachmentGuid) {
    final state = messageStates[messageGuid]?.getAttachmentState(attachmentGuid);
    if (state == null) return;

    state.updateIsDownloadedInternal(true);
    state.updateActiveDownloadInternal(null);
    state.updateTransferStateInternal(AttachmentTransferState.complete);

    Logger.debug("AttachmentState[$attachmentGuid] → complete (msg $messageGuid)", tag: "AttachmentState");
  }

  /// Transitions an attachment to [AttachmentTransferState.error].
  void notifyAttachmentTransferError(String messageGuid, String attachmentGuid) {
    messageStates[messageGuid]
        ?.getAttachmentState(attachmentGuid)
        ?.updateTransferStateInternal(AttachmentTransferState.error);

    Logger.debug("AttachmentState[$attachmentGuid] → error (msg $messageGuid)", tag: "AttachmentState");
  }

  /// Re-keys an [AttachmentState] from [oldAttachmentGuid] to
  /// [newAttachmentGuid] within the message identified by [messageGuid].
  ///
  /// Called after an attachment GUID swap (temp → real) so that the state
  /// object survives the transition.  The [AttachmentState.guid] observable is
  /// also updated so reactive listeners receive the new value.
  void renameAttachmentState(String messageGuid, String oldAttachmentGuid, String newAttachmentGuid) {
    if (oldAttachmentGuid == newAttachmentGuid) return;

    final messageState = messageStates[messageGuid];
    if (messageState == null) return;

    final oldState = messageState.attachmentStates.remove(oldAttachmentGuid);
    if (oldState != null) {
      oldState.updateGuidInternal(newAttachmentGuid);
      messageState.attachmentStates[newAttachmentGuid] = oldState;
      Logger.debug(
        "Renamed AttachmentState $oldAttachmentGuid → $newAttachmentGuid (msg $messageGuid)",
        tag: "AttachmentState",
      );
    }
  }

  // ========== End AttachmentState Management ==========

  // ========== Attachment Send Completion ==========

  /// Called after the server confirms an outgoing attachment upload, or when
  /// the incoming handler replaces a temp attachment with the real one.
  ///
  /// Finds the attachment state at [tempAttachmentGuid] — the ORIGINAL key
  /// the state was stored under — and updates it in-place WITHOUT renaming
  /// the map key.  This is intentional: the widget's [_attachmentState] getter
  /// looks up by [part.attachments.first.guid] (always the temp GUID) so it
  /// must be able to find the state even after the Obx re-runs.  The deferred
  /// key rename from temp → real happens lazily in [_syncAttachmentStates]
  /// once [updateMessage] delivers the updated message struct.
  ///
  /// [tempMessageGuid] and [realMessageGuid] are used to locate the
  /// [MessageState]: the temp GUID is tried first (HTTP beats socket); the
  /// real GUID is the fallback for when the socket arrived first and the
  /// MessageState was already moved.
  void notifyAttachmentSendComplete(
    String tempMessageGuid,
    String realMessageGuid,
    String tempAttachmentGuid,
    Attachment resolvedAttachment,
  ) {
    final realAttGuid = resolvedAttachment.guid!;

    // Locate the MessageState — try temp key first, fall back to real.
    MessageState? messageState = messageStates[tempMessageGuid];
    if (messageState == null && realMessageGuid != tempMessageGuid) {
      messageState = messageStates[realMessageGuid];
    }
    if (messageState == null) {
      Logger.warn(
        'notifyAttachmentSendComplete: no MessageState for tempMsg=$tempMessageGuid / realMsg=$realMessageGuid',
        tag: 'AttachmentState',
      );
      return;
    }

    // Register the temp→real mapping so _syncAttachmentStates can promote the
    // correct state key deterministically (critical for multi-attachment messages).
    if (tempAttachmentGuid != realAttGuid) {
      messageState.registerGuidPromotion(tempAttachmentGuid, realAttGuid);
    }

    // Look up state by temp GUID.  If it was already promoted (rare race),
    // fall back to the real key.
    AttachmentState? state = messageState.attachmentStates[tempAttachmentGuid];
    if (state == null && tempAttachmentGuid != realAttGuid) {
      state = messageState.attachmentStates[realAttGuid];
    }
    if (state == null) {
      state = AttachmentState(resolvedAttachment);
      messageState.attachmentStates[tempAttachmentGuid] = state;
    }

    // Sync all metadata (guid, transferName, dimensions, …) so that
    // state.attachment.path uses the real transferName and guid.
    state.updateFromAttachment(resolvedAttachment);

    // Populate resolvedFile if we don't have it yet.
    if (!kIsWeb && state.resolvedFile.value == null && resolvedAttachment.transferName != null) {
      final filePath = resolvedAttachment.path;
      if (File(filePath).existsSync()) {
        state.updateResolvedFileInternal(
          PlatformFile(
            name: resolvedAttachment.transferName!,
            path: filePath,
            size: resolvedAttachment.totalBytes ?? 0,
          ),
        );
      } else {
        Logger.warn(
          'notifyAttachmentSendComplete: file not found at $filePath '
          'dirContents=${_listDir(resolvedAttachment.directory)}',
          tag: 'AttachmentState',
        );
      }
    }

    // Force-complete the state.  updateFromAttachment's isDownloaded guard
    // may skip the transition when isDownloaded was already true (set in
    // prepAttachment), so we do it explicitly here.
    state.updateIsDownloadedInternal(true);
    state.updateActiveDownloadInternal(null);
    if (state.transferState.value != AttachmentTransferState.complete) {
      state.updateTransferStateInternal(AttachmentTransferState.complete);
    }

    Logger.debug(
      'AttachmentState[$tempAttachmentGuid] → complete '
      '(will promote to $realAttGuid on next _syncAttachmentStates)',
      tag: 'AttachmentState',
    );
  }

  /// Helper: safely lists file names in [dirPath] for debug logging.
  static String _listDir(String dirPath) {
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return '<dir missing>';
      final names = dir.listSync().map((e) => e.path.split('/').last).join(', ');
      return names.isEmpty ? '<empty dir>' : names;
    } catch (_) {
      return '<error listing dir>';
    }
  }

  // ========== End Attachment Send Completion ==========

  /// Called by [MessagesService] when a download controller confirms the file.
  /// Updates [AttachmentState.resolvedFile] and clears [activeDownload] before
  /// delegating to [notifyAttachmentDownloadComplete].
  void _onAttachmentDownloadComplete(String messageGuid, String attachmentGuid, PlatformFile file) {
    final attState = messageStates[messageGuid]?.getAttachmentState(attachmentGuid);
    if (attState == null) return;
    attState.updateResolvedFileInternal(file);
    attState.updateActiveDownloadInternal(null);
    notifyAttachmentDownloadComplete(messageGuid, attachmentGuid);
  }

  /// Loads the renderable content for [attachment] and updates its
  /// [AttachmentState] accordingly.  Replaces the per-widget `updateContent`
  /// logic so all download orchestration lives in the service layer.
  ///
  /// Safe to call on every widget build — early-returns when the content is
  /// already resolved or a transfer is already in progress.
  Future<void> loadAttachmentContent(String messageGuid, Attachment attachment) async {
    if (attachment.guid == null) return;

    final msgState = messageStates[messageGuid];
    if (msgState == null) return;

    final attState = msgState.getOrCreateAttachmentState(attachment.guid!, attachment: attachment);

    // Don't interfere with active or already-resolved transfers.
    final ts = attState.transferState.value;
    if (ts == AttachmentTransferState.uploading) return;
    if (ts == AttachmentTransferState.downloading || ts == AttachmentTransferState.queued) return;
    if (ts == AttachmentTransferState.complete &&
        attState.resolvedFile.value != null &&
        attState.guid.value == attachment.guid) {
      return;
    }

    final dataGeneration = _recoveryGeneration;
    final attachmentGuid = attachment.guid!;
    var content = AttachmentsSvc.getContentForRendering(
      attachment,
      onComplete: (PlatformFile file) {
        _onAttachmentDownloadComplete(messageGuid, attachment.guid!, file);
      },
    );

    if (content is Future) {
      content = await content;
    }
    if (_recoveryGeneration != dataGeneration ||
        !identical(messageStates[messageGuid], msgState) ||
        !identical(msgState.getAttachmentState(attachmentGuid), attState) ||
        attachment.guid != attachmentGuid ||
        attState.guid.value != attachmentGuid) {
      return;
    }

    if (content is PlatformFile) {
      attState.updateResolvedFileInternal(content);
      attState.updateIsDownloadedInternal(true);
      if (attState.transferState.value != AttachmentTransferState.complete) {
        attState.updateTransferStateInternal(AttachmentTransferState.complete);
      }
      return;
    }

    if (content is AttachmentDownloadController) {
      attState.updateActiveDownloadInternal(content);
      notifyAttachmentDownloadStarted(messageGuid, attachment.guid!, content);
      return;
    }

    if (content is AttachmentWithProgress) {
      attState.updateUploadPreviewFileInternal(content.file);
      if (attState.transferState.value != AttachmentTransferState.uploading) {
        attState.updateTransferStateInternal(AttachmentTransferState.uploading);
      }
      return;
    }

    if (content is AttachmentUploadProgress) {
      // Upload in progress without an accessible preview file.
      if (attState.transferState.value != AttachmentTransferState.uploading) {
        attState.updateTransferStateInternal(AttachmentTransferState.uploading);
      }
      return;
    }

    if (content is Attachment) {
      if (attachment.guid?.startsWith('temp') ?? false) return;
      final messageError = struct.getMessage(messageGuid)?.error ?? 0;
      if (messageError != 0) return;

      if (await AttachmentsSvc.canAutoDownload()) {
        _startAttachmentDownload(messageGuid, content);
      }
    }
  }

  /// Starts a download for [attachment] and wires it into [AttachmentState].
  void _startAttachmentDownload(String messageGuid, Attachment attachment) {
    final msgGuid = messageGuid;
    final attGuid = attachment.guid!;
    final ctrl = AttachmentDownloader.startDownload(
      attachment,
      onComplete: (PlatformFile file) {
        _onAttachmentDownloadComplete(msgGuid, attGuid, file);
      },
    );

    final msgState = messageStates[messageGuid];
    if (msgState == null) return;

    final attState = msgState.getOrCreateAttachmentState(attGuid, attachment: attachment);
    attState.updateActiveDownloadInternal(ctrl);
    notifyAttachmentDownloadStarted(messageGuid, attGuid, ctrl);
  }

  /// Manually triggers a download for [attachment] (e.g., user tapped
  /// a not-loaded attachment).  The [messageGuid] must match the owning
  /// message's GUID.
  void startAttachmentDownload(String messageGuid, Attachment attachment) {
    _startAttachmentDownload(messageGuid, attachment);
  }

  /// Deletes the stale [AttachmentDownloadController] and restarts the
  /// download.  Called when the user taps a failed (error-state) attachment.
  void retryAttachmentDownload(String messageGuid, Attachment attachment) {
    if (attachment.guid != null) {
      AttachmentDownloader.clearControllerForGuid(attachment.guid!);
    }
    // Clear stale active-download reference before restarting.
    messageStates[messageGuid]?.getAttachmentState(attachment.guid!)?.updateActiveDownloadInternal(null);
    _startAttachmentDownload(messageGuid, attachment);
  }

  /// Deletes the local attachment files, resets the [AttachmentState] so the
  /// UI immediately shows the downloading UI, and starts a fresh download.
  ///
  /// Called when the user picks "Re-download from server".  Unlike a simple
  /// `attachmentRefreshKey` bump, this method explicitly clears `resolvedFile`
  /// and transitions the state to [AttachmentTransferState.downloading] so
  /// that [loadAttachmentContent]'s early-exit guards don't swallow the event.
  Future<void> redownloadAttachment(String messageGuid, Attachment attachment) async {
    final attGuid = attachment.guid;
    if (attGuid == null) return;

    // Hard reset any stale queued/completed controller before state wiring.
    AttachmentDownloader.clearControllerForGuid(attGuid);

    // 1. Reset the AttachmentState so the UI drops the resolved file
    //    immediately and shows the downloading widget instead.
    final attState = messageStates[messageGuid]?.getAttachmentState(attGuid);
    if (attState != null) {
      attState.updateResolvedFileInternal(null);
      attState.updateActiveDownloadInternal(null);
      attState.updateIsDownloadedInternal(false);
      attState.updateTransferStateInternal(AttachmentTransferState.idle);
    }

    // 2. Delete local files, reset DB flag, and register a new controller.
    try {
      await AttachmentsSvc.redownloadAttachment(attachment);
    } catch (e, s) {
      Logger.error('redownloadAttachment failed for $attGuid', error: e, trace: s, tag: 'MessagesService');
    }

    // 3. Wire the freshly created controller into the state machine so the
    //    Obx in AttachmentHolder rebuilds with DownloadingContent.
    final ctrl = AttachmentDownloader.getController(attGuid);
    if (ctrl != null) {
      notifyAttachmentDownloadStarted(messageGuid, attGuid, ctrl);
    } else {
      // Defensive fallback: ensure the re-download always starts.
      _startAttachmentDownload(messageGuid, attachment);
    }
  }

  // ========== End Attachment Download Orchestration ==========

  void init(
    Chat c,
    Function(Message) onNewMessage,
    Function(Message, {String? oldGuid}) onUpdatedMessage,
    Function(Message) onDeletedMessage,
    Function(String) jumpToMessageFunc,
    List<Message> messagesRef,
  ) {
    chat = c;
    Get.put<String>(tag, tag: 'lastReloadedChat');

    updateFunc = onUpdatedMessage;
    removeFunc = onDeletedMessage;
    newFunc = onNewMessage;
    jumpToMessage = jumpToMessageFunc;
    this.messagesRef = messagesRef;

    // watch for new messages (web only; native platforms use explicit addNewMessage calls)
    if (!_init) {
      if (kIsWeb) {
        _webMessageSub = WebListeners.newMessage.listen((tuple) {
          if (tuple.chat?.guid == chat.guid) {
            _handleNewMessage(tuple.message);
          }
        });
      }
    }
    _init = true;
    _setupRedactedModeListeners();
  }

  /// Set up global listeners for redacted mode settings that update all message states
  void _setupRedactedModeListeners() {
    // Cancel existing listeners if any
    _redactedModeListener?.cancel();
    _hideMessageContentListener?.cancel();
    _hideAttachmentsListener?.cancel();

    // Listen to redacted mode master toggle - when enabled, redact all messages; when disabled, unredact all
    _redactedModeListener = SettingsSvc.settings.redactedMode.listen((enabled) {
      for (final messageState in messageStates.values) {
        if (enabled) {
          messageState.redactFields();
        } else {
          messageState.unredactFields();
        }
      }
    });

    // Listen to hideMessageContent toggle - only affects message text/subject
    _hideMessageContentListener = SettingsSvc.settings.hideMessageContent.listen((enabled) {
      for (final messageState in messageStates.values) {
        if (enabled) {
          messageState.redactMessageContent();
        } else {
          messageState.unredactMessageContent();
        }
      }
    });

    // Listen to hideAttachments toggle - updates shouldHideAttachments on all message states
    _hideAttachmentsListener = SettingsSvc.settings.hideAttachments.listen((enabled) {
      final rm = SettingsSvc.settings.redactedMode.value;
      for (final messageState in messageStates.values) {
        messageState.updateShouldHideAttachmentsInternal(rm && enabled);
      }
    });
  }

  @override
  void onClose() {
    _clearOwnership();
    _recoveryGeneration++;
    _serverHistoryOffset = 0;
    if (_init) {
      _webMessageSub?.cancel();
      _redactedModeListener?.cancel();
      _hideMessageContentListener?.cancel();
      _hideAttachmentsListener?.cancel();
    }
    _init = false;
    // Dispose all message states (attachment workers + web subscription)
    for (final messageState in messageStates.values) {
      messageState.onClose();
    }
    messageStates.clear();
    super.onClose();
  }

  void close({bool force = false}) {
    _clearOwnership();
    _recoveryGeneration++;
    _serverHistoryOffset = 0;
    String? lastChat = lastReloadedChat();
    if ((force || lastChat != tag) && identical(maybeFindMessagesSvc(tag), this)) {
      Get.delete<MessagesService>(tag: tag, force: true);
    }

    struct.flush();
    _olderCursor = null;
    _historicalWindow = false;
    messagesLoaded = false;
    messageUpdateTrigger.clear();
    for (final state in messageStates.values) {
      state.onClose();
    }
    messageStates.clear();
  }

  void reload() {
    _recoveryGeneration++;
    _serverHistoryOffset = 0;
    _olderCursor = null;
    _historicalWindow = false;
    messagesLoaded = false;
    struct.flush();
    messageUpdateTrigger.clear();
    for (final state in messageStates.values) {
      state.onClose();
    }
    messageStates.clear();
    Get.put<String>(tag, tag: 'lastReloadedChat');
  }

  /// Adds [message] to the active chat view if it is not already present.
  /// Called by external synchronization paths (e.g. incremental sync) as an
  /// explicit dispatch that complements the ObjectBox watch-based flow.
  Future<void> addNewMessage(Message message) async {
    if (message.guid == null) return;
    if (struct.getMessage(message.guid!) != null) return;
    await _handleNewMessage(message);
  }

  Future<void> _handleNewMessage(Message message) async {
    final generation = _recoveryGeneration;
    // Add to struct first to ensure it's available for lookups
    struct.addMessages([message]);

    // Create or update MessageState for this message.
    // If it already exists (e.g. created by prepAttachment before the ObjectBox
    // watch fired), update the metadata rather than overwriting transfer states.
    if (message.guid != null) {
      if (!messageStates.containsKey(message.guid!)) {
        _createMessageState(message);
        Logger.debug("Created MessageState for new message ${message.guid}", tag: "MessageState");
      } else {
        messageStates[message.guid!]!.updateFromMessage(message);
        Logger.debug("Updated existing MessageState for message ${message.guid}", tag: "MessageState");
      }
    }

    // Handle reactions with improved reactivity
    if (message.associatedMessageGuid != null) {
      final parentMessage = struct.getMessage(message.associatedMessageGuid!);
      if (parentMessage != null) {
        // Add to parent's associated messages list
        parentMessage.associatedMessages.add(message);

        // Update parent MessageState with the new reaction
        final parentState = messageStates[message.associatedMessageGuid!];
        if (parentState != null) {
          parentState.addAssociatedMessageInternal(message);
          Logger.debug(
            "Added reaction ${message.guid} to MessageState of parent ${message.associatedMessageGuid}",
            tag: "MessageState",
          );
        }

        // Notify UI of update (no longer need to call controller methods)
        triggerMessageUpdate(message.associatedMessageGuid!);
      } else {
        Logger.warn(
          "Parent message not found for reaction ${message.guid} (parent: ${message.associatedMessageGuid})",
          tag: "MessageReactivity",
        );
      }
    }

    // Handle thread originators with improved reactivity
    if (message.threadOriginatorGuid != null) {
      await _hydrateReplyParents([message], generation);
      if (generation != _recoveryGeneration) return;
      // Update thread originator MessageState
      final originatorState = messageStates[message.threadOriginatorGuid!];
      if (originatorState != null) {
        final currentCount = originatorState.threadReplyCount.value;
        originatorState.updateThreadReplyCountInternal(currentCount + 1);
        Logger.debug(
          "Incremented thread reply count for ${message.threadOriginatorGuid} to ${currentCount + 1}",
          tag: "MessageState",
        );
      }

      // Notify UI of update
      triggerMessageUpdate(message.threadOriginatorGuid!);
    }

    _notifyRepliesTo(message.guid!);

    // Only call newFunc for non-reactions (regular messages)
    if (message.associatedMessageGuid == null) {
      newFunc.call(message);
    }

    // Incrementally update indicator ownership for new outgoing messages.
    // Reactions don't carry receipt status so skip them.
    if (message.associatedMessageGuid == null) {
      _updateIndicatorsForMessage(message);
    }
  }

  void _notifyRepliesTo(String parentGuid) {
    for (final reply in struct.repliesTo(parentGuid)) {
      triggerMessageUpdate(reply.guid!);
    }
  }

  /// Parent lookup is shared by live arrivals and history hydration. A quoted
  /// parent stays outside the timeline until it is independently paged there.
  Future<void> _hydrateReplyParents(Iterable<Message> replies, int generation,
      {ConversationViewController? controller}) async {
    for (final reply in replies) {
      final guid = reply.threadOriginatorGuid;
      if (guid == null || guid == reply.guid) continue;
      var parent = struct.getThreadOriginator(guid);
      parent ??= await MessagingStore.current.messageByGuid(guid);
      if (generation != _recoveryGeneration) return;
      if (parent == null) continue;
      final state = getOrCreateState(parent);
      if (controller != null) state.cvController = controller;
      struct.addThreadOriginator(parent);
      triggerMessageUpdate(reply.guid!);
    }
  }

  /// Refresh only send status on existing timeline, thread, and bubble owners.
  void applyRefreshedSendStatus(Message persisted) {
    final guid = persisted.guid!;
    messageStates[guid]?.applyRefreshedSendStatus(persisted);
    final timeline = struct.getMessage(guid);
    for (final owner in struct.existingMessages(guid)) {
      if (owner.applyRefreshedSendStatus(persisted) && identical(owner, timeline)) {
        _updateIndicatorsForMessage(owner);
      }
    }
  }

  void updateMessage(Message updated, {String? oldGuid}) {
    final keys = {updated.guid!, ?oldGuid};
    final inTimeline = keys.any((key) => struct.getMessage(key) != null);
    final states = keys.map((key) => messageStates[key]).whereType<MessageState>().toList();
    // Reconcile the old identity first, then the accepted identity. Merging
    // real -> temp would reset send evidence before the sparse real update.
    // Include states in each identity group, not after all cache owners.
    final existing = [
      for (final key in {?oldGuid, updated.guid!}) ...[
        ...struct.existingMessages(key),
        if (messageStates[key] != null) messageStates[key]!.message,
      ],
    ];
    if (existing.isEmpty) return;

    // Reconcile all loaded projections before applying the accepted update.
    // Sparse copies must not erase richer content or stronger receipt evidence.
    var accepted = existing.first;
    for (final cached in existing.skip(1)) {
      if (!identical(accepted, cached)) accepted = Message.merge(accepted, cached);
    }
    updated = Message.merge(accepted, updated);
    for (final cached in existing) {
      if (!identical(cached, updated)) Message.merge(cached, updated);
    }
    struct.updateExisting(updated, oldGuid: oldGuid);
    // Preserve normal main-message routing (notably temp reply promotion),
    // without inserting thread-only parents into the timeline.
    if (inTimeline) struct.addMessages([updated]);
    for (final state in states.skip(1)) {
      state.updateFromMessage(updated);
    }
    final messageState = states.firstOrNull;

    if (messageState != null) {
      messageState.updateFromMessage(updated);
      Logger.debug("Updated MessageState for message ${updated.guid}", tag: "MessageState");

      // If guid changed (temp -> real), update the map
      if (oldGuid != null && oldGuid != updated.guid) {
        messageStates.remove(oldGuid);
        if (updated.guid != null) {
          messageStates[updated.guid!] = messageState;
          Logger.debug("Moved MessageState from $oldGuid to ${updated.guid}", tag: "MessageState");
        }

        // Notify the state to merge the new message reference and rebuild parts.
        // notifyGuidSwap avoids re-entering this method.
        messageState.notifyGuidSwap(updated);

        // Keep tracking refs consistent with the new key so that
        // _updateIndicatorsForMessage targets the correct messageStates entry.
        _renameIndicatorTracking(oldGuid, updated.guid!);
      }
    }

    // Trigger granular update for this specific message
    triggerMessageUpdate(updated.guid!);
    _notifyRepliesTo(updated.guid!);
    if (updated.threadOriginatorGuid != null) {
      unawaited(_hydrateReplyParents([updated], _recoveryGeneration).catchError((Object error, StackTrace stack) {
        Logger.warn('Failed to hydrate reply context', error: error, trace: stack, tag: 'MessagesService');
      }));
    }

    // Incrementally update indicator ownership; dates or GUID may have changed.
    if (inTimeline) {
      _updateIndicatorsForMessage(updated);
      updateFunc.call(updated, oldGuid: oldGuid);
    }
  }

  void removeMessage(Message toRemove) {
    struct.removeMessage(toRemove.guid!);
    struct.removeAttachments(toRemove.dbAttachments.map((e) => e.guid!));
    messageUpdateTrigger.remove(toRemove.guid!);

    // Dispose attachment states and remove MessageState
    messageStates.remove(toRemove.guid!)?.onClose();
    Logger.debug("Removed MessageState for message ${toRemove.guid}", tag: "MessageState");

    // Recompute indicator ownership after the message is gone.
    _recomputeDeliveredIndicators();

    removeFunc.call(toRemove);
  }

  /// Check if a specific message has been updated (for granular Obx widgets)
  bool isMessageUpdated(String guid) {
    return messageUpdateTrigger.containsKey(guid);
  }

  /// Trigger an update for a specific message (useful for reactions, read receipts, etc.)
  void triggerMessageUpdate(String guid) {
    messageUpdateTrigger[guid] = (messageUpdateTrigger[guid] ?? 0) + 1;
  }

  /// Clear the update flag for a message after it's been processed
  void clearMessageUpdate(String guid) {
    messageUpdateTrigger.remove(guid);
  }

  // ========== Delivered Indicator Recomputation ==========

  /// Renames tracking refs when a message GUID changes (temp → real).
  /// Must be called BEFORE [_updateIndicatorsForMessage] on the same update
  /// so that the tracking fields stay consistent with [messageStates] keys.
  void _renameIndicatorTracking(String oldGuid, String newGuid) {
    if (_lastReadInfo?.guid == oldGuid) {
      _lastReadInfo = MessageReceiptInfo(newGuid, date: _lastReadInfo!.date, createdDate: _lastReadInfo!.createdDate);
    }
    if (_lastDeliveredInfo?.guid == oldGuid) {
      _lastDeliveredInfo = MessageReceiptInfo(
        newGuid,
        date: _lastDeliveredInfo!.date,
        createdDate: _lastDeliveredInfo!.createdDate,
      );
    }
  }

  /// Incrementally updates indicator ownership for a single outgoing [message].
  ///
  /// Used on [_handleNewMessage] and [updateMessage].  Avoids a full list scan
  /// by comparing the incoming message's tier-relevant date against the stored
  /// tracking info:
  /// - **Read**: compares [Message.dateRead] vs stored date (also dateRead).
  /// - **Delivered**: compares [Message.dateDelivered] vs stored date; when
  ///   [Message.isDelivered] is true but no timestamp is present, falls back
  ///   to [Message.dateCreated] compared against whatever date the current
  ///   owner stored.
  ///
  /// Only outgoing (isFromMe == true) messages participate in any indicator tier.
  void _updateIndicatorsForMessage(Message message) {
    if (message.isFromMe != true || message.guid == null) return;

    final guid = message.guid!;

    // Helper: returns true when [candidate] is strictly newer than [stored].
    bool isNewer(DateTime? candidate, DateTime? stored) {
      if (candidate == null) return false;
      if (stored == null) return true;
      return candidate.isAfter(stored);
    }

    // ---- Read tier: compare by dateRead ----
    if (message.dateRead != null) {
      final current = _lastReadInfo;
      if (current?.guid != guid && isNewer(message.dateRead, current?.date)) {
        messageStates[current?.guid]?.updateShowReadIndicatorInternal(false);
        _lastReadInfo = MessageReceiptInfo(guid, date: message.dateRead, createdDate: message.dateCreated);
        messageStates[guid]?.updateShowReadIndicatorInternal(true);
      }
    }

    // ---- Delivered tier: qualifies only when delivered but NOT yet read.  ----
    //      A message that gains dateRead exits the delivered tier so the next
    //      most-recently-delivered (unread) message takes over.
    final hasDelivered = message.dateDelivered != null || message.isDelivered;
    if (hasDelivered && message.dateRead == null) {
      final effectiveDate = message.dateDelivered ?? message.dateCreated;
      final current = _lastDeliveredInfo;
      if (current?.guid != guid && isNewer(effectiveDate, current?.date)) {
        messageStates[current?.guid]?.updateShowDeliveredIndicatorInternal(false);
        _lastDeliveredInfo = MessageReceiptInfo(guid, date: effectiveDate, createdDate: message.dateCreated);
        messageStates[guid]?.updateShowDeliveredIndicatorInternal(true);
      }
    } else if (message.dateRead != null && _lastDeliveredInfo?.guid == guid) {
      // This message was the delivered-tier owner but has now been read.
      // Clear its delivered flag and find the next eligible message.
      messageStates[guid]?.updateShowDeliveredIndicatorInternal(false);
      _lastDeliveredInfo = null;
      _recomputeDeliveredIndicator();
    }

    _normalizeDeliveredVsRead();
  }

  /// Targeted rescan for the delivered tier only.  Called when the previous
  /// delivered-tier owner gains a read receipt and we need to find the next
  /// newest delivered-but-not-read message.
  void _recomputeDeliveredIndicator() {
    Message? best;
    DateTime? bestDate;
    for (final m in struct.messages.where((e) => e.isFromMe == true)) {
      if ((m.dateDelivered == null && !m.isDelivered) || m.dateRead != null) continue;
      final effectiveDate = m.dateDelivered ?? m.dateCreated;
      if (best == null || (effectiveDate != null && (bestDate == null || effectiveDate.isAfter(bestDate)))) {
        best = m;
        bestDate = effectiveDate;
      }
    }
    if (best?.guid != null) {
      _lastDeliveredInfo = MessageReceiptInfo(best!.guid!, date: bestDate, createdDate: best.dateCreated);
      messageStates[best.guid!]?.updateShowDeliveredIndicatorInternal(true);
    }
    _normalizeDeliveredVsRead();
  }

  /// Suppresses or re-enables the delivered indicator based on whether a newer
  /// read message exists.  A read receipt on a newer (or same-age) message
  /// supersedes any older "Delivered" label.  Call this after updating either
  /// the read or delivered tier so the flag always reflects cross-tier state.
  void _normalizeDeliveredVsRead() {
    if (_lastDeliveredInfo == null) return;
    final bool shouldShow;
    if (_lastReadInfo == null) {
      shouldShow = true;
    } else {
      final readCreated = _lastReadInfo!.createdDate;
      final deliveredCreated = _lastDeliveredInfo!.createdDate;
      // Show delivered only if it is strictly newer than the read message.
      // When dates are unavailable, the read message wins (hide delivered).
      shouldShow = readCreated != null && deliveredCreated != null && deliveredCreated.isAfter(readCreated);
    }
    messageStates[_lastDeliveredInfo!.guid]?.updateShowDeliveredIndicatorInternal(shouldShow);
  }

  /// Full two-tier recompute across all loaded outgoing messages.
  ///
  /// Used on initial load ([loadChunk] / [loadSearchChunk]) and on [removeMessage]
  /// when the removed message may have been an indicator owner.  Prefer
  /// [_updateIndicatorsForMessage] for add/update events.
  void _recomputeDeliveredIndicators() {
    final outgoing = struct.messages.where((e) => e.isFromMe == true).toList()..sort(Message.sort);

    // ---- Read tier: find message with newest dateRead ----
    Message? newLastRead;
    for (final m in outgoing) {
      if (m.dateRead == null) continue;
      if (newLastRead == null || m.dateRead!.isAfter(newLastRead.dateRead!)) newLastRead = m;
    }
    if (newLastRead?.guid != _lastReadInfo?.guid) {
      messageStates[_lastReadInfo?.guid]?.updateShowReadIndicatorInternal(false);
      _lastReadInfo = newLastRead != null
          ? MessageReceiptInfo(newLastRead.guid!, date: newLastRead.dateRead, createdDate: newLastRead.dateCreated)
          : null;
      if (_lastReadInfo != null) messageStates[_lastReadInfo!.guid]?.updateShowReadIndicatorInternal(true);
    }

    // ---- Delivered tier: find message with newest effective delivery date.
    //      Only considers messages that are delivered but NOT yet read — a read
    //      message should exit the delivered tier so the read tier owns it. ----
    Message? newLastDelivered;
    DateTime? newLastDeliveredDate;
    for (final m in outgoing) {
      if ((m.dateDelivered == null && !m.isDelivered) || m.dateRead != null) continue;
      final effectiveDate = m.dateDelivered ?? m.dateCreated;
      if (newLastDelivered == null ||
          (effectiveDate != null && (newLastDeliveredDate == null || effectiveDate.isAfter(newLastDeliveredDate)))) {
        newLastDelivered = m;
        newLastDeliveredDate = effectiveDate;
      }
    }
    if (newLastDelivered?.guid != _lastDeliveredInfo?.guid) {
      messageStates[_lastDeliveredInfo?.guid]?.updateShowDeliveredIndicatorInternal(false);
      _lastDeliveredInfo = newLastDelivered != null
          ? MessageReceiptInfo(
              newLastDelivered.guid!,
              date: newLastDeliveredDate,
              createdDate: newLastDelivered.dateCreated,
            )
          : null;
      if (_lastDeliveredInfo != null) {
        messageStates[_lastDeliveredInfo!.guid]?.updateShowDeliveredIndicatorInternal(true);
      }
    }

    _normalizeDeliveredVsRead();
  }

  // ========== End Delivered Indicator Recomputation ==========

  /// Creates a new logical send attempt without mutating the failed Apple row.
  @visibleForTesting
  static Message newRetryAttempt(Message failed, {DateTime? now}) {
    final retry = Message.fromMap(failed.toMap());
    retry.id = null;
    retry.dbAttachments.clear();
    retry.originalROWID = null;
    retry.guid = null;
    retry.generateTempGuid();
    retry.error = 0;
    retry.errorMessage = null;
    final metadata = Map<String, dynamic>.from(retry.metadata ?? const {});
    metadata.remove('attachmentBatch');
    retry.metadata = metadata.isEmpty ? null : metadata;
    retry.isSent = false;
    retry.dateCreated = now ?? DateTime.now();
    retry.dateDelivered = null;
    retry.dateRead = null;
    return retry;
  }

  /// Preserves the failed Apple-correlated row and queues a distinct retry attempt.
  Future<void> retryFailedMessage(Message message, {String? oldGuid}) async {
    final retry = newRetryAttempt(message);
    // Link-card artwork is generated by Apple, not a user-selected upload.
    final generatedPreview = message.balloonBundleId == 'com.apple.messages.URLBalloonProvider';
    if (generatedPreview) {
      if (message.url == null) throw StateError('The original link text is unavailable for retry');
      retry.text = sanitizeString(message.text);
      retry.attributedBody = [];
      retry.hasAttachments = false;
    }
    final originalAttachments = generatedPreview
        ? <Attachment>[]
        : message.dbAttachments.whereType<Attachment>().toList(growable: false);
    final retryAttachments = <Attachment>[];
    final attachmentGuids = <String, String>{};
    for (int i = 0; i < originalAttachments.length; i++) {
      final original = originalAttachments[i];
      final bytes = await File(original.path).readAsBytes();
      final attachment = Attachment.fromMap(original.toMap());
      attachment.id = null;
      attachment.originalROWID = null;
      attachment.guid = originalAttachments.length == 1 ? retry.guid : '${retry.guid}-part-$i';
      attachment.bytes = bytes;
      final metadata = Map<String, dynamic>.from(attachment.metadata ?? const {});
      metadata.remove('source_path');
      attachment.metadata = metadata.isEmpty ? null : metadata;
      retryAttachments.add(attachment);
      if (original.guid != null) attachmentGuids[original.guid!] = attachment.guid!;
    }
    retry.attributedBody = retry.attributedBody
        .map(
          (body) => AttributedBody(
            string: body.string,
            runs: body.runs.map((run) {
              final attrs = run.attributes;
              final originalGuid = attrs?.attachmentGuid;
              if (originalGuid == null) return run;
              final newGuid = attachmentGuids[originalGuid];
              if (newGuid == null) throw StateError('The retry composition refers to an unavailable attachment');
              return Run(
                range: List<int>.from(run.range),
                attributes: Attributes(
                  messagePart: attrs!.messagePart,
                  attachmentGuid: newGuid,
                  mention: attrs.mention,
                  audioTranscript: attrs.audioTranscript,
                ),
              );
            }).toList(),
          ),
        )
        .toList();

    final savedRetry = (await chat.addMessage(retry, attachments: retryAttachments)).message;
    for (final attachment in retryAttachments) {
      attachment.id = savedRetry.dbAttachments.firstWhere((saved) => saved.guid == attachment.guid).id;
    }
    struct.addMessages([savedRetry]);
    final retryState = getOrCreateMessageState(savedRetry.guid!);
    newFunc(savedRetry);

    await NotificationsSvc.clearFailedToSend(chat.id!);

    for (final attachment in retryAttachments) {
      if (!OutgoingMsgHandler.attachmentProgress.any((entry) => entry.guid == attachment.guid)) {
        OutgoingMsgHandler.attachmentProgress.add(AttachmentUploadProgress(attachment.guid!, 0.0.obs));
      }
    }

    if (retryAttachments.length > 1 ||
        (retryAttachments.isNotEmpty && savedRetry.itemType != 5 && savedRetry.fullText.isNotEmpty)) {
      OutgoingMsgHandler.queue(
        OutgoingMultiAttachment(chat: chat, message: savedRetry, attachments: retryAttachments, isRetry: true),
      );
    } else if (retryAttachments.isNotEmpty) {
      OutgoingMsgHandler.queue(
        OutgoingAttachment(
          chat: chat,
          message: savedRetry,
          attachment: retryAttachments.single,
          isAudioMessage: savedRetry.itemType == 5,
          isRetry: true,
        ),
      );
    } else {
      OutgoingMsgHandler.queue(OutgoingMessage(chat: chat, message: savedRetry, isRetry: true));
    }

    // Keep both MessageStates: the failed attempt remains truthful, while the
    // new temporary attempt owns its own progress and eventual confirmation.
    messageStates[savedRetry.guid!] = retryState;
    ChatsSvc.updateChatLatestMessage(tag, savedRetry);
  }

  bool canRemoveLocalOrphan(String guid) {
    final message = messageStates[guid]?.message;
    return message != null &&
        message.guid == guid &&
        guid.startsWith('temp-') &&
        message.isFromMe == true &&
        message.sendStatus == MessageSendStatus.unknown &&
        !OutgoingMsgHandler.hasActiveSend(guid);
  }

  /// Remove a BubbleBeam-only orphan from local state.
  ///
  /// This deliberately re-reads the current [MessageState] and accepts only an
  /// outgoing temporary GUID whose exact send is unknown and no longer active.
  /// It reuses [deleteMessage], which deletes Android-local state only; it does
  /// not call the server's Apple-message deletion API.
  Future<bool> removeLocalOrphan(String guid) async {
    if (!canRemoveLocalOrphan(guid)) return false;

    await deleteMessage(messageStates[guid]!.message);
    return true;
  }

  /// Delete a message from DB, struct, and MessageState.
  /// If the deleted message was the chat's latest, updates the chat's latest message
  /// in both the database and reactive state.
  Future<void> deleteMessage(Message message) async {
    final deletedGuid = message.guid!;
    await Message.delete(deletedGuid);
    removeMessage(message);
    await _updateLatestMessageAfterDeletion(deletedGuid);
  }

  /// Soft-delete a message (sets dateDeleted) and remove it from the struct and MessageState.
  /// If the deleted message was the chat's latest, updates the chat's latest message
  /// in both the database and reactive state.
  Future<void> softDeleteMessage(Message message) async {
    final deletedGuid = message.guid!;
    await Message.softDelete(deletedGuid);
    removeMessage(message);
    await _updateLatestMessageAfterDeletion(deletedGuid);
  }

  /// Un-hide a message Apple moved back out of Recently Deleted (clears
  /// dateDeleted) and put it back into the struct and MessageState.
  /// The inverse of [softDeleteMessage]; if the restored message is newer than
  /// the chat's current latest, the chat's latest message is updated too.
  Future<void> restoreMessage(Message message) async {
    final restoredGuid = message.guid!;
    await Message.restore(restoredGuid);
    message.dateDeleted = null;
    struct.addMessages([message]);
    // Adding to the struct alone leaves the open list untouched: the view
    // renders from its own message list and MessageStates, exactly as a new
    // incoming message does, so take the same path.
    getOrCreateState(message);
    newFunc(message);
    ChatsSvc.updateChatLatestMessage(tag, message);
  }

  /// If [deletedGuid] was the chat's latest message, fetches the new latest from the
  /// database and updates both [ChatState] and the [Chat] DB record.
  Future<void> _updateLatestMessageAfterDeletion(String deletedGuid) async {
    if (kIsWeb) return;
    final chatState = ChatsSvc.getChatState(tag);
    if (chatState == null || chatState.latestMessage.value?.guid != deletedGuid) return;
    final chat = ChatsSvc.findChatByGuid(tag);
    if (chat == null) return;
    final latest = chat.id == null ? null : await MessagingStore.current.newestMessageIn(chat.id!);
    if (latest != null) {
      // The newest message was just deleted, so the surviving latest is older
      // than the current pointer — allow the downgrade here specifically.
      ChatsSvc.updateChatLatestMessage(tag, latest, allowOlder: true);
      return;
    }

    // Nothing survived: the hidden message was the only one this device held.
    // The tile renders from the stored pointer rather than a live query, so
    // leaving it would preview the hidden message beside an empty thread.
    ChatsSvc.clearChatLatestMessage(tag);
  }

  /// Toggle bookmark status on a message
  /// Updates DB and MessageState
  void toggleBookmark(Message message) {
    unawaited(message.setBookmark(!message.isBookmarked));

    // Update MessageState if it exists
    final messageState = getMessageStateIfExists(message.guid!);
    messageState?.updateIsBookmarkedInternal(message.isBookmarked);
  }

  /// Edits the text of [partIndex] on [message] and updates the UI reactively.
  ///
  /// [MessageState] is optional — the edit is attempted regardless of whether
  /// one exists. If it does exist, the UI is updated optimistically before the
  /// request and reverted on failure. The state is re-fetched after the async
  /// gap because it may have been disposed while the request was in flight.
  ///
  /// Flow:
  ///   1. Preview plain text only, never the timestamp or mention attributes.
  ///   2. Call the edit API.
  ///   3. On success: route the server's authoritative response through
  ///      [IncomingMsgHandler] so [updateMessage] patches the [MessageState]
  ///      with the real [messageSummaryInfo] (edit history, etc.) and persists
  ///      to the DB.
  ///   4. On failure: return a reason and roll back only a still-owned preview.
  Future<String?> editMessage(
    Message message,
    int partIndex,
    String newText, {
    List<Run> editRuns = const [],
    MentionEditSession? mentionSession,
  }) async {
    final messageGuid = message.guid;
    if (messageGuid == null) return 'This message has no server ID.';

    // --- Optional optimistic update (state may not exist) ---
    final state = getMessageStateIfExists(messageGuid);
    final currentPart = state?.parts.firstWhereOrNull((p) => p.part == partIndex);
    final hasConfirmedRuns = editRuns.any((run) => run.hasMention);
    // Rich edits wait for authoritative readback rather than repainting only
    // the text while leaving the old mention ranges in the bubble.
    final preState = hasConfirmedRuns || (currentPart?.mentions.isNotEmpty ?? false) ? null : state;
    final optimisticPart = preState == null ? null : currentPart;
    final originalText = optimisticPart?.text;
    final originalRevision = preState?.message.dateEdited;
    if (preState != null) {
      if (optimisticPart != null) {
        // Preview the text only. A local clock value must not participate in
        // reconciliation of authoritative edit revisions.
        optimisticPart.text = newText;
        preState.parts.refresh();
      }

      // Clear any stale edit error from a previous attempt.
      preState.updateErrorInternal(0);
      preState.updateErrorMessageInternal(null);
    }

    try {
      final response = await HttpSvc.message.edit(
        messageGuid,
        newText,
        "Edited to: '$newText'",
        partIndex: partIndex,
        editRuns: editRuns,
        mentionSession: mentionSession,
      );
      // response is always HTTP 200 here — returnSuccessOrError converts
      // non-200 into Future.error, which is caught below.
      final updatedMessage = Message.fromMap(response.data['data']);
      IncomingMsgHandler.handle(
        IncomingPayload(
          type: MessageEventType.updatedMessage,
          source: MessageSource.apiResponse,
          chat: chat,
          message: updatedMessage,
        ),
      );
      return null;
    } catch (ex, stack) {
      Logger.error("Failed to edit message $messageGuid", error: ex, trace: stack, tag: "MessagesService");

      final response = ex is DioException
          ? ex.response
          : ex is Response
          ? ex
          : null;
      final body = response?.data;
      final serverError = body is Map ? body['error'] : null;
      final serverReason = serverError is Map ? serverError['message'] : null;
      final String reason;
      if (hasConfirmedRuns) {
        final code = response?.statusCode;
        if (code == 404 || code == 405 || code == 501) {
          reason = 'Editing mentions is unavailable on the connected server.';
        } else if (serverReason is String && serverReason.isNotEmpty) {
          reason = serverReason;
        } else {
          reason = 'Could not confirm the mention edit. Check the message before trying again.';
        }
      } else {
        reason = serverReason is String
            ? serverReason
            : response == null
            ? ex.toString()
            : 'Server returned ${response.statusCode}';
      }

      // Only roll back the preview this request still owns. A replacement
      // state, newer revision, or changed part may have arrived in flight.
      final postState = getMessageStateIfExists(messageGuid);
      if (postState != null && identical(postState, preState) && postState.message.dateEdited == originalRevision) {
        if (optimisticPart != null) {
          if (!postState.parts.any((part) => identical(part, optimisticPart)) || optimisticPart.text != newText)
            return reason;
          optimisticPart.text = originalText;
          postState.parts.refresh();
        }

        postState.updateErrorInternal(ClientMessageError.editFailed.code); //
        postState.updateErrorMessageInternal("Failed to edit message: $reason");
      }
      return reason;
    }
  }

  /// Unsends (retracts) [partIndex] on [message] and updates the UI reactively.
  ///
  /// [MessageState] is optional — the unsend is attempted regardless of whether
  /// one exists. If it does exist, the UI is updated optimistically before the
  /// request and reverted on failure. The state is re-fetched after the async
  /// gap because it may have been disposed while the request was in flight.
  ///
  /// Flow:
  ///   1. If [MessageState] exists: optimistically mark the part as unsent and
  ///      set [dateEdited] to now.
  ///   2. Call the unsend API.
  ///   3. On success: route the server's authoritative response through
  ///      [IncomingMsgHandler], then force-rebuild parts so [retractedParts] /
  ///      [isFullyUnsent] / [isPartiallyUnsent] reflect the true server state.
  ///   4. On failure: if [MessageState] still exists, revert the optimistic
  ///      changes and set [ClientMessageError.unsendFailed] (10007).
  Future<void> unsendMessage(Message message, int partIndex) async {
    final messageGuid = message.guid;
    if (messageGuid == null) return;

    // --- Optional optimistic update (state may not exist) ---
    final preState = getMessageStateIfExists(messageGuid);
    final partIdx = preState?.parts.indexWhere((p) => p.part == partIndex) ?? -1;
    final DateTime? originalDateEdited = preState?.dateEdited.value;
    final bool originalIsUnsent = partIdx >= 0 ? (preState!.parts[partIdx].isUnsent) : false;
    if (preState != null) {
      if (partIdx >= 0) {
        preState.parts[partIdx].isUnsent = true;
        preState.parts.refresh();
      }

      preState.updateDateEditedInternal(DateTime.now().toUtc());

      // Clear any stale error from a previous attempt.
      preState.updateErrorInternal(0);
      preState.updateErrorMessageInternal(null);
    }

    try {
      final response = await HttpSvc.message.unsend(messageGuid, partIndex: partIndex);
      final updatedMessage = Message.fromMap(response.data['data']);
      // Await the handler — it processes on an async FIFO queue, so firing and
      // forgetting would let the buildMessageParts below run against a message
      // whose messageSummaryInfo hasn't been updated yet, wiping the optimistic
      // unsent flag and briefly showing the message again. Awaiting lets
      // updateMessage() rebuild parts once with the authoritative server state.
      await IncomingMsgHandler.handle(
        IncomingPayload(
          type: MessageEventType.updatedMessage,
          source: MessageSource.apiResponse,
          chat: chat,
          message: updatedMessage,
        ),
      );

      // Re-fetch state and force-rebuild parts so reactive getters (isFullyUnsent,
      // isPartiallyUnsent, retractedParts) reflect the server response.
      final postSuccessState = getMessageStateIfExists(messageGuid);
      postSuccessState?.buildMessageParts(force: true);
    } catch (ex, stack) {
      Logger.error("Failed to unsend message $messageGuid", error: ex, trace: stack, tag: "MessagesService");

      // Re-fetch state — it may have been disposed while the request was in flight.
      final postState = getMessageStateIfExists(messageGuid);
      if (postState != null) {
        // Revert the optimistic changes.
        if (partIdx >= 0) {
          postState.parts[partIdx].isUnsent = originalIsUnsent;
          postState.parts.refresh();
        }
        postState.updateDateEditedInternal(originalDateEdited);

        // Derive a human-readable reason from the caught value.
        final String reason;
        if (ex is Response) {
          final serverMsg = ex.data?['error']?['message'] as String?;
          reason = serverMsg ?? "Server returned ${ex.statusCode}";
        } else {
          reason = ex.toString();
        }

        postState.updateErrorInternal(ClientMessageError.unsendFailed.code);
        postState.updateErrorMessageInternal("Failed to unsend message: $reason");
      }
    }
  }

  /// Where the next older page of this chat starts; null until the newest
  /// page loaded. Reset with the struct.
  MessagePageCursor? _olderCursor;

  // The server counts raw native rows, including records hidden from the local
  // timeline. Never derive its position from the number of mounted messages.
  // Start at zero because local cache size does not prove a contiguous server
  // prefix; already-cached pages are idempotent and still advance this cursor.
  int _serverHistoryOffset = 0;
  bool _historicalWindow = false;

  /// Existing page cursor, exposed read-only for tests and targeted diagnostics.
  MessagePageCursor? get olderCursor => _olderCursor;

  /// Reads the next older page of the chat from the store into [struct] and
  /// advances the cursor (the newest page the first time, and after [close]).
  /// Returns the page, newest first.
  @visibleForTesting
  Future<List<Message>> loadOlderPage({int limit = 25, int? recoveryGeneration}) =>
      PerformanceDiagnostics.instance.measure(PerformanceOperation.historyLocal,
        () => _loadOlderPageMeasured(limit: limit, recoveryGeneration: recoveryGeneration));

  Future<List<Message>> _loadOlderPageMeasured({int limit = 25, int? recoveryGeneration}) async {
    final after = _olderCursor;
    final generation = recoveryGeneration ?? _recoveryGeneration;
    final page = await Chat.getOlderMessagesAsync(chat, after: after, limit: limit);
    if (generation != _recoveryGeneration) return const <Message>[];
    final messages = await _reconcileLoadedSends(page.messages, generation);
    if (generation != _recoveryGeneration) return const <Message>[];
    _olderCursor = page.next ?? _olderCursor;
    struct.addMessages(messages);
    return messages;
  }

  /// Reads [limit] messages either side of [around] into [struct] and points the
  /// cursor below them, so scrolling up continues from the oldest. Returns them
  /// with [around], newest first.
  @visibleForTesting
  Future<List<Message>> loadAroundPage(Message around, {int limit = 25, int? recoveryGeneration}) async {
    final generation = recoveryGeneration ?? _recoveryGeneration;
    final page = await Chat.getMessagesAroundAsync(chat, around, limit: limit);
    if (generation != _recoveryGeneration) return const <Message>[];
    final messages = await _reconcileLoadedSends(page.messages, generation);
    if (generation != _recoveryGeneration) return const <Message>[];
    _historicalWindow = true;
    _serverHistoryOffset = 0;
    _olderCursor = page.next ?? _olderCursor;
    struct.addMessages(messages);
    return messages;
  }

  /// Loads the next older page of the chat (the newest page the first time,
  /// and after [close]/[reload]). Returns whether local rows or a nonempty raw
  /// server page were consumed. Only an empty server page establishes exhaustion.
  Future<bool> loadChunk(ConversationViewController controller, {int limit = 25}) =>
      PerformanceDiagnostics.instance.measure(PerformanceOperation.historyChunk, () => _loadChunkMeasured(controller, limit: limit));

  Future<bool> _loadChunkMeasured(ConversationViewController controller, {int limit = 25}) async {
    final generation = _recoveryGeneration;
    List<Message> _messages = [];
    final offset = _serverHistoryOffset;
    int? nextServerOffset;
    var consumedServerRows = false;

    try {
      Logger.debug("[loadChunk] Starting to load messages (offset: $offset, limit: $limit)", tag: "MessageReactivity");

      _messages = await loadOlderPage(limit: limit, recoveryGeneration: generation);
      // Recovery owns the refreshed cache. Do not replay a pre-recovery chunk,
      // including its second acceptance and MessageState construction below.
      if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
      // Reactions come with the page; a message already on screen takes them over.
      for (final m in _messages) {
        messageStates[m.guid]?.updateAssociatedMessagesInternal(m.associatedMessages);
      }

      Logger.debug("[loadChunk] Loaded ${_messages.length} messages from local DB");
      if (_messages.isEmpty) {
        // get from server and save
        final fromServer = await ChatsSvc.getMessages(chat.guid, offset: offset, limit: limit);
        if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
        final rawMessages = fromServer.cast<Map<String, dynamic>>();
        nextServerOffset = offset + rawMessages.length;
        consumedServerRows = rawMessages.isNotEmpty;
        final syncResult = await SyncInterface.bulkSyncData(chatData: chat.toMap(), messagesData: rawMessages);
        if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
        if (!kIsWeb) {
          // Persistence is complete. Read the authoritative local page so
          // visibility, thread ownership and chronology are identical for cached
          // and fetched history. Raw sync output also contains hidden records
          // and rows already ahead of our local cursor.
          _messages = await loadOlderPage(limit: limit, recoveryGeneration: generation);
          if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;

          // Sync the chat's latestMessage into ChatState after the server fetch.
          // Guards:
          // 1. offset == 0: only the first (newest) page should affect latestMessage.
          //    Loading older pages must never overwrite a newer latest.
          // 2. Use ChatState.latestMessage.value (the Rxn<Message>) for the comparison,
          //    NOT chat.latestMessage.  The Chat.latestMessage getter falls back to
          //    dbLatestMessage when _latestMessage is null, which queries the DB — and at
          //    this point the DB now contains the just-bulk-added old messages, so that
          //    query returns a stale old date and defeats the freshness check entirely.
          if (offset == 0) {
            for (final updatedChat in syncResult.chats) {
              final state = ChatsSvc.getChatState(updatedChat.guid);
              if (state != null && updatedChat.dbLatestMessage.target?.dateCreated != null) {
                final currentDate = state.latestMessage.value?.dateCreated;
                final hasRealCurrent = currentDate != null && currentDate.millisecondsSinceEpoch > 0;
                final latestMsg = updatedChat.dbLatestMessage.target;
                if (latestMsg != null &&
                    (!hasRealCurrent ||
                        (latestMsg.dateCreated != null && latestMsg.dateCreated!.isAfter(currentDate) == true))) {
                  ChatsSvc.updateChatLatestMessage(updatedChat.guid, latestMsg);
                }
              }
            }
          }
        } else {
          final reactions = syncResult.messages.where((e) => e.associatedMessageGuid != null);
          for (Message m in reactions) {
            final associatedMessage = syncResult.messages.firstWhereOrNull(
              (element) => element.guid == m.associatedMessageGuid,
            );
            associatedMessage?.associatedMessages.add(m);
          }
          _messages = syncResult.messages;
        }
      }
    } catch (e, s) {
      return Future.error(e, s);
    }

    if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
    _messages = await _reconcileLoadedSends(_messages, generation);
    if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
    struct.addMessages(_messages);

    // Create MessageStates for all loaded messages
    _ensureMessageStates(_messages);
    Logger.debug("[loadChunk] Created MessageStates for ${_messages.length} messages", tag: "MessageState");

    // Compute initial delivered indicator ownership after messages are loaded.
    _recomputeDeliveredIndicators();

    await _hydrateReplyParents(_messages, generation, controller: controller);
    if (generation != _recoveryGeneration) return struct.messages.isNotEmpty;
    for (final message in _messages) {
      _notifyRepliesTo(message.guid!);
    }

    // this indicates an audio message was kept by the recipient
    // run this every time more messages are loaded just in case
    for (Message m in struct.messages.where((e) => e.itemType == 5 && e.subject != null)) {
      final otherMessage = struct.getMessage(m.subject!);
      if (otherMessage != null) {
        final otherMwc = getMessageStateIfExists(m.subject!) ?? getOrCreateState(otherMessage);
        otherMwc.audioWasKept.value = m.dateCreated;
      }
    }

    // Publish progress only after persistence and acceptance succeed, and only
    // for this generation. Failed requests retry the same server position.
    if (nextServerOffset != null) _serverHistoryOffset = nextServerOffset;
    messagesLoaded = true;
    return _messages.isNotEmpty || consumedServerRows;
  }

  Future<void> loadSearchChunk(Message around, SearchMethod method) async {
    final generation = _recoveryGeneration;
    List<Message> _messages = [];
    if (method == SearchMethod.local) {
      _messages = await loadAroundPage(around, recoveryGeneration: generation);
      if (generation != _recoveryGeneration) return;
      // Create MessageStates for loaded messages
      _ensureMessageStates(_messages);
    } else {
      final beforeResponse = await ChatsSvc.getMessages(
        chat.guid,
        limit: 25,
        before: around.dateCreated!.millisecondsSinceEpoch,
      );
      if (generation != _recoveryGeneration) return;
      final afterResponse = await ChatsSvc.getMessages(
        chat.guid,
        limit: 25,
        sort: "ASC",
        after: around.dateCreated!.millisecondsSinceEpoch,
      );
      if (generation != _recoveryGeneration) return;
      beforeResponse.addAll(afterResponse);
      _messages = beforeResponse.map((e) => Message.fromMap(e)).toList();
      _messages.sort(Message.sort);
      _messages = await _reconcileLoadedSends(_messages, generation);
      if (generation != _recoveryGeneration) return;
      struct.addMessages(_messages);
      // Create MessageStates for loaded messages
      _ensureMessageStates(_messages);
    }
    if (generation != _recoveryGeneration) return;
    _recomputeDeliveredIndicators();
  }

  static Future<List<dynamic>> getMessages({
    bool withChats = false,
    bool withAttachments = false,
    bool withHandles = false,
    bool withChatParticipants = false,
    List<dynamic> where = const [],
    String sort = "DESC",
    int? before,
    int? after,
    String? chatGuid,
    int offset = 0,
    int limit = 100,
  }) async {
    Completer<List<dynamic>> completer = Completer();
    final withQuery = <String>["attributedBody", "messageSummaryInfo", "payloadData"];
    if (withChats) withQuery.add("chat");
    if (withAttachments) withQuery.add("attachment");
    if (withHandles) withQuery.add("handle");
    if (withChatParticipants) withQuery.add("chat.participants");
    withQuery.add("attachment.metadata");

    HttpSvc.message
        .query(
          withQuery: withQuery,
          where: where,
          sort: sort,
          before: before,
          after: after,
          chatGuid: chatGuid,
          offset: offset,
          limit: limit,
        )
        .then((response) {
          if (!completer.isCompleted) completer.complete(response.data["data"]);
        })
        .catchError((err) {
          late final dynamic error;
          if (err is Response) {
            error = err.data["error"]["message"];
          } else {
            error = err?.toString();
          }
          if (!completer.isCompleted) completer.completeError(error ?? "");
        });

    return completer.future;
  }
}
