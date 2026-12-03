# widgets/text_field/ — Message Composer

## Files (top-level)
- `conversation_text_field.dart` — composer entry point / orchestration
- `conversation_text_field_local_controller.dart` — local (non-service) text field controller state
- `text_field_component.dart` — main composable text input widget
- `send_button.dart` — send / schedule button
- `text_field_icon_bar.dart` — attachment/emoji/etc. icon row
- `text_field_suffix.dart` — trailing icon(s) inside the field
- `text_field_emoji_picker_section.dart` — inline emoji picker section
- `text_field_recording_overlay.dart` — voice message recording overlay UI
- `voice_message_recorder.dart` — voice message recording logic
- `picked_attachment.dart` / `picked_attachments_holder.dart` — pending attachment chip + holder
- `reply_holder.dart` — selected reply preview above the field

## Buttons (`buttons/`)
Action buttons inside and around the input field:
- Attachment picker button
- Emoji picker button
- Audio record button
- Send / schedule button

## Handlers (`handlers/`)
- `clipboard_paste_handler.dart` — image/file paste handling
- `emoji_autocomplete_handler.dart` — `:shortcode:` emoji autocomplete
- `keyboard_shortcut_handler.dart` — composer keyboard shortcuts (desktop)
- `mention_autocomplete_handler.dart` — `@mention` autocomplete
- `text_field_match_helper.dart` — shared text-matching logic for autocomplete handlers

## Helpers (`helpers/`)
Input field utilities: mention detection, text formatting, cursor management.

`helpers/mention_editor_binding.dart` owns the debounced mention listener and cancels it on disposal.
Normal composition owns one in `ConversationTextFieldState`; New Message (which mounts
`TextFieldComponent` directly) owns one there only in creator mode with a resolved CVC,
rebinding when the existing-chat controller changes. Draft/typing/emoji ownership is unchanged.
Inline editing is not included.

## Local diagnostics
`helpers/composer_probe.dart` samples the main message field into the numeric-only
128-row `utils/composer_diagnostics.dart` ring. App log ZIP export includes a separate
v2 JSON member, including cached mount/resume Android power snapshots; nothing is
sent to general logs per keystroke. Sparse editor-boundary snapshots add a separate
64-row `composer-editor-v1.json` member on mount/focus/accepted tap/resume.
No power polling or native subscriptions. See
`docs/COMPOSER_DIAGNOSTICS.md` for schema, bounds, privacy and paint/IME limitations.

## Controller
All composer state lives in `ConversationViewController` (`lib/services/ui/chat/conversation_view_controller.dart`):
- Current text content
- Pending attachments list (→ `AttachmentsService`)
- Selected reply message
- Scheduled send time
- Send progress

## Send ownership
`ConversationTextFieldState.sendMessage` snapshots text, subject, attachments and reply before awaiting preparation. Only unchanged sent text/subject and captured attachment instances are consumed on success; remaining message text and attachment paths are persisted, while newer subject edits are retained in memory. Concurrent taps share the in-progress guard, failed preparation retains the draft, and an unmounted composer cannot clear a replacement's draft. Temporary edit listeners are removed in `finally`.

## Key Interactions
- Attachments added here → tracked by `AttachmentsService`
- Send → `OutgoingMsgHandler` (`OutgoingMessageHandler`)
- Reply selection rendered by `widgets/message/reply/`
- Mention autocomplete → `custom_text_editing_controllers.dart` in `lib/app/components/`
