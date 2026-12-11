import 'dart:async';

import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/components/mention_text_projection.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/interfaces/prefs_interface.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_keyboard_visibility/flutter_keyboard_visibility.dart';
import 'package:get/get.dart';
import 'package:google_mlkit_entity_extraction/google_mlkit_entity_extraction.dart';
import 'package:scroll_to_index/scroll_to_index.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:bluebubbles/models/models.dart' show MessageReplyContext;
import 'package:unicode_emojis/unicode_emojis.dart';

class MessageEditEntry {
  MessageEditEntry({
    required this.message,
    required this.part,
    required List<Mentionable> participants,
    required this.mentionSession,
  }) {
    originalText = part.text ?? '';
    originalMentions = [
      for (final m in part.mentions) Mention(range: List.of(m.range), mentionedAddress: m.mentionedAddress),
    ];
    if (mentionSession != null) {
      const marker = MentionTextEditingController.escapingChar;
      final tokens = <Mentionable>[];
      try {
        final encoded = seedMentionText(originalText, originalMentions, marker, (label, address) {
          tokens.add(Mentionable(handle: Handle(address: address))..customDisplayName = label);
          return tokens.length - 1;
        });
        candidates.addAll(participants.map((p) => Mentionable(handle: p.handle)));
        tokens.addAll(candidates);
        controller = MentionTextEditingController(text: encoded, focusNode: focus, mentionables: tokens);
      } on FormatException {
        // Cannot safely round-trip this body. Don't flatten its attributes.
        controller = SpellCheckTextEditingController(text: originalText, focusNode: focus);
      }
    } else {
      controller = SpellCheckTextEditingController(text: originalText, focusNode: focus);
    }
    original = project();
  }

  final Message message;
  final MessagePart part;
  final MentionEditSession? mentionSession;
  final FocusNode focus = FocusNode();
  final candidates = <Mentionable>[];
  final busy = false.obs;
  final error = RxnString();
  late final SpellCheckTextEditingController controller;
  late final AttributedBody original;
  late final String originalText;
  late final List<Mention> originalMentions;

  AttributedBody project() {
    final editor = controller;
    if (editor is! MentionTextEditingController) return AttributedBody(string: editor.text, runs: []);
    const marker = MentionTextEditingController.escapingChar;
    if (editor.text.replaceAll(MentionTextEditingController.escapingRegex, '').contains(marker)) {
      throw const FormatException('Incomplete mention token');
    }
    return projectMentionText(
      editor.text,
      marker,
      editor.mentionables.length,
      (index) => editor.mentionables[index].displayName,
      (index) => editor.mentionables[index].address,
      part.part,
    );
  }

  bool matchesSource(MessagePart? current) {
    if (current == null || current.text != originalText || current.mentions.length != originalMentions.length) return false;
    for (var i = 0; i < originalMentions.length; i++) {
      if (current.mentions[i].mentionedAddress != originalMentions[i].mentionedAddress ||
          !listEquals(current.mentions[i].range, originalMentions[i].range)) return false;
    }
    return true;
  }

  void dispose() {
    controller.dispose();
    focus.dispose();
  }
}

ConversationViewController cvc(Chat chat, {String? tag}) =>
    Get.isRegistered<ConversationViewController>(tag: tag ?? chat.guid)
        ? Get.find<ConversationViewController>(tag: tag ?? chat.guid)
        : Get.put(ConversationViewController(chat, tag_: tag), tag: tag ?? chat.guid);

class ConversationViewController extends StatefulController with GetSingleTickerProviderStateMixin {
  final Chat chat;
  late final String tag;
  bool fromChatCreator = false;
  bool fromSearchResult = false;
  bool addedRecentPhotoReply = false;
  final AutoScrollController scrollController = AutoScrollController();

  ConversationViewController(this.chat, {String? tag_}) {
    tag = tag_ ?? chat.guid;
  }

  // caching items
  final Map<String, VideoController> videoPlayers = {};
  final Map<String, PlayerController> audioPlayers = {};
  final Map<String, Player> audioPlayersDesktop = {};
  final Map<String, List<EntityAnnotation>> mlKitParsedText = {};

  // message view items
  final RxBool showTypingIndicator = false.obs;
  final RxBool showScrollDown = false.obs;
  final RxDouble timestampOffset = 0.0.obs;
  final RxBool inSelectMode = false.obs;
  final RxList<Message> selected = <Message>[].obs;
  final RxList<MessageEditEntry> editing = <MessageEditEntry>[].obs;

  // Off unless this build explicitly opts in. A current server/helper
  // capability response is still required for each new rich edit draft.
  static const _buildEnablesMentionEdit = bool.fromEnvironment('BLUEBUBBLES_ENABLE_MENTION_EDIT');
  @visibleForTesting
  bool debugEnableMentionEditProbe = false;
  int _editIntent = 0;
  bool _editAdmissionClosed = false;

  Future<MessageEditEntry?> beginMessageEdit(
    Message message,
    MessagePart part, {
    required bool Function() isCurrent,
    bool requestFocus = false,
    Future<void>? popupClosed,
    FocusNode? priorFocus,
  }) async {
    if (_editAdmissionClosed || !isCurrent()) return null;
    final intent = ++_editIntent;
    final existing = editing.firstWhereOrNull((e) => e.message.guid == message.guid && e.part.part == part.part);
    final shouldProbe = existing == null &&
        (_buildEnablesMentionEdit || debugEnableMentionEditProbe) &&
        chat.isIMessage &&
        SettingsSvc.settings.enablePrivateAPI.value;
    MentionEditSession? mentionSession;
    if (shouldProbe || popupClosed != null) {
      final edits = editing.toList();
      final editors = [textController, subjectTextController, ...edits.map((entry) => entry.controller)];
      final drafts = editors.map((editor) => editor.text).toList();
      final manager = FocusManager.instance;
      final initial = manager.primaryFocus;
      final initialOwnsFocus = popupClosed != null
          ? initial == priorFocus
          : initial == focusNode || initial == subjectFocusNode || edits.any((entry) => entry.focus == initial);
      var owner = initialOwnsFocus ? initial : null;
      var newerWork = false;
      void watchText() {
        for (var i = 0; i < editors.length; i++) {
          newerWork |= editors[i].text != drafts[i];
        }
      }

      void watchFocus() {
        // The route may temporarily own focus while closing. Only the
        // nominated editor can be restored without superseding this Edit.
        final primary = manager.primaryFocus;
        if (owner != null) {
          newerWork |= primary != owner;
        } else if (primary == priorFocus) {
          owner = primary;
        } else if (primary != null && primary is! FocusScopeNode) {
          newerWork = true;
        }
      }

      if (requestFocus) {
        for (final editor in editors) {
          editor.addListener(watchText);
        }
        manager.addListener(watchFocus);
      }
      try {
        if (shouldProbe) mentionSession = await HttpSvc.message.probeMentionEditCapability();
        // The popup is a live copy of the bubble. Even ordinary Edit must
        // wait for its removal before mounting or focusing the inline editor.
        if (popupClosed != null && !newerWork) await popupClosed;
      } finally {
        if (requestFocus) {
          manager.removeListener(watchFocus);
          for (final editor in editors) {
            editor.removeListener(watchText);
          }
        }
      }
      if (newerWork) return null;
    }
    if (intent != _editIntent || _editAdmissionClosed || !isCurrent()) return null;
    if (existing != null) {
      if (requestFocus) existing.focus.requestFocus();
      return existing;
    }
    final entry = MessageEditEntry(
      message: message,
      part: part,
      participants: mentionSession == null ? const [] : mentionables,
      mentionSession: mentionSession,
    );
    editing.add(entry);
    if (requestFocus) entry.focus.requestFocus();
    return entry;
  }

  void finishMessageEdit(MessageEditEntry entry) {
    if (!editing.remove(entry)) return;
    // Finishing an editor supersedes any pending attempt to open another one.
    ++_editIntent;
    (editing.lastOrNull?.focus ?? lastFocusedNode).requestFocus();
    _disposeEditEntriesAfterFrame([entry]);
  }

  void _disposeEditEntriesAfterFrame(List<MessageEditEntry> entries) {
    if (entries.isEmpty) return;
    // Let EditableText detach before disposal; post-frame callbacks alone do
    // not request a frame when the scheduler is idle.
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      for (final entry in entries) {
        entry.dispose();
      }
    });
    binding.ensureVisualUpdate();
  }

  final GlobalKey focusInfoKey = GlobalKey();
  final GlobalKey typingInfoKey = GlobalKey();
  final RxBool recipientNotifsSilenced = false.obs;
  final RxBool showSmartReplyRow = false.obs;
  final RxDouble smartReplyRowHeight = 0.0.obs;

  /// Whether the smart reply row will still be showing after the user sends a message. ML suggestions are cleared
  /// when an outgoing message lands, but the app's own pills ("Attach recent photo", "Jump to oldest unread") are
  /// not, so a row holding any of them keeps its height through a send. [SendAnimation] reads this to decide whether
  /// to leave the row's height in its landing target.
  bool smartReplyRowPersistsOnSend = false;
  bool showingOverlays = false;

  /// True while a pointer is actively dragging a [MessageImageGallery] fan of
  /// cards, so the list-wide timestamp-reveal swipe in [MessagesView] can
  /// ignore that drag instead of fighting the gallery for the same gesture.
  bool isGalleryDragging = false;

  /// True while any route is pushed on top of the conversation view route (e.g.
  /// ConversationDetails). Used by onAppResume to skip keyboard auto-focus on mobile.
  bool showingSubRoute = false;
  bool _subjectWasLastFocused = false; // If this is false, then message field was last focused (default)

  FocusNode get lastFocusedNode => _subjectWasLastFocused ? subjectFocusNode : focusNode;
  SpellCheckTextEditingController get lastFocusedTextController =>
      _subjectWasLastFocused ? subjectTextController : textController;

  // text field items
  final RxBool showAttachmentPicker = false.obs;
  RxBool showEmojiPicker = false.obs;
  final GlobalKey textFieldKey = GlobalKey();
  final RxList<PlatformFile> pickedAttachments = <PlatformFile>[].obs;
  final focusNode = FocusNode();
  final subjectFocusNode = FocusNode();
  late final textController = MentionTextEditingController(focusNode: focusNode);
  late final subjectTextController = SpellCheckTextEditingController(focusNode: subjectFocusNode);
  final RxBool showRecording = false.obs;
  final RxList<Emoji> emojiMatches = <Emoji>[].obs;
  final RxInt emojiSelectedIndex = 0.obs;
  final RxList<Mentionable> mentionMatches = <Mentionable>[].obs;
  final RxInt mentionSelectedIndex = 0.obs;
  final ScrollController emojiScrollController = ScrollController();
  final Rxn<DateTime> scheduledDate = Rxn<DateTime>(null);
  final Rxn<MessageReplyContext> _replyToMessage = Rxn<MessageReplyContext>(null);
  MessageReplyContext? get replyToMessage => _replyToMessage.value;
  set replyToMessage(MessageReplyContext? m) {
    _replyToMessage.value = m;
    if (m != null) {
      lastFocusedNode.requestFocus();
    }
  }

  late final mentionables = chat.people
      .map((e) => Mentionable(
            handle: e,
          ))
      .toList();

  bool keyboardOpen = false;
  double _keyboardOffset = 0;
  Timer? _scrollDownDebounce;
  StreamSubscription<bool>? _keyboardSubscription;
  Future<void> Function(SendData)? sendFunc;

  /// When set, [_SendAnimationState] will auto-fire this send as soon as it
  /// registers [sendFunc] (i.e. immediately after the widget is built).
  /// Used by ChatCreator to pre-queue a send before navigating to ConversationView.
  SendData? pendingSend;

  /// Completer that resolves once [MessagesView] has finished setting up its
  /// handlers AND its list key (both sync and async loadChunk paths).
  ///
  /// [SendAnimation] waits on this before firing a [pendingSend] so that
  /// [handleNewMessage] → [_listKey.currentState?.insertItem] is guaranteed
  /// to find a mounted [SliverAnimatedList], preventing the silent no-op race.
  Completer<void> _messagesViewReady = Completer<void>();

  /// Called by [MessagesView] once its handlers and list key are fully set up.
  void markMessagesViewReady() {
    if (!_messagesViewReady.isCompleted) {
      _messagesViewReady.complete();
    }
  }

  /// Called by [MessagesView.dispose] so that the next visit starts fresh.
  void resetMessagesViewReady() {
    if (_messagesViewReady.isCompleted) {
      _messagesViewReady = Completer<void>();
    }
  }

  /// Future that resolves once [MessagesView] has fully initialized.
  Future<void> get messagesViewReady => _messagesViewReady.future;

  /// Coordinates message list mutations against the in-flight send animation.
  ///
  /// [SendAnimation] holds this for the duration of its flight so that a
  /// message arriving at the same moment can't insert into the list (or toggle
  /// the smart reply / typing indicator rows) and move the animation's landing
  /// target out from under it. Held work replays as soon as the gate opens.
  /// The send itself is never gated — see [MessageListGate].
  final MessageListGate messageListGate = MessageListGate();

  @override
  void onInit() {
    super.onInit();

    textController.mentionables = mentionables;
    _keyboardSubscription = KeyboardVisibilityController().onChange.listen((bool visible) async {
      keyboardOpen = visible;
      if (scrollController.hasClients && scrollController.positions.length == 1) {
        _keyboardOffset = scrollController.offset;
      }
    });

    scrollController.addListener(() {
      if (!scrollController.hasClients || scrollController.positions.length != 1) return;
      if (keyboardOpen &&
          SettingsSvc.settings.hideKeyboardOnScroll.value &&
          scrollController.offset > _keyboardOffset + 100) {
        focusNode.unfocus();
        subjectFocusNode.unfocus();
      }

      if (showScrollDown.value && scrollController.offset >= 500) return;
      if (!showScrollDown.value && scrollController.offset < 500) return;

      if (scrollController.offset >= 500 && !showScrollDown.value) {
        showScrollDown.value = true;
        if (_scrollDownDebounce?.isActive ?? false) _scrollDownDebounce?.cancel();
        _scrollDownDebounce = Timer(const Duration(seconds: 3), () {
          showScrollDown.value = false;
        });
      } else if (showScrollDown.value) {
        showScrollDown.value = false;
      }
    });

    focusNode.addListener(() {
      if (focusNode.hasFocus) {
        _subjectWasLastFocused = false;
      }
    });

    subjectFocusNode.addListener(() {
      if (subjectFocusNode.hasFocus) {
        _subjectWasLastFocused = true;
      }
    });
  }

  @override
  void onClose() {
    _editAdmissionClosed = true;
    // The keyboard stream is app-wide: left open, it keeps every closed chat's
    // controller (and all it cached while scrolling) alive.
    _keyboardSubscription?.cancel();
    _scrollDownDebounce?.cancel();
    messageListGate.dispose();
    updateSmartReplyLayout(visible: false, height: 0);
    for (PlayerController a in audioPlayers.values) {
      a.pausePlayer();
      a.dispose();
    }
    for (Player a in audioPlayersDesktop.values) {
      a.dispose();
    }
    for (VideoController a in videoPlayers.values) {
      a.player.pause();
      a.player.dispose();
    }
    scrollController.dispose();
    emojiScrollController.dispose();
    focusNode.dispose();
    subjectFocusNode.dispose();
    textController.dispose();
    subjectTextController.dispose();
    final entries = editing.toList();
    editing.clear();
    _disposeEditEntriesAfterFrame(entries);
    super.onClose();
  }

  /// Disposes and evicts the cached [VideoController] for [attachmentGuid] -- call before a
  /// redownload replaces the underlying file, since the cached controller/aspect ratio is from
  /// the old decode and would otherwise get reused as-is.
  void invalidateVideoPlayer(String attachmentGuid) {
    final controller = videoPlayers.remove(attachmentGuid);
    if (controller == null) return;
    controller.player.pause();
    controller.player.dispose();
  }

  /// Disposes every cached inline video player and returns how many were released.
  ///
  /// Called by the cache service when the app is backgrounded or memory is low. A
  /// `VideoPlayer` widget still holding one of these listens for the
  /// `video-players-evicted` event and falls back to its thumbnail.
  int disposeVideoPlayers() {
    final released = videoPlayers.length;
    for (final controller in videoPlayers.values) {
      controller.player.pause();
      controller.player.dispose();
    }
    videoPlayers.clear();
    return released;
  }

  Future<void> scrollToBottom() async {
    if (scrollController.positions.isNotEmpty && scrollController.positions.first.extentBefore > 0) {
      await scrollController.animateTo(
        0.0,
        curve: Curves.easeOut,
        duration: const Duration(milliseconds: 300),
      );
    }

    if (SettingsSvc.settings.openKeyboardOnSTB.value) {
      focusNode.requestFocus();
    }
  }

  Future<void> send(SendData data) async {
    await sendFunc?.call(data);
  }

  bool isSelected(String guid) {
    return selected.firstWhereOrNull((e) => e.guid == guid) != null;
  }

  bool isEditing(String guid, int part) {
    return editing.firstWhereOrNull((e) => e.message.guid == guid && e.part.part == part) != null;
  }

  void updateSmartReplyLayout({required bool visible, required double height, bool persistsOnSend = false}) {
    smartReplyRowPersistsOnSend = visible && persistsOnSend;
    if (showSmartReplyRow.value != visible) {
      showSmartReplyRow.value = visible;
    }

    final nextHeight = visible ? height : 0.0;
    if (smartReplyRowHeight.value != nextHeight) {
      smartReplyRowHeight.value = nextHeight;
    }
  }

  void close() {
    updateSmartReplyLayout(visible: false, height: 0);
    ChatsSvc.setAllInactiveSync();
    Get.delete<ConversationViewController>(tag: tag);
  }

  Future<void> saveReplyToMessageState() async {
    await PrefsInterface.saveReplyToMessageState(
      chat.guid,
      replyToMessage?.message.guid,
      replyToMessage?.partIndex,
    );
  }

  Future<void> loadReplyToMessageState() async {
    final data = await PrefsInterface.loadReplyToMessageState(chat.guid);
    if (data != null) {
      final messageGuid = data['messageGuid'] as String;
      final messagePart = data['messagePart'] as int;
      final message = await MessagingStore.current.messageByGuid(messageGuid);
      if (message != null) {
        replyToMessage = MessageReplyContext(message, messagePart);
      }
    }
  }
}
