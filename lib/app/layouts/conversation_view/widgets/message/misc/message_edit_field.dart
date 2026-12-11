import 'package:bluebubbles/app/components/custom/custom_bouncing_scroll_physics.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/components/mention_text_projection.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

/// Inline message editing field with keyboard shortcuts
/// Extracted from MessageHolder to improve maintainability
class MessageEditField extends StatelessWidget {
  const MessageEditField({
    super.key,
    required this.entry,
    required this.messageState,
    required this.cvController,
    this.widthFactor = 0.75,
  });

  final MessageEditEntry entry;
  final MessageState messageState;
  final ConversationViewController cvController;
  final double widthFactor;

  SpellCheckTextEditingController get editController => entry.controller;

  bool get _mentionsAllowed => editController is MentionTextEditingController &&
      cvController.chat.isIMessage &&
      SettingsSvc.settings.enablePrivateAPI.value &&
      SettingsSvc.serverDetails.supportsEditAndUnsend;

  void _cancelEdit() {
    if (!entry.busy.value) cvController.finishMessageEdit(entry);
  }

  Future<void> _submit() async {
    if (!cvController.editing.contains(entry) || entry.busy.value) return;
    final AttributedBody draft;
    try {
      draft = entry.project();
    } on FormatException {
      entry.error.value = 'A mention in this draft is invalid. Remove it and select the recipient again.';
      return;
    }
    if (draft.string.isEmpty || sameMentionText(entry.original, draft)) {
      cvController.finishMessageEdit(entry);
      return;
    }
    final isRichEdit = entry.originalMentions.isNotEmpty || draft.runs.any((r) => r.hasMention);
    if (isRichEdit) {
      if (!_mentionsAllowed) {
        entry.error.value = 'Editing mentions is unavailable. Your draft has not been sent.';
        return;
      }
      // Do not move a rich draft to a different connection, even if the new
      // server also supports mentions. Retain the draft without a write.
      if (entry.mentionSession?.isCurrent != true) {
        entry.error.value = 'The server connection changed. Your draft has not been sent.';
        return;
      }
    }
    final current = messageState.parts.firstWhereOrNull((p) => p.part == entry.part.part);
    if (!entry.matchesSource(current)) {
      entry.error.value = 'This message changed while you were editing. Copy your draft before reopening the edit.';
      return;
    }
    entry.busy.value = true;
    entry.error.value = null;
    try {
      final error = await MessagesSvc(cvController.chat.guid).editMessage(
        entry.message, entry.part.part, draft.string,
        editRuns: draft.runs, mentionSession: isRichEdit ? entry.mentionSession : null,
      );
      if (!cvController.editing.contains(entry)) return;
      if (error == null) {
        cvController.finishMessageEdit(entry);
      } else {
        entry.error.value = error;
      }
    } finally {
      entry.busy.value = false;
    }
  }

  RegExpMatch? _query(TextEditingValue value) {
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed || sel.end > value.text.length ||
        (value.composing.isValid && !value.composing.isCollapsed)) return null;
    RegExpMatch? match;
    for (final m in TextFieldMatchHelper.mentionQueries(value.text)) {
      if (m.start < sel.end && sel.end <= m.end &&
          !m.group(0)!.contains(MentionTextEditingController.escapingChar)) {
        match = m;
      }
    }
    return match;
  }

  void _confirmMention(Mentionable mention, TextEditingValue offeredFor) {
    final editor = editController;
    if (!_mentionsAllowed || entry.busy.value || editor is! MentionTextEditingController || editor.value != offeredFor) {
      return;
    }
    final match = _query(editor.value);
    final index = editor.mentionables.indexWhere((m) => identical(m, mention));
    if (match == null || index < 0) return;
    const marker = MentionTextEditingController.escapingChar;
    final gap = editor.text.substring(match.end).startsWith(' ') ? '' : ' ';
    final token = '$marker$index$marker$gap';
    editor.value = TextEditingValue(
      text: editor.text.replaceRange(match.start, match.end, token),
      selection: TextSelection.collapsed(offset: match.start + token.length),
    );
    entry.focus.requestFocus();
  }

  Widget _suggestions() => ValueListenableBuilder<TextEditingValue>(
    valueListenable: editController,
    builder: (context, value, _) {
      final query = _query(value);
      if (query == null) return const SizedBox.shrink();
      final matches = TextFieldMatchHelper.rankMentionables(entry.candidates, query.group(0)!.substring(1).toLowerCase());
      return Wrap(
        spacing: 4,
        children: [
          for (final candidate in matches.take(6))
            ActionChip(
              label: Text(candidate.displayName),
              tooltip: candidate.address,
              onPressed: () => _confirmMention(candidate, value),
            ),
        ],
      );
    },
  );

  KeyEventResult _handleKeyEvent(KeyEvent ev) {
    if (ev is! KeyDownEvent) {
      if (ev.logicalKey == LogicalKeyboardKey.tab) {
        return KeyEventResult.skipRemainingHandlers;
      }
      return KeyEventResult.ignored;
    }

    // Enter without shift = submit
    if (ev.logicalKey == LogicalKeyboardKey.enter && !HardwareKeyboard.instance.isShiftPressed) {
      _submit();
      return KeyEventResult.handled;
    }

    // Escape = cancel
    if (ev.logicalKey == LogicalKeyboardKey.escape) {
      _cancelEdit();
      return KeyEventResult.handled;
    }

    // Absorb tab
    if (ev.logicalKey == LogicalKeyboardKey.tab) {
      return KeyEventResult.skipRemainingHandlers;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final message = entry.message;
    final iOS = SettingsSvc.settings.skin.value == Skins.iOS;

    return Obx(() {
      final isTempMessage = messageState.isSending.value;
      final busy = entry.busy.value;
      final error = entry.error.value;
      final canPick = !busy && _mentionsAllowed;
      return Material(
          color: Colors.transparent,
          child: Container(
            decoration: BoxDecoration(
              color: !message.isBigEmoji
                  ? context.theme.colorScheme.primary.darkenAmount(isTempMessage ? 0.2 : 0)
                  : context.theme.colorScheme.surface,
            ),
            constraints: BoxConstraints(
              maxWidth: NavigationSvc.width(context) * widthFactor - 40,
              minHeight: 40,
            ),
            padding: const EdgeInsets.only(right: 10).add(const EdgeInsets.all(5)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Focus(
                  onKeyEvent: (_, ev) => _handleKeyEvent(ev),
                  child: TextField(
                    readOnly: busy,
                    inputFormatters: editController is MentionTextEditingController ? [_protectMentionTokens] : null,
                    textCapitalization: TextCapitalization.sentences,
                    autocorrect: true,
                    controller: editController,
                    focusNode: editController.focusNode,
                    scrollPhysics: const CustomBouncingScrollPhysics(),
                    style: context.theme.extension<BubbleText>()!.bubbleText.apply(
                          fontSizeFactor: message.isBigEmoji ? 3 : 1,
                        ),
                    keyboardType: TextInputType.multiline,
                    maxLines: 14,
                    minLines: 1,
                    autofocus: !(kIsDesktop || kIsWeb),
                    enableIMEPersonalizedLearning: !SettingsSvc.settings.incognitoKeyboard.value,
                    textInputAction: SettingsSvc.settings.sendWithReturn.value && !kIsWeb && !kIsDesktop
                        ? TextInputAction.send
                        : TextInputAction.newline,
                    cursorColor: context.theme.extension<BubbleText>()!.bubbleText.color,
                    cursorHeight:
                        context.theme.extension<BubbleText>()!.bubbleText.fontSize! * 1.25 * (message.isBigEmoji ? 3 : 1),
                    decoration: InputDecoration(
                      contentPadding: EdgeInsets.all(iOS ? 10 : 12.5),
                      isDense: true,
                      isCollapsed: true,
                      hintText: "Edited Message",
                      enabledBorder: OutlineInputBorder(
                        borderSide: BorderSide(color: context.theme.colorScheme.outline, width: 1.5),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      border: OutlineInputBorder(
                        borderSide: BorderSide(color: context.theme.colorScheme.outline, width: 1.5),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderSide: BorderSide(color: context.theme.colorScheme.onSurface, width: 1.5),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      fillColor: Colors.transparent,
                      hintStyle: context.theme.extension<BubbleText>()!.bubbleText.copyWith(
                            color: context.theme.colorScheme.onSurface,
                          ),
                      prefixIconConstraints: const BoxConstraints(minHeight: 0, minWidth: 40),
                      prefixIcon: IconButton(
                        constraints: const BoxConstraints(maxWidth: 27),
                        padding: const EdgeInsets.only(left: 5),
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          CupertinoIcons.xmark_circle_fill,
                          color: context.theme.colorScheme.onSurface,
                          size: 20,
                        ),
                        onPressed: busy ? null : _cancelEdit,
                      ),
                      suffixIconConstraints: const BoxConstraints(minHeight: 0, minWidth: 40),
                      suffixIcon: IconButton(
                        constraints: const BoxConstraints(maxWidth: 27),
                        padding: const EdgeInsets.only(right: 5),
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          iOS ? CupertinoIcons.checkmark_alt_circle_fill : Icons.check_circle,
                          color: context.theme.colorScheme.onSurface,
                          size: 20,
                        ),
                        onPressed: busy ? null : _submit,
                      ),
                    ),
                    onSubmitted: (_) {
                      if (!SettingsSvc.settings.sendWithReturn.value || kIsWeb || kIsDesktop) return;
                      _submit();
                    },
                  ),
                ),
                if (canPick) _suggestions(),
                if (busy) const LinearProgressIndicator(),
                if (error != null)
                  Text(error, style: TextStyle(color: context.theme.colorScheme.onPrimary)),
              ],
            ),
          )); // Material closes
    }); // Obx closes
  }
}

// IME/paste may keep or remove tokens, but only the picker can introduce one.
final _protectMentionTokens = TextInputFormatter.withFunction((previous, next) {
  final pattern = MentionTextEditingController.escapingRegex;
  final oldTokens = pattern.allMatches(previous.text).map((m) => m.group(0)).iterator;
  for (final token in pattern.allMatches(next.text)) {
    var retained = false;
    while (oldTokens.moveNext()) {
      if (oldTokens.current == token.group(0)) {
        retained = true;
        break;
      }
    }
    if (!retained) return previous;
  }
  const marker = MentionTextEditingController.escapingChar;
  if (marker.allMatches(next.text).length > marker.allMatches(previous.text).length) return previous;
  return next;
});
