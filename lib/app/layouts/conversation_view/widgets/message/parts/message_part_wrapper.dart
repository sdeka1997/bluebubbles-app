import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/message_edit_field.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/attachment_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/sticker_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/interactive_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/bubble_effects.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/slide_to_reply.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/tail_clipper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/popup/message_popup_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/reaction_holder.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reply/reply_bubble.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/text/text_bubble.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:bluebubbles/models/models.dart' show MessageReplyContext;

/// Extracted child widget to reduce MessageHolder rebuild scope
class MessagePartWrapper extends StatelessWidget {
  const MessagePartWrapper({
    super.key,
    required this.part,
    required this.controller,
    required this.cvController,
    required this.message,
    required this.newerMessage,
    required this.chat,
    required this.canSwipeToReply,
    required this.globalKey,
    required this.replyOffset,
    required this.stickers,
    required this.reactions,
    required this.onHapticFeedback,
  });

  final MessagePart part;
  final MessageState controller;
  final ConversationViewController cvController;
  final Message message;
  final Message? newerMessage;
  final Chat chat;
  final bool canSwipeToReply;
  final GlobalKey globalKey;
  final RxDouble replyOffset;
  final Iterable<Message> stickers;
  final Iterable<Message> reactions;
  final VoidCallback onHapticFeedback;

  bool get isEditing =>
      message.isFromMe! &&
      cvController.editing.firstWhereOrNull((e2) => e2.message.guid == message.guid! && e2.part.part == part.part) !=
          null;

  @override
  Widget build(BuildContext context) {
    return Stack(
      alignment: Alignment.center,
      fit: StackFit.loose,
      clipBehavior: Clip.none,
      children: [
        // actual message content
        BubbleEffects(
          messageState: controller,
          part: part.part,
          globalKey: globalKey,
          showTail: !part.isPkPass && message.showTail(newerMessage) && part.part == controller.parts.length - 1,
          child: MessagePopupHolder(
            key: globalKey,
            controller: controller,
            cvController: cvController,
            part: part,
            isEditing: isEditing,
            child: GestureDetector(
              behavior: HitTestBehavior.deferToChild,
              onHorizontalDragUpdate: !canSwipeToReply || isEditing
                  ? null
                  : (details) {
                      if (ReplyScope.maybeOf(context) != null) return;
                      replyOffset.value += details.delta.dx * 0.5;
                      if (message.isFromMe!) {
                        replyOffset.value = replyOffset.value.clamp(-double.infinity, 0);
                      } else {
                        replyOffset.value = replyOffset.value.clamp(0, double.infinity);
                      }
                      if (replyOffset.value.abs() >= SlideToReply.replyThreshold) {
                        onHapticFeedback();
                      }
                    },
              onHorizontalDragEnd: !canSwipeToReply || isEditing
                  ? null
                  : (details) {
                      if (ReplyScope.maybeOf(context) != null) return;
                      if (replyOffset.value.abs() >= SlideToReply.replyThreshold) {
                        cvController.replyToMessage = MessageReplyContext(message, part.part);
                      }
                      replyOffset.value = 0;
                    },
              onHorizontalDragCancel: !canSwipeToReply || isEditing
                  ? null
                  : () {
                      if (ReplyScope.maybeOf(context) != null) return;
                      replyOffset.value = 0;
                    },
              child: _MessageContentBubble(
                part: part,
                controller: controller,
                cvController: cvController,
                message: message,
                newerMessage: newerMessage,
                isEditing: isEditing,
              ),
            ),
          ),
        ),
        // show stickers on top
        if (stickers.isNotEmpty)
          Positioned(
            top: 0,
            left: message.isFromMe! ? null : 0,
            right: message.isFromMe! ? 0 : null,
            child: StickerHolder(
              stickerMessages: stickers,
              controller: cvController,
            ),
          ),
        // show reactions on top
        if (message.isFromMe!)
          Positioned(
            top: -14,
            left: -20,
            child: ReactionHolder(
              reactions: reactions,
            ),
          ),
        if (!message.isFromMe!)
          Positioned(
            top: -14,
            right: -20,
            child: ReactionHolder(
              reactions: reactions,
            ),
          ),
      ],
    );
  }
}

/// Separate widget for message content bubble to isolate edit mode rebuilds
class _MessageContentBubble extends StatelessWidget {
  const _MessageContentBubble({
    required this.part,
    required this.controller,
    required this.cvController,
    required this.message,
    required this.newerMessage,
    required this.isEditing,
  });

  final MessagePart part;
  final MessageState controller;
  final ConversationViewController cvController;
  final Message message;
  final Message? newerMessage;
  final bool isEditing;

  @override
  Widget build(BuildContext context) {
    return ClipPath(
      clipper: TailClipper(
        isFromMe: message.isFromMe!,
        showTail: !part.isPkPass && message.showTail(newerMessage) && part.part == controller.parts.length - 1,
        connectLower: SettingsSvc.settings.skin.value == Skins.iOS
            ? false
            : (part.part != 0 && part.part != controller.parts.length - 1) ||
                (part.part == 0 && controller.parts.length > 1),
        connectUpper: SettingsSvc.settings.skin.value == Skins.iOS ? false : part.part != 0,
      ),
      child: Stack(
        alignment: Alignment.centerRight,
        children: [
          message.hasApplePayloadData || message.isLegacyUrlPreview || message.isInteractive
              ? InteractiveHolder(
                  message: part,
                )
              : part.attachments.isEmpty && (part.text != null || part.subject != null)
                  ? TextBubble(
                      message: part,
                    )
                  : part.attachments.isNotEmpty
                      ? AttachmentHolder(
                          message: part,
                        )
                      : const SizedBox.shrink(),
          if (message.isFromMe!)
            Obx(() {
              final editStuff = cvController.editing
                  .firstWhereOrNull((e2) => e2.message.guid == message.guid! && e2.part.part == part.part);
              return AnimatedSize(
                duration: const Duration(milliseconds: 250),
                alignment: Alignment.centerRight,
                curve: Curves.easeOutBack,
                child: editStuff == null
                    ? const SizedBox.shrink()
                     : MessageEditField(
                         key: ObjectKey(editStuff),
                         entry: editStuff,
                         messageState: controller,
                         cvController: cvController,
                         widthFactor: MessageState.maxBubbleSizeFactor,
                       ),
              );
            }),
        ],
      ),
    );
  }
}
