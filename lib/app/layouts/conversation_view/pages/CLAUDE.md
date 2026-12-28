# conversation_view/pages/ — Top-Level Page Widgets

Two entry-point widgets for the conversation screen.

## Files

| File | Purpose |
|------|---------|
| `conversation_view.dart` | Outer container; sets up `ConversationViewController`, handles routing, manages keyboard/layout |
| `messages_view.dart` | Scrollable message list; owns `CustomScrollView`, loads messages in pages, triggers `MessagesService` |

## Handlers (`handlers/`)
Extracted orchestration logic used by `messages_view.dart` / `conversation_view.dart`:
- `drop_zone_manager.dart` — desktop drag-and-drop file target handling
- `message_animation_orchestrator.dart` — coordinates entrance/highlight animations for messages in the list
- `message_list_animation_config.dart` — animation timing/curve constants for the message list
- `smart_replies_manager.dart` — fetches and manages Smart Reply suggestion state

## Relationship
`ConversationView` renders `MessagesView` as its body. `MessagesView` does **not** create the controller — it receives it from the parent via `ConversationViewController`.

## Key Controllers
- `ConversationViewController` (from `lib/services/ui/chat/conversation_view_controller.dart`) — owns text field state, reply context, attachment drafts, scroll position
- `MessagesService` (tagged by chat GUID) — owns the message data and `MessageState` map

## Related
- Full widget tree overview: `../CLAUDE.md` (conversation_view)
- Message rendering: `../widgets/message/CLAUDE.md`
- Text field: `../widgets/text_field/CLAUDE.md`

## Short conversation alignment

`MessagesView` uses a top-aligned, shrink-wrapping reversed viewport under finite loose constraints. Short histories leave space below the newest message; long histories retain lazy sliver rows, the existing scroll controller and row keys. Keep Align immediately around the scroll view inside ScrollbarWrapper, whose desktop branch otherwise imposes tight height. The terminal inset still follows Scaffold header occlusion. Keyboard resize and 1,000-message laziness/scroll identity are covered in `message_chronology_update_test.dart`.

## Older-page loading presentation

Initial cached-chat prefetch stays active without adding an older-page busy row.
A depth-zero `UserScrollNotification` toward increasing offsets in the reversed
timeline records a user request for older history. Only that user-requested,
actually-fetching state displays the existing footer loader. Automatic positioning
and nested media scrolls do not switch it on. A new view starts quiet again;
there is no timer or persisted claim that server history is exhausted. Initial
empty-history loading remains its existing separate state. Real cached rows, a
held API response, a user drag and reopen are covered in the chronology tests.

A failed older-page request leaves exhaustion unknown and stops automatic
footer-triggered requests. The footer displays a failure message with an explicit
Retry action; only an outstanding request displays the loading indicator. Retry
keeps existing cached rows, and a successful empty response establishes
exhaustion. Refresh/recovery clears the view-local failure state. The chronology
tests exercise HTTP 500, receive timeout, quiet prefetch failure, repeated failed
retry and successful retry through the real ChatApi and SQLite/view paths.
Refresh/recovery also invalidates the exact outstanding view request and resets
its fetching state; a superseded response cannot settle or fail the new request.

## Loaded-window transport labels

The first recorded transport label belongs to the current loaded timeline
window, independent of server-history exhaustion. `startsLoadedHistory` follows
the absence of an older ordinary loaded message; it must not wait on the
view-local `noMoreMessages` network result. Background paging and the server
exhaustion flag retain their own behavior. Unknown real-message transport gaps
remain unknown. The held-response/reopen test verifies the label is present
with cached bubbles and that completion does not move them.

MessagesView claims its service before initial I/O and ignores completion after
disposal or ownership transfer. Full/search views release ownership on disposal;
inline composer previews explicitly use keepServiceForTransfer. Composer clients
and transfer reservations supply the lifetime across that gap. Shared ready/read
state is changed only by the current view owner. Restored views refresh after
widget disposal safely, retaining the shared controller.
