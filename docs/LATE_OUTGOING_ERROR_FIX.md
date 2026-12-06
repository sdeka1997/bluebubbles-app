# Late outgoing error propagation (unpublished)

## Reproduced defects

1. Server source inspected on Air (`BlueBubbles-Server-Build-v812`, HEAD `48ba4c6c`) sends terminal unsent errors as **`message-send-error`**, not merely `updated-message`: `MessagePoller.handlePreviouslyUnsent` -> listener -> `emitMessageError` -> serialized error event. The Dart socket had no subscription, ActionHandler had no case, and MethodChannelHandlers silently acknowledged unknown methods. Native FCM forwards arbitrary types; native foreground socket forwards arbitrary non-blacklisted events through `socket-event`. No native change is needed for routing.
2. Even a correctly routed `updated-message` carrying error 4 was not persisted when its creation/delivery/read/edit timestamps were unchanged: `Message.supersedes` rejected it. Host reproduction expected SQLite error 4 and got 0.
3. Incoming updates dispatched the raw payload even when persistence rejected it. A late failure after confirmed delivery/read therefore set MessageState.hasError in the foreground while SQLite correctly retained success. Both confirmation forms reproduced RED.
4. The old comparator also refused a positive delivery/read confirmation after an error. Both recovery sequences reproduced RED (stored error remained 4 instead of 0).

These are source/host reproductions using synthetic content-free identities, not proof of which events were actually emitted/received for the user's incident GUID. No phone/server state was queried or changed in this task.

## Fix / reuse

Reuse the existing incoming queue, Message.supersedes ordering, SQLite replacement, and MessageState error indicators. Route `message-send-error` through the existing updated-message pipeline on socket and push. Accept error-only updates without invented timestamps. A plain zero-error echo cannot clear a failure; positive delivery/read evidence can. Dispatch the post-persistence/post-attachment-repair row rather than a rejected payload. No timer, resend, new state machine, schema change, or native change.

## Verification

`test/services/backend/late_message_error_test.dart` exercises the real incoming handler and SQLite, ActionHandler socket routing and encoded push MethodChannel routing. UI assertions drive real MessageState from the actual dispatched update stream; this is NOT a mounted bubble, native socket/FCM delivery, or device test. Only chat-list side effects and isolate IPC are substituted.

RED evidence on halo under `work/`:
- `late-error-red.log`: error-only update expected 4, actual 0.
- `late-error-routing-red.log`: socket and push error events expected 4, actual 0.
- `late-error-confirmed-red.log`: delivery/read late errors incorrectly set hasError.
- `late-error-recovery-red.log`: delivery/read recovery expected 0, actual 4.

Focused GREEN: late-message tests plus outgoing_confirmed_failure, incoming_push_copy, delayed_confirmation_rows, incoming_group_photo_state, and new_message_chat_recovery. Final exact counts/analyzer result are in `late-error-final-green.log` and `late-error-analyze.log` (outside repository).

## Remaining / scope limits

- The existing model still treats a non-temp GUID as sent. The inspected server serializer does not expose Apple's `isSent`, and the Dart model does not persist it. Thus this fix repairs **late failure truthfulness**, not the entire accepted-but-Apple-still-unsent pending lifecycle. Do not equate GUID/API acknowledgement with terminal success. A pending/sent protocol-model follow-up needs explicit compatibility and persistence design; no arbitrary timer was added.
- No installed server artifact comparison or production event-log correlation was performed here. Parent retains incident evidence.
- No new background failure notification is introduced; existing bubble/chat error state is fixed.
- Full suite, independent review, mounted-bubble/device checks and release approval remain with coordinator.
- OutgoingMessageHandler's separate HTTP/socket parallel-match UI path was not changed; review its raw replacement dispatch when a stale temp row still exists, separately from this incoming-event regression.
- Unrelated notification-order work and halo audits were preserved. No commits, publication, installation, phone/server writes, or message sends.
