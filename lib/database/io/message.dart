import 'package:bluebubbles/database/store/message_local_patch.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/backend/interfaces/message_interface.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Condition;
// (needed when generating objectbox model code)
// ignore: unnecessary_import
import 'package:bluebubbles/database/io/relations.dart' show Rel, RelList;

/// Whether a saved message's sender should be set to [resolved].
///
/// A message with no sender takes whatever was resolved. One that has a sender
/// only changes it to a different handle the server named in the payload
/// ([fromPayload]): a sender saved through a stale ROWID is then corrected on
/// re-sync, while a ROWID-only lookup never overrides an existing sender.
bool shouldLinkSender({required Handle? linked, required Handle? resolved, required bool fromPayload}) {
  if (resolved == null) return false;
  if (linked == null) return true;
  return fromPayload && linked.uniqueAddressAndService != resolved.uniqueAddressAndService;
}

class Message {
  int? id;
  int? originalROWID;

  String? guid;

  int? handleId;
  int? otherHandle;
  String? text;
  String? subject;
  String? country;

  /// The service Messages sent this message over (iMessage, SMS or RCS).
  String? service;

  DateTime? dateCreated;

  bool? isFromMe;
  // Data detector results
  bool? hasDdResults;
  DateTime? datePlayed;
  bool hasEffectPlayed;
  int? itemType;
  String? groupTitle;
  int? groupActionType;
  String? balloonBundleId;

  /// The message this reaction or reply belongs to. Indexed: every chat page looks up its
  /// messages' reactions by it, which otherwise reads every message on the phone.
  String? associatedMessageGuid;
  int? associatedMessagePart;
  String? associatedMessageType;
  String? expressiveSendStyleId;
  Handle? handle;
  bool hasAttachments;
  bool hasReactions;

  // Phase 1: Add ToOne relationship for Handle
  // This will eventually replace the embedded Handle object above
  final handleRelation = Rel<Handle>();
  DateTime? dateDeleted;
  Map<String, dynamic>? metadata;
  String? threadOriginatorGuid;
  // The Apple chat (exact guid) this message came through; a thread can hold
  // several, and sends go back through one of them.
  String? appleChatGuid;
  String? threadOriginatorPart;

  List<Message> associatedMessages = [];

  /// The message a reaction points at ([associatedMessageGuid]), filled by the
  /// repository with the other relations; its preview text reads this.
  final reactionTarget = Rel<Message>();

  /// The handle [otherHandle] names (the person added or removed), filled by
  /// the repository with its contacts.
  final otherParticipant = Rel<Handle>();
  bool? bigEmoji;
  List<AttributedBody> attributedBody;
  List<MessageSummaryInfo> messageSummaryInfo;
  PayloadData? payloadData;
  bool hasApplePayloadData;
  bool wasDeliveredQuietly;
  bool didNotifyRecipient;
  bool isBookmarked;

  final RxInt _error = RxInt(0);
  int get error => _error.value;
  set error(int i) => _error.value = i;

  /// Human-readable description of the send error. Populated by the client
  /// for client-side failures and by [serverErrorMessage] for server-side ones.
  String? errorMessage;

  /// Apple send evidence; null means the server did not supply it.
  bool? isSent;

  bool get isSendUnconfirmed => error == ClientMessageError.confirmationUnavailable.code;

  MessageSendStatus get sendStatus {
    if (isFromMe != true) return MessageSendStatus.received;
    if (dateRead != null) return MessageSendStatus.read;
    if (isDelivered) return MessageSendStatus.delivered;
    if (isSendUnconfirmed) return MessageSendStatus.unknown;
    if (error != 0) return MessageSendStatus.failed;
    if (isSent == true) return MessageSendStatus.sent;
    if (isSent == false || (guid?.startsWith("temp") ?? false)) return MessageSendStatus.pending;
    return MessageSendStatus.unknown;
  }

  bool get hasSendSuccess => const [MessageSendStatus.sent, MessageSendStatus.delivered, MessageSendStatus.read].contains(sendStatus);

  final Rxn<DateTime> _dateRead = Rxn<DateTime>();
  DateTime? get dateRead => _dateRead.value;
  set dateRead(DateTime? d) => _dateRead.value = d;

  final Rxn<DateTime> _dateDelivered = Rxn<DateTime>();
  DateTime? get dateDelivered => _dateDelivered.value;
  set dateDelivered(DateTime? d) => _dateDelivered.value = d;

  final RxBool _isDelivered = RxBool(false);
  bool get isDelivered => (dateDelivered != null) ? true : _isDelivered.value;
  set isDelivered(bool b) => _isDelivered.value = b;

  final Rxn<DateTime> _dateEdited = Rxn<DateTime>();
  DateTime? get dateEdited => _dateEdited.value;
  set dateEdited(DateTime? d) => _dateEdited.value = d;

  /// Parts that have been unsent/retracted, as reported by [messageSummaryInfo].
  List<int> get retractedParts => messageSummaryInfo.firstOrNull?.retractedParts ?? [];

  /// True when this message has at least one retracted part.
  bool get hasUnsentParts => dateEdited != null && retractedParts.isNotEmpty;

  final dbAttachments = RelList<Attachment>();

  final chat = Rel<Chat>();

  String? get dbAttributedBody => jsonEncode(attributedBody.map((e) => e.toMap()).toList());
  set dbAttributedBody(String? json) => attributedBody =
      json == null ? <AttributedBody>[] : (jsonDecode(json) as List).map((e) => AttributedBody.fromMap(e)).toList();

  String? get dbMessageSummaryInfo => jsonEncode(messageSummaryInfo.map((e) => e.toJson()).toList());
  set dbMessageSummaryInfo(String? json) => messageSummaryInfo = json == null
      ? <MessageSummaryInfo>[]
      : (jsonDecode(json) as List).map((e) => MessageSummaryInfo.fromJson(e)).toList();

  String? get dbPayloadData => payloadData == null ? null : jsonEncode(payloadData!.toJson());
  set dbPayloadData(String? json) => payloadData = json == null ? null : PayloadData.fromJson(jsonDecode(json));

  String? get dbMetadata => metadata == null ? null : jsonEncode(metadata);
  set dbMetadata(String? json) => metadata = json == null ? null : jsonDecode(json) as Map<String, dynamic>;

  bool get isKeptAudio => itemType == 5 && subject != null;

  // It's outgoing from this device is the guid starts with "temp" and isFromMe is true.
  // A temp GUID is only assigned to outgoing messages before they are sent to the server.
  /// Local temporary-row ownership for insertion/flight animation, not send success.
  bool get isSending => isFromMe == true && guid != null && guid!.startsWith("temp");

  bool get isSticker => associatedMessageType == "sticker" && associatedMessageGuid != null;

  bool get isNameChange => itemType == 2;

  bool get isGroupPhotoEvent => itemType == 3 && (groupActionType ?? 0) > 0;

  bool get isGroupPhotoChanged => itemType == 3 && groupActionType == 1;

  bool get isGroupPhotoRemoved => itemType == 3 && groupActionType == 2;

  /// Apple's silent current-photo state row. It carries the image used to
  /// maintain the chat icon, but is not a person changing or removing it.
  bool get isGroupPhotoState => itemType == 3 && groupActionType == 3;

  /// Whether this row belongs on user-facing message surfaces.
  bool get isTranscriptVisible => !isGroupPhotoState;

  bool get isReply => threadOriginatorGuid != null;

  Message({
    this.id,
    this.originalROWID,
    this.guid,
    this.handleId,
    this.otherHandle,
    this.text,
    this.subject,
    this.country,
    this.service,
    int? error,
    this.errorMessage,
    this.isSent,
    this.dateCreated,
    DateTime? dateRead,
    DateTime? dateDelivered,
    bool? isDelievered,
    this.isFromMe = true,
    this.hasDdResults = false,
    this.datePlayed,
    this.hasEffectPlayed = false,
    this.itemType = 0,
    this.groupTitle,
    this.groupActionType = 0,
    this.balloonBundleId,
    this.associatedMessageGuid,
    this.associatedMessagePart,
    this.associatedMessageType,
    this.expressiveSendStyleId,
    this.handle,
    this.hasAttachments = false,
    this.hasReactions = false,
    this.associatedMessages = const [],
    this.dateDeleted,
    this.metadata,
    this.threadOriginatorGuid,
    this.appleChatGuid,
    this.threadOriginatorPart,
    this.attributedBody = const [],
    this.messageSummaryInfo = const [],
    this.payloadData,
    this.hasApplePayloadData = false,
    DateTime? dateEdited,
    this.wasDeliveredQuietly = false,
    this.didNotifyRecipient = false,
    this.isBookmarked = false,
  }) {
    if (error != null) _error.value = error;
    if (dateRead != null) _dateRead.value = dateRead;
    if (dateDelivered != null) _dateDelivered.value = dateDelivered;
    if (dateEdited != null) _dateEdited.value = dateEdited;
    if (isDelievered != null) _isDelivered.value = isDelievered;
    if (associatedMessages.isEmpty) associatedMessages = [];
    if (attributedBody.isEmpty) attributedBody = [];
    if (messageSummaryInfo.isEmpty) messageSummaryInfo = [];
  }

  factory Message.fromMap(Map<String, dynamic> json) {
    List<AttributedBody> attributedBody = [];
    if (json["attributedBody"] != null) {
      if (json['attributedBody'] is Map) {
        json['attributedBody'] = [json['attributedBody']!.cast<String, Object>()];
      }
      try {
        attributedBody =
            (json['attributedBody'] as List).map((a) => AttributedBody.fromMap(a!.cast<String, Object>())).toList();
      } catch (e, stack) {
        Logger.error('Failed to parse attributed body!', error: e, trace: stack);
      }
    }

    Map<String, dynamic> metadata = {};
    if (!isNullOrEmpty(json["metadata"])) {
      if (json["metadata"] is String) {
        try {
          metadata = jsonDecode(json["metadata"]);
        } catch (_) {}
      } else {
        metadata = json["metadata"]?.cast<String, Object>();
      }
    }

    List<MessageSummaryInfo> msi = [];
    try {
      msi = (json['messageSummaryInfo'] as List? ?? [])
          .map((e) => MessageSummaryInfo.fromJson(e!.cast<String, Object>()))
          .toList();
    } catch (e, stack) {
      Logger.error('Failed to parse summary info!', error: e, trace: stack);
    }

    PayloadData? payloadData;
    try {
      payloadData = json['payloadData'] == null ? null : PayloadData.fromJson(json['payloadData']);
    } catch (e, s) {
      Logger.error('Failed to parse payload data!', error: e, trace: s);
    }

    return Message(
      id: json["ROWID"] ?? json['id'],
      originalROWID: json["originalROWID"],
      guid: json["guid"],
      handleId: json["handleId"] ?? 0,
      otherHandle: json["otherHandle"],
      text: sanitizeString(attributedBody.firstOrNull?.string ?? json["text"]),
      subject: json["subject"],
      country: json["country"],
      service: json["service"],
      error: json["error"] ?? json["_error"] ?? 0,
      errorMessage: json['errorMessage'] as String?,
      dateCreated: parseDate(json["dateCreated"]),
      dateRead: parseDate(json["dateRead"]),
      dateDelivered: parseDate(json["dateDelivered"]),
      isSent: json["isSent"] as bool?,
      isDelievered: json["isDelivered"] ?? false,
      isFromMe: json['isFromMe'] == true,
      hasDdResults: json['hasDdResults'] == true,
      datePlayed: parseDate(json["datePlayed"]),
      itemType: json["itemType"],
      groupTitle: json["groupTitle"],
      groupActionType: json["groupActionType"] ?? 0,
      balloonBundleId: json["balloonBundleId"],
      associatedMessageGuid: json["associatedMessageGuid"]?.toString().replaceAll("bp:", "").split("/").last,
      associatedMessagePart: json["associatedMessagePart"] ??
          int.tryParse(json["associatedMessageGuid"].toString().replaceAll("p:", "").split("/").first),
      associatedMessageType: (json["associatedMessageEmoji"] != null && json["associatedMessageEmoji"].toString().isNotEmpty)
          ? (json["associatedMessageType"] == "3006" || json["associatedMessageType"] == "-emoji"
              ? "-${json["associatedMessageEmoji"]}"
              : json["associatedMessageEmoji"])
          : json["associatedMessageType"],
      expressiveSendStyleId: json["expressiveSendStyleId"],
      handle: json['handle'] != null ? Handle.fromMap(json['handle']!.cast<String, Object>()) : null,
      hasAttachments: (json['attachments'] as List? ?? []).isNotEmpty || json['hasAttachments'] == true,
      hasReactions: json['hasReactions'] == true,
      dateDeleted: parseDate(json["dateDeleted"]),
      metadata: metadata is String ? null : metadata,
      threadOriginatorGuid: json['threadOriginatorGuid'],
      appleChatGuid: json['appleChatGuid'] ?? _firstChatGuid(json['chats']),
      threadOriginatorPart: json['threadOriginatorPart'],
      attributedBody: attributedBody,
      messageSummaryInfo: msi,
      payloadData: payloadData,
      hasApplePayloadData: json['hasApplePayloadData'] == true || payloadData != null,
      dateEdited: parseDate(json["dateEdited"]),
      wasDeliveredQuietly: json['wasDeliveredQuietly'] ?? false,
      didNotifyRecipient: json['didNotifyRecipient'] ?? false,
      isBookmarked: json['isBookmarked'] ?? false,
    );
  }

  Future<Message> saveAsync({Chat? chat, bool updateIsBookmarked = false}) async {
    if (kIsWeb) return this;

    final result = await MessageInterface.saveMessageAsync(
      messageData: toMap(),
      chatData: chat?.toMap(),
      updateIsBookmarked: updateIsBookmarked,
    );

    if (result != null) {
      id = result.id;
    }
    return this;
  }

  /// Replace a temp message with the message from the server
  static Future<Message> replaceMessage(String? oldGuid, Message newMessage) async {
    if (kIsWeb) throw Exception("Web does not support replacing messages!");

    return await MessageInterface.replaceMessage(
      oldGuid: oldGuid,
      newMessageData: newMessage.toMap(),
    );
  }

  Message setPlayedDate({DateTime? timestamp}) {
    datePlayed = timestamp ?? DateTime.now().toUtc();
    if (!kIsWeb && guid != null) {
      unawaited(MessageInterface.patchLocalMessage(guid!, MessageLocalPatch.played(datePlayed)));
    }
    return this;
  }

  Future<void> setBookmark(bool value) async {
    isBookmarked = value;
    if (!kIsWeb && guid != null) {
      await MessageInterface.patchLocalMessage(guid!, MessageLocalPatch.bookmark(value));
    }
  }

  Message setEffectPlayed() {
    hasEffectPlayed = true;
    if (!kIsWeb && guid != null) {
      unawaited(MessageInterface.patchLocalMessage(guid!, const MessageLocalPatch.effectPlayed()));
    }
    return this;
  }

  /// Fetch reactions
  Future<Message> fetchAssociatedMessages({MessagesService? service, bool shouldRefresh = false}) async {
    if (kIsWeb) return this;

    final result = await MessageInterface.fetchAssociatedMessagesAsync(
      messageGuid: guid!,
      messageId: id,
      threadOriginatorGuid: threadOriginatorGuid,
    );

    final associatedMessagesData = (result['associatedMessages'] as List).cast<Map<String, dynamic>>();
    associatedMessages = associatedMessagesData.map((e) => Message.fromMap(e)).toList();

    // Check if we need to add the thread originator from the service's struct
    if (threadOriginatorGuid != null) {
      final existing = service?.struct.getMessage(threadOriginatorGuid!);
      if (existing != null && !associatedMessages.any((m) => m.guid == threadOriginatorGuid)) {
        associatedMessages.add(existing);
      } else if (existing == null && associatedMessages.any((m) => m.guid == threadOriginatorGuid)) {
        final threadOriginator = associatedMessages.firstWhere((m) => m.guid == threadOriginatorGuid);
        service?.struct.addThreadOriginator(threadOriginator);
      }
    }

    return this;
  }

  Handle? getHandle() {
    // Phase 2: Prefer ToOne relationship if available
    if (handleRelation.target != null) return handleRelation.target;

    return handle;
  }

  static Future<Message?> findOneAsync({String? guid, String? associatedMessageGuid}) async {
    if (kIsWeb) return null;

    final result = await MessageInterface.findOneAsync(
      guid: guid,
      associatedMessageGuid: associatedMessageGuid,
    );

    return result;
  }

  /// Delete a message and remove all instances of that message in the DB
  static Future<void> delete(String guid) async {
    if (kIsWeb) return;
    await MessageInterface.deleteMessage(guid: guid);
  }

  static Future<void> softDelete(String guid) async {
    if (kIsWeb) return;
    await MessageInterface.softDeleteMessage(guid: guid);
  }

  /// Un-hides a message Apple moved back out of Recently Deleted.
  static Future<void> restore(String guid) async {
    if (kIsWeb) return;
    await MessageInterface.restoreMessage(guid: guid);
  }

  /// Re-links messages whose `handleId` (the sender's server-side ROWID)
  /// matches [handleId] to [localHandleId]'s `handleRelation`. Used by the
  /// Developer Tools "Handle Auditing" remediation flow, after a handle's
  /// `originalROWID` is repaired, to re-attach any message that was left
  /// unlinked because the lookup failed when it was first saved. Returns the
  /// number of messages relinked.
  static Future<int> relinkMessagesToHandle({required int handleId, required int localHandleId}) async {
    if (kIsWeb) return 0;
    return await MessageInterface.relinkMessagesToHandle(handleId: handleId, localHandleId: localHandleId);
  }

  /// This is purely because some Macs incorrectly report the dateCreated time
  static int sort(Message a, Message b, {bool descending = true}) {
    late DateTime aDateToUse;

    if (a.dateDelivered == null) {
      aDateToUse = a.dateCreated!;
    } else {
      aDateToUse = a.dateCreated!.isBefore(a.dateDelivered!) ? a.dateCreated! : a.dateDelivered!;
    }

    late DateTime bDateToUse;
    if (b.dateDelivered == null) {
      bDateToUse = b.dateCreated!;
    } else {
      bDateToUse = b.dateCreated!.isBefore(b.dateDelivered!) ? b.dateCreated! : b.dateDelivered!;
    }

    // Equal times fall back to the id, so this order is exactly the SQLite paging
    // key (sort_at, id). A message not saved yet gets the next id: it sorts last.
    var result = aDateToUse.compareTo(bDateToUse);
    if (result == 0 && a.id != b.id) result = a.id == null ? 1 : (b.id == null ? -1 : a.id!.compareTo(b.id!));
    return descending ? -result : result;
  }

  String get fullText => sanitizeString([subject, text].where((e) => !isNullOrEmpty(e)).join("\n"));

  // first condition is for macOS < 11 and second condition is for macOS >= 11
  bool get isLegacyUrlPreview =>
      (balloonBundleId == "com.apple.messages.URLBalloonProvider" && hasDdResults!) ||
      ((hasDdResults! || isFromMe!) && _singleHttpUrl != null);

  // Preview only a whole HTTP(S) URL, not arbitrary URI schemes or prose.
  // Get's isURL rejects valid one-character hostname labels such as x.com.
  String? get _singleHttpUrl {
    final value = (text ?? '').trim();
    if (value.isEmpty || RegExp(r'\s').hasMatch(value)) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return value;
  }

  String? get url => _singleHttpUrl ??
      text?.replaceAll("\n", " ").split(" ").firstWhereOrNull((String e) => e.hasUrl);

  bool get isInteractive => balloonBundleId != null && !isLegacyUrlPreview;

  bool get isPhotoSlideshow => balloonBundleId?.split(":").last == 'com.apple.mobileslideshow.PhotosMessagesApp';

  String get interactiveText {
    String text = "";

    if (payloadData?.urlData != null && payloadData!.urlData!.isNotEmpty && payloadData?.urlData?.first.url != null) {
      final uri = Uri.parse(payloadData!.urlData!.first.url!);
      return "Website: ${payloadData!.urlData!.first.title} (${uri.host.replaceFirst('www.', '')})";
    }

    final temp =
        balloonBundleIdMap[balloonBundleId?.split(":").first] ?? (balloonBundleId?.split(":").first ?? "Unknown");
    if (temp is Map) {
      text = temp[balloonBundleId?.split(":").last] ?? ((balloonBundleId?.split(":").last ?? "Unknown"));
    } else {
      text = temp.toString();
    }
    return text;
  }

  String? get interactiveMediaPath {
    final extension = balloonBundleId!.contains("com.apple.Digital")
        ? ".mov"
        : balloonBundleId!.contains("com.apple.Handwriting")
            ? ".png"
            : null;
    return "${FilesystemSvc.messagesPath}/$guid/embedded-media/$balloonBundleId$extension";
  }

  bool get isGroupEvent => groupTitle != null || (itemType ?? 0) > 0 || (groupActionType ?? 0) > 0;

  /// Resolved sender name for the group event — prefers [handleRelation.target]
  /// over the transient [handle] field since ObjectBox hydrates the relation, not
  /// the transient field.
  String get groupEventText {
    final h = handle ?? handleRelation.target;
    final name = h?.displayName ?? (isFromMe! || handleRelation.target == null ? 'You' : 'Unknown');
    return buildGroupEventText(name);
  }

  /// Build the group-event description string with a pre-resolved [senderName].
  /// Call this from the UI with a reactive name (e.g. from [HandleState.displayName])
  /// so that contact-sync updates are reflected without rebuilding the whole tree.
  String buildGroupEventText(String senderName) {
    String text = "Unknown group event";
    final name = senderName;

    String? other = "someone";
    if (otherHandle != null && isParticipantEvent) {
      // Keep the "someone" fallback if the handle isn't loaded (or stored) yet.
      other = otherParticipant.target?.displayName ?? other;
    }

    if (itemType == 1) {
      if (groupActionType == 0) {
        text = "$name added $other to the conversation.";
      } else if (groupActionType == 1) {
        text = "$name removed $other from the conversation.";
      }
    } else if (itemType == 2) {
      if (groupTitle != null) {
        text = "$name named the conversation \"$groupTitle\".";
      } else {
        text = "$name removed the name from the conversation.";
      }
    } else if (itemType == 3) {
      if (groupActionType == null || groupActionType == 0) {
        text = "$name left the conversation.";
      } else if (groupActionType == 1) {
        text = "$name changed the group photo.";
      } else if (groupActionType == 2) {
        text = "$name removed the group photo.";
      }
    } else if (itemType == 4 && groupActionType == 0) {
      text = "$name shared ${name == "You" ? "your" : "their"} location.";
    } else if (itemType == 5) {
      text = "$name kept an audio message.";
    } else if (itemType == 6) {
      text = "$name started a FaceTime call.";
    }

    return text;
  }

  bool get isParticipantEvent =>
      isGroupEvent && ((itemType == 1 && [0, 1].contains(groupActionType)) || [2, 3].contains(itemType));

  /// The guid [reactionTarget] is stored by; null when this is not a reaction.
  String? get reactsToGuid => (associatedMessageGuid?.isEmpty ?? true) ? null : associatedMessageGuid;

  /// The server ROWID [otherParticipant] is stored by; null unless this event names a person.
  int? get participantRowId => isParticipantEvent ? otherHandle : null;

  bool get isBigEmoji => bigEmoji ?? MessageHelper.shouldShowBigEmoji(fullText);

  List<Attachment> get realAttachments => dbAttachments.where((e) => e.mimeType != null).toList();

  List<Attachment> get previewAttachments => dbAttachments.where((e) => e.mimeType == null).toList();

  List<Message> get reactions => associatedMessages
      .where((item) => ReactionTypes.checkReactionType(item.associatedMessageType))
      .toList();

  MessageStatusIndicator get indicatorToShow {
    if (sendStatus == MessageSendStatus.read) return MessageStatusIndicator.READ;
    if (sendStatus == MessageSendStatus.delivered) return MessageStatusIndicator.DELIVERED;
    if (sendStatus == MessageSendStatus.sent) return MessageStatusIndicator.SENT;
    return MessageStatusIndicator.NONE;
  }

  bool get hasAudioTranscript => attributedBody.any((i) => i.runs.any((e) => e.attributes?.audioTranscript != null));

  bool showTail(Message? newer) {
    // if there is no newer, or if the newer is a different sender
    if (newer == null || !sameSender(newer) || newer.isGroupEvent || (threadOriginatorGuid == null && newer.isReply)) return true;
    // if newer is over a minute newer
    return newer.dateCreated!.difference(dateCreated!).inMinutes.abs() > 1;
  }

  bool sameSender(Message? other) {
    return (isFromMe! && isFromMe == other?.isFromMe) ||
        (!isFromMe! && !(other?.isFromMe ?? true) && handleId == other?.handleId);
  }

  void generateTempGuid() {
    // The temp GUID owns local queue status; it is not Apple send evidence.
    // A retry must not inherit evidence from its previous attempt.
    isSent = null;
    guid = "temp-${randomString(8)}";
  }

  /// Find how many messages exist in the DB for a chat
  static int? countForChat(Chat? chat) {
    if (kIsWeb || chat == null || chat.id == null) return 0;
    return chat.messages.length;
  }

  /// Display-only projection used by ReplyHolder for a selected message part.
  /// Incoming snapshot reconciliation must use [merge], not this projection.
  Message mergeForPreview(Message otherMessage) {
    final partText = text;
    final partSubject = subject;
    Message.merge(this, otherMessage);
    text = partText;
    subject = partSubject;
    return this;
  }

  /// Get what shape the reply line should be
  LineType getLineType(Message? olderMessage, Message threadOriginator) {
    if (olderMessage?.threadOriginatorGuid != threadOriginatorGuid) olderMessage = threadOriginator;
    if (isFromMe! && (olderMessage?.isFromMe ?? false)) {
      return LineType.meToMe;
    } else if (!isFromMe! && (olderMessage?.isFromMe ?? false)) {
      return LineType.meToOther;
    } else if (isFromMe! && !(olderMessage?.isFromMe ?? false)) {
      return LineType.otherToMe;
    } else {
      return LineType.otherToOther;
    }
  }

  /// Get whether the reply line from the message should connect to the message below
  bool shouldConnectLower(Message? olderMessage, Message? newerMessage, Message threadOriginator) {
    // if theres no newer message or it isn't part of the thread, don't connect
    if (newerMessage == null || newerMessage.threadOriginatorGuid != threadOriginatorGuid) return false;
    // if the line is from me to other or from other to other, don't connect lower.
    // we only want lines ending at messages to me to connect downwards (this
    // helps simplify some things and prevent rendering mistakes)
    if (getLineType(olderMessage, threadOriginator) == LineType.meToOther ||
        getLineType(olderMessage, threadOriginator) == LineType.otherToOther) {
      return false;
    }
    // if the lower message isn't from me, then draw the connecting line
    // (if the message is from me, that message will draw a connecting line up
    // rather than this message drawing one downwards).
    return isFromMe != newerMessage.isFromMe;
  }

  int get normalizedThreadPart => threadOriginatorPart == null ? 0 : int.parse(threadOriginatorPart![0]);

  bool connectToUpper() => threadOriginatorGuid != null;

  bool showUpperMessage(Message olderMessage) {
    // find the part count of the older message
    final olderPartCount = chat.target?.guid != null
        ? maybeFindMessagesSvc(chat.target!.guid)?.getMessageStateIfExists(olderMessage.guid!)?.parts.length ?? 1
        : 1;
    // make sure the older message is none of the following:
    // 1) thread originator
    // 2) part of the thread with the same thread partIndex
    // OR
    // 1) It is the thread originator but the part is not the last part of the older message
    // 2) It is part of the thread but has multiple parts
    return (olderMessage.guid != threadOriginatorGuid &&
            (olderMessage.threadOriginatorGuid != threadOriginatorGuid ||
                olderMessage.normalizedThreadPart != normalizedThreadPart)) ||
        (olderMessage.guid == threadOriginatorGuid && normalizedThreadPart != olderPartCount - 1) ||
        (olderMessage.threadOriginatorGuid == threadOriginatorGuid && olderPartCount > 1);
  }

  bool connectToLower(Message newerMessage) {
    final thisPartCount = chat.target?.guid != null
        ? maybeFindMessagesSvc(chat.target!.guid)?.getMessageStateIfExists(guid!)?.parts.length ?? 1
        : 1;
    if (newerMessage.isFromMe != isFromMe) return false;
    if (newerMessage.normalizedThreadPart != thisPartCount - 1) return false;
    if (threadOriginatorGuid != null) {
      return newerMessage.threadOriginatorGuid == threadOriginatorGuid;
    } else {
      return newerMessage.threadOriginatorGuid == guid;
    }
  }

  /// Get whether the reply line from the message should connect to the message above
  bool shouldConnectUpper(Message? olderMessage, Message threadOriginator) {
    // if theres no older message, or it isn't a part of the thread (make sure
    // to check that it isn't actually an outlined bubble representing the
    // thread originator), don't connect
    if (olderMessage == null ||
        (olderMessage.threadOriginatorGuid != threadOriginatorGuid && !upperIsThreadOriginatorBubble(olderMessage))) {
      return false;
    }
    // if the older message is the outlined bubble, or the originator is from
    // someone else and the message is from me, then draw the connecting line
    // (the second condition might be redundant / unnecessary but I left it in
    // just in case)
    if (upperIsThreadOriginatorBubble(olderMessage) ||
        (!threadOriginator.isFromMe! && isFromMe!) ||
        getLineType(olderMessage, threadOriginator) == LineType.meToMe ||
        getLineType(olderMessage, threadOriginator) == LineType.otherToMe) {
      return true;
    }
    // if the upper message is from me, then draw the connecting line
    // (if the message is not from me, that message will draw a connecting line
    // down rather than this message drawing one upwards).
    return isFromMe == olderMessage.isFromMe;
  }

  /// Get whether the upper bubble is actually the thread originator as the
  /// outlined bubble
  bool upperIsThreadOriginatorBubble(Message? olderMessage) {
    return olderMessage?.threadOriginatorGuid != threadOriginatorGuid;
  }

  /// Calculate the size of the message bubble by calculating text size or
  /// attachment size
  Size getBubbleSize(BuildContext context,
      {double? maxWidthOverride, double? minHeightOverride, String? textOverride}) {
    // cache this value because the calculation can be expensive
    if (MessagesService.cachedBubbleSizes[guid!] != null) return MessagesService.cachedBubbleSizes[guid!]!;
    // if attachment, then grab width / height
    if (fullText.isEmpty && dbAttachments.isNotEmpty) {
      return Size(
          dbAttachments
              .map((e) => e.width)
              .fold(0, (p, e) => max(p, (e ?? NavigationSvc.width(context) / 2).toDouble()) + 28),
          dbAttachments
              .map((e) => e.height)
              .fold(0, (p, e) => max(p, (e ?? NavigationSvc.width(context) / 2).toDouble())));
    }
    // initialize constraints for text rendering
    final fontSizeFactor = isBigEmoji ? bigEmojiScaleFactor : 1.0;
    final constraints = BoxConstraints(
      maxWidth: maxWidthOverride ?? NavigationSvc.width(context) * MessageState.maxBubbleSizeFactor - 30,
      minHeight: minHeightOverride ?? Theme.of(context).textTheme.bodySmall!.fontSize! * fontSizeFactor,
    );
    final renderParagraph = RichText(
      text: TextSpan(
        text: textOverride ?? fullText,
        style: context.theme.textTheme.bodySmall!.apply(color: Colors.white, fontSizeFactor: fontSizeFactor),
      ),
    ).createRenderObject(context);
    // get the text size
    Size size = renderParagraph.getDryLayout(constraints);
    // if the text is shorter than the full width, add 28 to account for the
    // container margins
    if (size.height < context.theme.textTheme.bodySmall!.fontSize! * 2 * fontSizeFactor ||
        (subject != null && size.height < context.theme.textTheme.bodySmall!.fontSize! * 3 * fontSizeFactor)) {
      size = Size(size.width + 28, size.height);
    }
    // if we have a URL preview, extend to the full width
    if (isLegacyUrlPreview) {
      size = Size(NavigationSvc.width(context) * 2 / 3 - 30, size.height);
    }
    // if we have reactions, account for the extra height they add
    if (hasReactions) {
      size = Size(size.width, size.height + 25);
    }
    // add 16 to the height to account for container margins
    size = Size(size.width, size.height + 16);
    // cache the value
    MessagesService.cachedBubbleSizes[guid!] = size;
    return size;
  }

  /// Apply a qualified persisted receipt to an existing projection without merging any other fields.
  bool applyRefreshedSendStatus(Message persisted) {
    if (guid != persisted.guid ||
        id == null ||
        id != persisted.id ||
        chat.targetId == 0 ||
        chat.targetId != persisted.chat.targetId ||
        appleChatGuid != persisted.appleChatGuid ||
        dateDeleted != null ||
        associatedMessageGuid != null ||
        !isTranscriptVisible ||
        isFromMe != true ||
        !persisted.hasSendSuccess) {
      return false;
    }
    final evidence = Message(
      guid: persisted.guid,
      isFromMe: true,
      isSent: persisted.isSent,
      isDelievered: persisted.isDelivered,
      dateDelivered: persisted.dateDelivered,
      dateRead: persisted.dateRead,
    );
    _reconcileSendEvidence(this, evidence);
    isSent = evidence.isSent;
    isDelivered = evidence.isDelivered;
    dateDelivered = evidence.dateDelivered;
    dateRead = evidence.dateRead;
    return true;
  }

  static void _reconcileSendEvidence(Message stored, Message incoming) {
    final sameAttempt = incoming.guid == null || stored.guid == incoming.guid;
    if (sameAttempt) {
      final tempSentWithoutReceipt = incoming.isSendUnconfirmed &&
          (stored.guid?.startsWith('temp-') ?? false) && stored.isSent == true &&
          stored.error == 0 && !stored.isDelivered && stored.dateRead == null;
      final strongerStored = !tempSentWithoutReceipt && stored.hasNewerSendEvidenceThan(incoming);
      if (strongerStored) {
        incoming.isSent = stored.isSent;
        incoming.error = stored.error;
        incoming.errorMessage = stored.errorMessage;
      } else {
        incoming.isSent ??= stored.isSent;
      }
      incoming.isDelivered = incoming.isDelivered || stored.isDelivered;
      if (stored.dateDelivered != null &&
          (incoming.dateDelivered == null || stored.dateDelivered!.isAfter(incoming.dateDelivered!))) {
        incoming.dateDelivered = stored.dateDelivered;
      }
      if (stored.dateRead != null &&
          (incoming.dateRead == null || stored.dateRead!.isAfter(incoming.dateRead!))) {
        incoming.dateRead = stored.dateRead;
      }
    }
    // A prior clean receipt defeats a later error. Do not reinterpret a
    // single contradictory server payload (receipt + nonzero error) as a
    // clean success: the failure finalizer deliberately requires error == 0.
    if (sameAttempt && stored.error == 0 && (stored.isDelivered || stored.dateRead != null)) {
      incoming.error = 0;
      incoming.errorMessage = null;
    }
  }

  /// Reconcile independent server evidence into an incoming partial snapshot.
  /// Does not inspect relations or manufacture a revision from creation/arrival time.
  static void reconcileFields(Message stored, Message incoming) {
    _reconcileSendEvidence(stored, incoming);
    final sameThread = incoming.threadOriginatorGuid == null || incoming.threadOriginatorGuid == stored.threadOriginatorGuid;
    incoming.threadOriginatorGuid ??= stored.threadOriginatorGuid;
    if (sameThread) incoming.threadOriginatorPart ??= stored.threadOriginatorPart;
    final staleEdit = stored.dateEdited != null &&
        (incoming.dateEdited == null || incoming.dateEdited!.isBefore(stored.dateEdited!));
    if (staleEdit) {
      incoming.text = stored.text;
      incoming.subject = stored.subject;
      incoming.attributedBody = stored.attributedBody;
      incoming.messageSummaryInfo = stored.messageSummaryInfo;
      incoming.dateEdited = stored.dateEdited;
    } else {
      incoming.text ??= stored.text;
      incoming.subject ??= stored.subject;
      final newerEdit = incoming.dateEdited != null &&
          (stored.dateEdited == null || incoming.dateEdited!.isAfter(stored.dateEdited!));
      // Formatting is tied to a text revision: retaining old mention ranges on
      // an explicitly newer edit would render the previous text. Tied partial
      // snapshots still retain missing formatting/history.
      if (!newerEdit) {
        if (incoming.attributedBody.isEmpty) incoming.attributedBody = stored.attributedBody;
        if (!hasSummaryContent(incoming.messageSummaryInfo)) incoming.messageSummaryInfo = stored.messageSummaryInfo;
      }
      incoming.dateEdited ??= stored.dateEdited;
    }
  }

  /// Whether this server copy names the same permanent Apple row.
  bool hasSameAppleIdentityAs(Message other) =>
      guid != null && guid == other.guid && !guid!.startsWith('temp-') &&
      originalROWID != null && originalROWID! > 0 &&
      (other.originalROWID == null || originalROWID == other.originalROWID);

  /// Apple may finalize a row's creation date after data detection/sending.
  /// A later exact-row timestamp is new chronology even with tied receipts.
  bool hasNewerAppleCreationDateThan(Message other) =>
      hasSameAppleIdentityAs(other) && dateCreated != null &&
      (other.dateCreated == null || dateCreated!.isAfter(other.dateCreated!));

  /// Adopt initial Apple chronology and later exact-row finalization. Sparse
  /// status copies retain their old behavior; stale exact-row dates cannot
  /// undo a finalized timestamp.
  static void reconcileCreationDate(Message stored, Message incoming) {
    final promotesTemporaryIdentity =
        (stored.guid?.startsWith('temp-') ?? false) &&
        (incoming.guid?.isNotEmpty ?? false) &&
        !(incoming.guid?.startsWith('temp-') ?? true);
    if (incoming.dateCreated != null &&
        (promotesTemporaryIdentity || incoming.hasNewerAppleCreationDateThan(stored))) {
      stored.dateCreated = incoming.dateCreated;
    } else {
      stored.dateCreated ??= incoming.dateCreated;
    }
  }

  /// Apple identity and preview availability survive sparse status receipts.
  /// Share this rule with persistent replacement before publishing readback.
  static void reconcileAppleFields(Message stored, Message incoming) {
    stored.originalROWID = incoming.originalROWID ?? stored.originalROWID;
    stored.balloonBundleId = incoming.balloonBundleId ?? stored.balloonBundleId;
    if (stored.hasDdResults == null || incoming.hasDdResults == true) {
      stored.hasDdResults = incoming.hasDdResults ?? stored.hasDdResults;
    }
    stored.hasApplePayloadData = stored.hasApplePayloadData || incoming.hasApplePayloadData;
    stored.hasAttachments = stored.hasAttachments || incoming.hasAttachments;
  }

  static Message merge(Message existing, Message newMessage) {
    reconcileCreationDate(existing, newMessage);
    reconcileAppleFields(existing, newMessage);
    reconcileFields(existing, newMessage);
    existing.guid = newMessage.guid ?? existing.guid;
    existing.isSent = newMessage.isSent;
    existing.error = newMessage.error;
    existing.errorMessage = newMessage.errorMessage;
    existing.isDelivered = newMessage.isDelivered;
    existing.dateDelivered = newMessage.dateDelivered;
    existing.dateRead = newMessage.dateRead;
    existing.text = newMessage.text;
    existing.subject = newMessage.subject;
    existing.attributedBody = newMessage.attributedBody;
    existing.messageSummaryInfo = newMessage.messageSummaryInfo;
    existing.dateEdited = newMessage.dateEdited;
    existing.threadOriginatorGuid = newMessage.threadOriginatorGuid;
    existing.threadOriginatorPart = newMessage.threadOriginatorPart;
    existing.id ??= newMessage.id;
    existing.guid ??= newMessage.guid;
    existing.service ??= newMessage.service;
    existing.appleChatGuid ??= newMessage.appleChatGuid;


    // Update date played
    if ((existing.datePlayed == null && newMessage.datePlayed != null) ||
        (existing.datePlayed != null &&
            newMessage.datePlayed != null &&
            existing.datePlayed!.millisecondsSinceEpoch < newMessage.datePlayed!.millisecondsSinceEpoch)) {
      existing.datePlayed = newMessage.datePlayed;
    }

    // Update date deleted
    if ((existing.dateDeleted == null && newMessage.dateDeleted != null) ||
        (existing.dateDeleted != null &&
            newMessage.dateDeleted != null &&
            existing.dateDeleted!.millisecondsSinceEpoch < newMessage.dateDeleted!.millisecondsSinceEpoch)) {
      existing.dateDeleted = newMessage.dateDeleted;
    }

    // Update metadata
    existing.metadata = mergeTopLevelDicts(existing.metadata, newMessage.metadata);

    // Update chat
    if (!existing.chat.hasValue && newMessage.chat.hasValue) {
      existing.chat.target = newMessage.chat.target;
    }

    // Update handle relationship
    if (!existing.handleRelation.hasValue && newMessage.handleRelation.hasValue) {
      existing.handleRelation.target = newMessage.handleRelation.target;
    }

    // Update attachments
    if (existing.dbAttachments.isEmpty && newMessage.dbAttachments.isNotEmpty) {
      existing.dbAttachments.addAll(newMessage.dbAttachments);
    }

    // Retain payload content independently of sparse preview availability.
    existing.payloadData = newMessage.payloadData ?? existing.payloadData;

    if (!existing.wasDeliveredQuietly && newMessage.wasDeliveredQuietly) {
      existing.wasDeliveredQuietly = newMessage.wasDeliveredQuietly;
    }

    if (!existing.didNotifyRecipient && newMessage.didNotifyRecipient) {
      existing.didNotifyRecipient = newMessage.didNotifyRecipient;
    }

    existing.isBookmarked = newMessage.isBookmarked;

    // Update attachments
    if (existing.dbAttachments.isEmpty && newMessage.dbAttachments.isNotEmpty) {
      existing.dbAttachments.addAll(newMessage.dbAttachments);
    }

    return existing;
  }

  String getLastUpdate() {
    if (dateEdited != null) {
      return "Edited at $dateEdited";
    } else if (datePlayed != null) {
      return "Played at $datePlayed";
    } else if (dateRead != null) {
      return "Read at $dateRead";
    } else if (dateDelivered != null) {
      return "Delivered at $dateDelivered";
    } else if (isDelivered) {
      return "Delivered";
    } else {
      return "Sent at $dateCreated";
    }
  }

  bool isNewerThan(Message other) {
    // A server failure can arrive without a changed timestamp. A plain
    // zero-error echo is acceptance, not proof that a failure was resolved.
    if (error != other.error) {
      final confirmed = isDelivered || dateRead != null;
      final otherConfirmed = other.isDelivered || other.dateRead != null;
      if (confirmed != otherConfirmed) return confirmed;
      if (error == 0) return false;
      if (other.error == 0 && !otherConfirmed) return true;
    }

    // Check null dates in order of what should be filled in first -> last
    if (dateCreated == null && other.dateCreated != null) return false;
    if (dateCreated != null && other.dateCreated == null) return true;
    if (!isDelivered && other.isDelivered) return false;
    if (isDelivered && !other.isDelivered) return true;
    if (dateDelivered == null && other.dateDelivered != null) return false;
    if (dateDelivered != null && other.dateDelivered == null) return true;
    if (dateRead == null && other.dateRead != null) return false;
    if (dateRead != null && other.dateRead == null) return true;
    if (datePlayed == null && other.datePlayed != null) return false;
    if (datePlayed != null && other.datePlayed == null) return true;
    if (dateEdited == null && other.dateEdited != null) return false;
    if (dateEdited != null && other.dateEdited == null) return true;

    // Once we verify that all aren't null, we can start comparing dates.
    // Compare the dates in the opposite order of what should be filled in last -> first
    if (dateEdited != null && other.dateEdited != null) {
      return dateEdited!.millisecondsSinceEpoch > other.dateEdited!.millisecondsSinceEpoch;
    } else if (datePlayed != null && other.datePlayed != null) {
      return datePlayed!.millisecondsSinceEpoch > other.datePlayed!.millisecondsSinceEpoch;
    } else if (dateRead != null && other.dateRead != null) {
      return dateRead!.millisecondsSinceEpoch > other.dateRead!.millisecondsSinceEpoch;
    } else if (dateDelivered != null && other.dateDelivered != null) {
      return dateDelivered!.millisecondsSinceEpoch > other.dateDelivered!.millisecondsSinceEpoch;
    } else if (dateCreated != null && other.dateCreated != null) {
      return dateCreated!.millisecondsSinceEpoch > other.dateCreated!.millisecondsSinceEpoch;
    }

    return false;
  }

  /// Whether this copy carries fields [stored] lacks. The server drops attributedBody,
  /// messageSummaryInfo, payloadData and metadata to fit a push under FCM's 4 KB limit, so
  /// the complete copy that follows must still be written even when it is no newer. Summary
  /// info and metadata count only with content: the socket sends an all-empty summary entry
  /// and `{}` for an ordinary message, and the store keeps neither.
  bool fillsGapsIn(Message stored) =>
      (isSent != null && stored.isSent == null) ||
      (isSent == true && stored.isSent == false) ||
      (attributedBody.isNotEmpty && stored.attributedBody.isEmpty) ||
      (hasSummaryContent(messageSummaryInfo) && !hasSummaryContent(stored.messageSummaryInfo)) ||
      (payloadData != null && stored.payloadData == null) ||
      ((metadata?.isNotEmpty ?? false) && (stored.metadata?.isEmpty ?? true));

  /// Whether this copy should be written over [stored]: it is newer, or it is no older, in
  /// the same error state, and fills a field [stored] lacks. A stale copy carrying formatting
  /// never reverts a later edit or clears a send error.
  bool supersedes(Message stored) =>
      hasNewerAppleCreationDateThan(stored) ||
      hasNewerSendEvidenceThan(stored) ||
      isNewerThan(stored) ||
      (!stored.isNewerThan(this) && error == stored.error && fillsGapsIn(stored));

  /// Apple dateCreated is message creation, not a revision of send status.
  /// For one real GUID evidence only advances; a new temporary GUID is the
  /// explicit attempt/reset boundary. Content/edit ordering stays separate.
  num get _sendEvidenceRank {
    if (dateRead != null) return 5;
    if (isDelivered || dateDelivered != null) return 4;
    // A lost response must not outrank authoritative Sent evidence. Keep it
    // above sparse pending echoes for the same GUID.
    if (isSendUnconfirmed) return 1.5;
    if (error != 0) return 3;
    if (isSent == true) return 2;
    if (isSent == false) return 1;
    return 0;
  }

  bool hasNewerSendEvidenceThan(Message other) => _sendEvidenceRank > other._sendEvidenceRank;

  /// Whether [info] says anything: a retracted or edited part, or edit history.
  static bool hasSummaryContent(List<MessageSummaryInfo> info) => info.any((s) =>
      s.retractedParts.isNotEmpty ||
      s.editedContent.isNotEmpty ||
      s.originalTextRange.isNotEmpty ||
      s.editedParts.isNotEmpty);

  Map<String, dynamic> toMap() {
    return {
      "ROWID": id,
      "originalROWID": originalROWID,
      "guid": guid,
      "handleId": handleId,
      "otherHandle": otherHandle,
      "text": sanitizeString(text),
      "subject": subject,
      "country": country,
      "service": service,
      "_error": _error.value,
      "errorMessage": errorMessage,
      "isSent": isSent,
      "dateCreated": dateCreated?.millisecondsSinceEpoch,
      "dateRead": _dateRead.value?.millisecondsSinceEpoch,
      "dateDelivered": _dateDelivered.value?.millisecondsSinceEpoch,
      "isDelivered": _isDelivered.value,
      "isFromMe": isFromMe!,
      "hasDdResults": hasDdResults!,
      "datePlayed": datePlayed?.millisecondsSinceEpoch,
      "itemType": itemType,
      "groupTitle": groupTitle,
      "groupActionType": groupActionType,
      "balloonBundleId": balloonBundleId,
      "associatedMessageGuid": associatedMessageGuid,
      "associatedMessagePart": associatedMessagePart,
      "associatedMessageType": associatedMessageType,
      "expressiveSendStyleId": expressiveSendStyleId,
      // A message from the server carries its sender, which must win over a
      // lookup by handleId: ROWIDs change when the server gets a new chat.db.
      "handle": (handleRelation.target ?? handle ?? getHandle())?.toMap(),
      "hasAttachments": hasAttachments,
      "attachments": dbAttachments.map((a) => a.toMap()).toList(),
      "hasReactions": hasReactions,
      "dateDeleted": dateDeleted?.millisecondsSinceEpoch,
      "metadata": jsonEncode(metadata),
      "threadOriginatorGuid": threadOriginatorGuid,
      "appleChatGuid": appleChatGuid,
      "threadOriginatorPart": threadOriginatorPart,
      "hasApplePayloadData": hasApplePayloadData,
      "dateEdited": dateEdited?.millisecondsSinceEpoch,
      "wasDeliveredQuietly": wasDeliveredQuietly,
      "didNotifyRecipient": didNotifyRecipient,
      "isBookmarked": isBookmarked,
      "attributedBody": attributedBody.map((e) => e.toMap()).toList(),
      "messageSummaryInfo": messageSummaryInfo.map((e) => e.toJson()).toList(),
      "payloadData": payloadData?.toJson(),
    };
  }
}

enum MessageSendStatus { received, unknown, pending, sent, delivered, read, failed }

String? _firstChatGuid(dynamic chats) {
  if (chats is! List) return null;
  for (final chat in chats) {
    if (chat is Map && chat['guid'] is String) return chat['guid'] as String;
  }
  return null;
}
