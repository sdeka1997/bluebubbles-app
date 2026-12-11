import 'dart:async';

import 'dart:math';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/attachment_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show kDoubleTapSlop, kDoubleTapTimeout, kDoubleTapTouchSlop, kPrimaryMouseButton, kSecondaryMouseButton,
        PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:universal_html/html.dart' as html;

class MessagePopupHolder extends StatefulWidget {
  const MessagePopupHolder({
    super.key,
    required this.child,
    required this.part,
    required this.controller,
    required this.cvController,
    required this.isEditing,
    this.galleryCurrentIndex,
  });

  final Widget child;
  final MessagePart part;
  final MessageState controller;
  final ConversationViewController cvController;
  final bool isEditing;

  /// For gallery parts: tracks which attachment is currently at the front.
  /// When set, [openPopup] scopes the popup to just the selected attachment.
  final ValueNotifier<int>? galleryCurrentIndex;

  @override
  State<StatefulWidget> createState() => _MessagePopupHolderState();
}

class _MessagePopupHolderState extends State<MessagePopupHolder> with ThemeHelpers {
  final GlobalKey globalKey = GlobalKey();

  Message get message => widget.controller.message;

  FocusNode? _secondaryDownFocus;
  ({int pointer, Offset position, FocusNode? focus, bool ignoredByDoubleTap})? _primaryDown;
  ({int device, Offset position, FocusNode focus})? _firstClick;
  Timer? _firstClickExpiry;
  FocusNode? _doubleClickFocus;
  FocusScopeNode? _primaryOwnerScope;

  void _watchPointerFocus() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null ||
        (focus != _primaryOwnerScope &&
            focus != _primaryDown?.focus &&
            focus != _firstClick?.focus &&
            focus != _doubleClickFocus)) {
      _clearPrimaryFocus();
    }
  }

  void _clearFirstClick() {
    _firstClick = null;
    _firstClickExpiry?.cancel();
    _firstClickExpiry = null;
  }

  void _stopWatchingIfIdle() {
    if (_primaryDown?.focus == null && _firstClick == null && _doubleClickFocus == null && _primaryOwnerScope != null) {
      FocusManager.instance.removeListener(_watchPointerFocus);
      _primaryOwnerScope = null;
    }
  }

  void _rememberFirstClick(PointerUpEvent event, Offset position, FocusNode focus) {
    _firstClick = (device: event.device, position: position, focus: focus);
    // Flutter doesn't emit onDoubleTapCancel when an unmatched first tap
    // expires. Bound the fallback snapshot to the same up-to-second-down window.
    _firstClickExpiry = Timer(kDoubleTapTimeout, () {
      _clearFirstClick();
      _stopWatchingIfIdle();
    });
  }

  void _clearPrimaryFocus() {
    _primaryDown = null;
    _clearFirstClick();
    _doubleClickFocus = null;
    _stopWatchingIfIdle();
  }

  @override
  void didUpdateWidget(covariant MessagePopupHolder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isEditing || widget.controller != oldWidget.controller || widget.cvController != oldWidget.cvController) {
      _clearPrimaryFocus();
    }
  }

  @override
  void dispose() {
    _clearPrimaryFocus();
    super.dispose();
  }

  void openPopup({FocusNode? pointerDownFocus}) async {
    HapticFeedback.lightImpact();
    final size = globalKey.currentContext?.size;
    Offset? childPos = (globalKey.currentContext?.findRenderObject() as RenderBox?)?.localToGlobal(Offset.zero);
    if (size == null || childPos == null) return;
    final conversation = widget.cvController;
    final restoreFocus = kIsDesktop || kIsWeb;
    final ownerRoute = restoreFocus ? ModalRoute.of(context) : null;
    final ownerScope = restoreFocus ? FocusScope.of(context) : null;
    final primary = restoreFocus ? FocusManager.instance.primaryFocus : null;
    final beforePopup = primary is FocusScopeNode || primary == null ? pointerDownFocus : primary;
    final priorFocus = beforePopup != null && beforePopup.ancestors.contains(ownerScope) ? beforePopup : null;
    conversation.focusNode.unfocus();
    conversation.subjectFocusNode.unfocus();
    childPos = Offset(
        childPos.dx -
            MediaQueryData.fromView(View.of(context)).padding.left -
            (iOS ? 0 : NavigationSvc.widthChatListLeft(context)),
        childPos.dy);
    final serverDetails = SettingsSvc.serverDetails;
    final version = serverDetails.serverVersionCode;
    final minSierra = serverDetails.isMinSierra;
    final minBigSur = serverDetails.isMinBigSur;
    final minSequoia = serverDetails.isMinSequoia;
    if (!iOS) {
      widget.cvController.selected.add(message);
    }

    // For gallery parts, scope the popup to the currently visible attachment.
    final galleryIdx = widget.galleryCurrentIndex?.value;
    final effectivePart = (galleryIdx != null && widget.part.attachments.isNotEmpty)
        ? MessagePart(
            part: widget.part.partIndexForAttachment(galleryIdx),
            attachments: [widget.part.attachments[galleryIdx]],
            shouldRedact: widget.part.shouldRedact,
            mentions: const [],
            edits: const [],
            isUnsent: widget.part.isUnsent,
          )
        : widget.part;
    final effectiveChild = (galleryIdx != null && widget.part.attachments.isNotEmpty)
        ? MessageStateScope(
            messageState: widget.controller,
            child: AttachmentHolder(
              message: effectivePart,
              transparentBackground: true,
              showCardShadow: true,
              galleryAttachments: widget.part.attachments,
            ),
          )
        : widget.child;

    // For gallery selections, recompute the size to match the actual rendered
    // height of the selected attachment (ImageViewer self-sizes to
    // dh * min(1, halfWidth / dw)). The full gallery size.height is the
    // tallest card in the fan, which may be much taller than the selected
    // image — causing the reaction picker to float too high.
    Size effectiveSize = size;
    if (galleryIdx != null && widget.part.attachments.isNotEmpty) {
      final selectedAttachment = widget.part.attachments[galleryIdx];
      final halfWidth = NavigationSvc.width(context) * 0.5;
      double attachmentHeight;
      if (selectedAttachment.hasValidSize) {
        final dw = selectedAttachment.displayWidth!.toDouble();
        final dh = selectedAttachment.displayHeight!.toDouble();
        attachmentHeight = dh * min(1.0, halfWidth / dw);
      } else {
        // No dimension metadata — use the default aspect ratio (0.78 portrait)
        attachmentHeight = halfWidth / 0.78;
      }
      effectiveSize = Size(size.width, attachmentHeight);
    }

    if (kIsDesktop || kIsWeb) {
      widget.cvController.showingOverlays = true;
    }
    final chatState = ChatStateScope.of(context);
    // Capture the conversation's theme before pushing the route — if adaptive
    // theming is active, context.theme is already the per-chat theme.
    final capturedTheme = context.theme;
    final capturedIsM3 = ThemeSvc.isMaterialYouActive(context);
    final capturedBubbleExt = capturedTheme.extensions[BubbleColors] as BubbleColors?;
    final popup = PageRouteBuilder<bool>(
      transitionDuration: const Duration(milliseconds: 150),
      pageBuilder: (ctx, animation, secondaryAnimation) {
        return FadeTransition(
          opacity: animation,
          child: Theme(
            data: capturedTheme.copyWith(
              // in case some components still use legacy theming
              primaryColor: capturedBubbleExt?.iMessageBubbleColor ?? capturedTheme.colorScheme.primary,
              colorScheme: capturedTheme.colorScheme.copyWith(
                primary: capturedBubbleExt?.iMessageBubbleColor ?? capturedTheme.colorScheme.primary,
                onPrimary: capturedBubbleExt?.oniMessageBubbleColor ?? capturedTheme.colorScheme.onPrimary,
                surface: capturedIsM3 ? null : capturedBubbleExt?.receivedBubbleColor,
                onSurface: capturedIsM3 ? null : capturedBubbleExt?.onReceivedBubbleColor,
              ),
            ),
            child: ChatStateScope(
              chatState: chatState,
              child: PopupScope(
                child: MessagePopup(
                  childPosition: childPos!,
                  size: effectiveSize,
                  part: effectivePart,
                  controller: widget.controller,
                  cvController: widget.cvController,
                  serverDetails: MessagePopupServerDetails(
                      minSierra: minSierra,
                      minBigSur: minBigSur,
                      minSequoia: minSequoia,
                      supportsOriginalDownload: version > 100),
                  sendTapback: sendTapback,
                  widthContext: () => mounted ? context : null,
                  priorFocus: priorFocus,
                  child: effectiveChild,
                ),
              ),
            ),
          ),
        );
      },
      fullscreenDialog: true,
      opaque: false,
      barrierDismissible: true,
    );
    final result = await Navigator.push(iOS ? Get.context! : context, popup);
    if (conversation.isClosed) return;
    if (result != false) {
      conversation.selected.clear();
    }
    if (!restoreFocus) return;
    conversation.showingOverlays = false;

    if (priorFocus == null) return;

    // The popup can still contain a copy of the editor during its exit
    // transition. Restore only if no input has claimed focus in the meantime.
    final manager = FocusManager.instance;
    final popupContext = popup.subtreeContext;
    final closingScope = popupContext != null && popupContext.mounted ? FocusScope.of(popupContext) : null;
    var focusClaimed = false;
    void watchFocus() {
      final primary = manager.primaryFocus;
      if (primary == null ||
          primary == ownerScope ||
          primary == closingScope ||
          (closingScope != null && primary.ancestors.contains(closingScope))) {
        return;
      }
      focusClaimed = true;
    }

    manager.addListener(watchFocus);
    watchFocus();
    try {
      await popup.completed;
    } finally {
      manager.removeListener(watchFocus);
    }
    if (!mounted ||
        conversation.isClosed ||
        !identical(widget.cvController, conversation) ||
        ownerRoute?.isCurrent != true ||
        conversation.showingOverlays ||
        focusClaimed ||
        manager.primaryFocus != ownerScope ||
        priorFocus.context == null ||
        !priorFocus.ancestors.contains(ownerScope)) {
      return;
    }
    priorFocus.requestFocus();
  }

  void sendTapback([String? type, int? part]) {
    HapticFeedback.lightImpact();
    final reaction = type ?? SettingsSvc.settings.quickTapbackType.value;
    Logger.info("Sending reaction type: $reaction");

    final tempMessage = Message(
      associatedMessageGuid: message.guid,
      associatedMessageType: reaction,
      associatedMessagePart: part,
      dateCreated: DateTime.now(),
      hasAttachments: false,
      isFromMe: true,
      handleId: 0,
    );

    Logger.debug("[sendTapback] Creating temp reaction: type=$reaction, parent=${message.guid}",
        tag: "MessageReactivity");

    OutgoingMsgHandler.queue(
      OutgoingReaction(
        chat: message.chat.target ?? ChatStateScope.chatOf(context),
        message: tempMessage,
        selectedMessage: message,
        reaction: reaction,
      ),
    );
  }

  /// The part index to use for quick-tapbacks (double-tap / long-press shortcuts).
  /// For gallery parts, returns the part index of the currently visible attachment.
  int get _effectivePartIndex {
    final galleryIdx = widget.galleryCurrentIndex?.value;
    if (galleryIdx != null && widget.part.attachments.isNotEmpty) {
      return widget.part.partIndexForAttachment(galleryIdx);
    }
    return widget.part.part;
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final isTempMessage = widget.controller.isSending.value;
      final doubleTapOpensPopup = SettingsSvc.settings.doubleTapForDetails.value || isTempMessage;
      final trackPrimary = kIsDesktop && !widget.isEditing;
      return GestureDetector(
        key: globalKey,
        onDoubleTapDown: trackPrimary && doubleTapOpensPopup
            ? (details) {
                final previous = _firstClick;
                // Only Flutter's valid second-down callback can consume the
                // released first click; an ordinary click never restores focus.
                _clearFirstClick();
                _doubleClickFocus = details.kind == PointerDeviceKind.mouse
                    ? _primaryDown?.focus ??
                        (previous != null && (previous.position - details.globalPosition).distance <= kDoubleTapSlop
                            ? previous.focus
                            : null)
                    : null;
              }
            : null,
        onDoubleTapCancel: trackPrimary && doubleTapOpensPopup
            ? () {
                _doubleClickFocus = null;
                _clearFirstClick();
                // A competing long press may still be about to open the popup.
                if (_primaryDown?.focus == null) _clearPrimaryFocus();
              }
            : null,
        onDoubleTap: widget.isEditing
            ? null
            : doubleTapOpensPopup
                ? () {
                    final focus = _doubleClickFocus;
                    _clearPrimaryFocus();
                    openPopup(pointerDownFocus: focus);
                  }
                : SettingsSvc.settings.enableQuickTapback.value && widget.cvController.chat.service.supportsTapbacks
                    ? () {
                        _clearPrimaryFocus();
                        sendTapback(null, _effectivePartIndex);
                      }
                    : null,
        onLongPress: widget.isEditing
            ? null
            : SettingsSvc.settings.doubleTapForDetails.value &&
                    SettingsSvc.settings.enableQuickTapback.value &&
                    widget.cvController.chat.service.supportsTapbacks &&
                    !isTempMessage
                ? () => sendTapback(null, _effectivePartIndex)
                : () {
                    final focus = _primaryDown?.focus;
                    _clearPrimaryFocus();
                    openPopup(pointerDownFocus: focus);
                  },
        onSecondaryTapCancel: (kIsDesktop || kIsWeb) && !widget.isEditing ? () => _secondaryDownFocus = null : null,
        onSecondaryTapUp: widget.isEditing
            ? null
            : (details) async {
                if (!kIsWeb && !kIsDesktop) return;
                final pointerDownFocus = _secondaryDownFocus;
                _secondaryDownFocus = null;
                if (kIsWeb) {
                  (await html.document.onContextMenu.first).preventDefault();
                }
                if (mounted) openPopup(pointerDownFocus: pointerDownFocus);
              },
        child: (kIsDesktop || kIsWeb) && !widget.isEditing
            ? Listener(
                onPointerDown: (event) {
                  final primary = FocusManager.instance.primaryFocus;
                  final focus = primary is FocusScopeNode ? null : primary;
                  if (event.buttons == kSecondaryMouseButton) {
                    // EditableText can unfocus before the secondary-tap callback.
                    _secondaryDownFocus = focus;
                  }
                  if (!trackPrimary) return;
                  if (event.kind != PointerDeviceKind.mouse || event.buttons != kPrimaryMouseButton) {
                    _clearPrimaryFocus();
                    return;
                  }
                  final previous = _firstClick;
                  if (previous != null &&
                      (previous.device != event.device || (focus != null && focus != previous.focus))) {
                    _clearFirstClick();
                  }
                  if (focus != null && _primaryOwnerScope == null) {
                    _primaryOwnerScope = FocusScope.of(context);
                    FocusManager.instance.addListener(_watchPointerFocus);
                  }
                  // EditableText can unfocus before either primary recognizer
                  // wins. A double-click may need the first down's owner.
                  final first = _firstClick;
                  _primaryDown = (
                    pointer: event.pointer,
                    position: event.position,
                    focus: focus,
                    // Flutter ignores a distant second down without resetting
                    // the first tap. Don't replace it or restart its deadline.
                    ignoredByDoubleTap: first != null && (first.position - event.position).distance > kDoubleTapSlop,
                  );
                  _stopWatchingIfIdle();
                },
                onPointerMove: trackPrimary
                    ? (event) {
                        final down = _primaryDown;
                        if (down != null &&
                            down.pointer == event.pointer &&
                            (down.position - event.position).distance > kDoubleTapTouchSlop) {
                          _primaryDown = null;
                          if (!down.ignoredByDoubleTap) _clearFirstClick();
                          _stopWatchingIfIdle();
                        }
                      }
                    : null,
                onPointerUp: trackPrimary
                    ? (event) {
                        final down = _primaryDown;
                        if (down == null || down.pointer != event.pointer) return;
                        // GestureBinding processes this up after the Listener.
                        // Keep a candidate only for Flutter's double-tap path.
                        _primaryDown = null;
                        if (!down.ignoredByDoubleTap) {
                          _clearFirstClick();
                          final focus = down.focus;
                          if (doubleTapOpensPopup && focus != null && _doubleClickFocus == null) {
                            _rememberFirstClick(event, down.position, focus);
                          }
                        }
                        _stopWatchingIfIdle();
                      }
                    : null,
                onPointerCancel: trackPrimary
                    ? (event) {
                        final down = _primaryDown;
                        if (down == null || down.pointer != event.pointer) return;
                        _primaryDown = null;
                        if (!down.ignoredByDoubleTap) _clearFirstClick();
                        _stopWatchingIfIdle();
                      }
                    : null,
                child: widget.child,
              )
            : widget.child,
      );
    });
  }
}

class PopupScope extends InheritedWidget {
  const PopupScope({
    super.key,
    required super.child,
  });

  static PopupScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<PopupScope>();
  }

  static PopupScope of(BuildContext context) {
    final PopupScope? result = maybeOf(context);
    assert(result != null, 'No ReplyScope found in context');
    return result!;
  }

  @override
  bool updateShouldNotify(PopupScope oldWidget) => true;
}
