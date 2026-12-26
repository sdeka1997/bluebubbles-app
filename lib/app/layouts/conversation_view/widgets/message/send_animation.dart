import 'package:async_task/async_task_extension.dart';
import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:flutter/material.dart';
import 'package:mime_type/mime_type.dart';

class SendAnimation extends CustomStateful<ConversationViewController> {
  const SendAnimation({super.key, required super.parentController});

  @override
  CustomState createState() => _SendAnimationState();
}

class _SendAnimationState extends CustomState<SendAnimation, SendData, ConversationViewController> {
  late final ConversationViewController _sendController = controller;
  late final Future<void> Function(SendData) _sendCallback = send;

  bool get _ownsSendCallback =>
      mounted && identical(controller, _sendController) && identical(_sendController.sendFunc, _sendCallback);

  @override
  void initState() {
    super.initState();
    _sendController.sendFunc = _sendCallback;
    // If ChatCreator pre-queued a send before navigating here, fire it now.
    //
    // We wait on messagesViewReady instead of a bare addPostFrameCallback so
    // that the send only fires after MessagesView has *fully* initialised —
    // handlers registered AND _listKey recreated (async loadChunk path).
    // Without this wait the sendAnimation's addPostFrameCallback can fire
    // between the _listKey recreation and the following setState flush, so
    // handleNewMessage's insertItem call finds a null currentState and silently
    // no-ops, causing the sent message to never appear in the list.
    if (controller.pendingSend != null) {
      final pendingData = controller.pendingSend!;
      controller.pendingSend = null;
      controller.messagesViewReady.then((_) {
        if (!mounted) return;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          // Some extra time to ensure the list is fully ready and the insertItem
          // call in handleNewMessage doesn't find a null currentState and no-op,
          // causing the sent message to never appear in the list.
          await Future.delayed(const Duration(milliseconds: 250));
          // ChatCreator already captured and consumed this draft before navigating.
          // The live composer may now contain a different draft.
          await _sendCallback(pendingData);
        });
      });
    }
  }

  @override
  void dispose() {
    if (identical(_sendController.sendFunc, _sendCallback)) {
      _sendController.sendFunc = null;
    }
    super.dispose();
  }

  Attachment _outgoingAttachment(PlatformFile file) => Attachment(
    isOutgoing: true,
    mimeType: mime(file.path) ?? mime(file.name),
    uti: "public.jpg",
    transferName: file.name,
    totalBytes: file.size,
    metadata: file.path != null ? {'source_path': file.path} : null,
    bytes: file.path == null ? file.bytes : null,
  );

  Future<void> send(SendData data) async {
    if (!_ownsSendCallback) return;
    // Keep using the original conversation if an already started send outlives the widget.
    final controller = _sendController;
    final attachments = List<PlatformFile>.from(data.attachments);
    // text is mutable — reassigned during mention processing below
    String text = data.text;
    // Hide ML-only smart replies before inserting the outgoing row so the
    // persistent row's single transition starts against its settled layout.
    // App-owned pills persist across sends and keep their row unchanged.
    if (controller.showSmartReplyRow.value && !controller.smartReplyRowPersistsOnSend) {
      controller.updateSmartReplyLayout(visible: false, height: 0);
    }
    if (SettingsSvc.settings.scrollToBottomOnSend.value) {
      await controller.scrollToBottom();
    }
    if (_ownsSendCallback &&
        SettingsSvc.settings.sendSoundPath.value != null &&
        !(isNullOrEmptyString(text) && isNullOrEmptyString(data.subject) && attachments.isEmpty)) {
      if (kIsDesktop) {
        Player player = Player();
        await player.setVolume(SettingsSvc.settings.soundVolume.value.toDouble());
        await player.open(Media(SettingsSvc.settings.sendSoundPath.value!));
        player.stream.completed
            .firstWhere((completed) => completed)
            .then((_) async => Future.delayed(const Duration(milliseconds: 450), () async => await player.dispose()));
      } else {
        PlayerController controller = PlayerController();
        controller
            .preparePlayer(
              path: SettingsSvc.settings.sendSoundPath.value!,
              volume: SettingsSvc.settings.soundVolume.value / 100,
            )
            .then((_) => controller.startPlayer());
      }
    }

    Message? textMessage;
    if (text.isNotEmpty || data.subject.isNotEmpty) {
      final textSplit = MentionTextEditingController.splitText(text);
      bool flag = false;
      final newText = [];
      if (textSplit.length > 1) {
        for (String word in textSplit) {
          if (word == MentionTextEditingController.escapingChar) flag = !flag;
          int? index = flag ? int.tryParse(word) : null;
          if (index != null) {
            final mention = controller.textController.mentionables[index];
            newText.add(mention);
            continue;
          }
          if (word == MentionTextEditingController.escapingChar) {
            continue;
          }
          newText.add(word.replaceAll(MentionTextEditingController.escapingChar, ""));
        }
        text = newText.join("");
      }
      int currentPos = 0;
      textMessage = Message(
        text: text.isEmpty && data.subject.isNotEmpty ? data.subject : text,
        subject: text.isEmpty && data.subject.isNotEmpty ? null : data.subject,
        threadOriginatorGuid: data.replyGuid,
        threadOriginatorPart: "${data.replyPart ?? 0}:0:0",
        expressiveSendStyleId: data.effectId,
        dateCreated: DateTime.now(),
        hasAttachments: false,
        isFromMe: true,
        handleId: 0,
        hasDdResults: true,
        attributedBody: [
          if (textSplit.length > 1)
            AttributedBody(
              string: text,
              runs: newText.whereType<Mentionable>().isEmpty
                  ? []
                  : newText.map((e) {
                      if (e is Mentionable) {
                        final run = Run(
                          range: [currentPos, e.toString().length],
                          attributes: Attributes(mention: e.address, messagePart: 0),
                        );
                        currentPos += e.toString().length;
                        return run;
                      } else {
                        final run = Run(range: [currentPos, e.length], attributes: Attributes(messagePart: 0));
                        currentPos += e.toString().length;
                        return run;
                      }
                    }).toList(),
            ),
        ],
      );
    }

    final sendTogether =
        (attachments.length > 1 || (attachments.isNotEmpty && textMessage != null)) &&
        !data.isAudioMessage &&
        attachments.every((file) => file.balloonBundleId == null) &&
        SettingsSvc.canSendAttachmentsTogether;
    if (sendTogether) {
      final message =
          textMessage ??
          Message(
            text: "",
            dateCreated: DateTime.now(),
            hasAttachments: true,
            isFromMe: true,
            handleId: 0,
            threadOriginatorGuid: data.replyGuid,
            threadOriginatorPart: "${data.replyPart ?? 0}:0:0",
            expressiveSendStyleId: data.effectId,
          );
      if (textMessage != null) {
        message.text = text;
        message.subject = data.subject.isEmpty ? null : data.subject;
      }
      message.hasAttachments = true;
      message.generateTempGuid();
      await OutgoingMsgHandler.queue(
        OutgoingMultiAttachment(
          chat: controller.chat,
          message: message,
          attachments: attachments.map(_outgoingAttachment).toList(),
        ),
      );
    } else {
      for (int i = 0; i < attachments.length; i++) {
        final file = attachments[i];
        final message = Message(
          text: "",
          dateCreated: DateTime.now(),
          hasAttachments: true,
          balloonBundleId: file.balloonBundleId,
          isFromMe: true,
          handleId: 0,
          threadOriginatorGuid: i == 0 ? data.replyGuid : null,
          threadOriginatorPart: i == 0 ? "${data.replyPart ?? 0}:0:0" : null,
          expressiveSendStyleId: data.effectId,
        )..generateTempGuid();
        final attachment = _outgoingAttachment(file)..guid = message.guid;
        await OutgoingMsgHandler.queue(
          OutgoingAttachment(
            chat: controller.chat,
            message: message,
            attachment: attachment,
            isAudioMessage: data.isAudioMessage,
          ),
        );
      }
    }

    if (!sendTogether && textMessage != null) {
      // In the separate-message fallback, only the first attachment owns the reply.
      if (attachments.isNotEmpty) {
        textMessage.threadOriginatorGuid = null;
        textMessage.threadOriginatorPart = null;
      }
      OutgoingMsgHandler.queue(
        textMessage.attributedBody.isNotEmpty
            ? OutgoingMultipartMessage(chat: controller.chat, message: textMessage)
            : OutgoingMessage(chat: controller.chat, message: textMessage),
      );
    }
    if (_ownsSendCallback) super.updateWidget(data);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
