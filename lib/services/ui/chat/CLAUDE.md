# services/ui/chat/ — Chat List & Conversation State

## Files
| File | Purpose |
|------|---------|
| `chats_service.dart` | Global chat list state — the source of truth for all `ChatState` objects |
| `conversation_view_controller.dart` | Per-chat controller for the active conversation screen |

---

## ChatsService (`chats_service.dart`)

GetIt singleton. Accessed via `ChatsSvc`.

**What it owns:**
- `chatStates` — `Map<String, ChatState>` keyed by chat GUID; every `ChatState` lives here
- `_sortedChats` — ordered list of chats for the conversation list UI
- `chatListVersion` — `RxInt` that increments when sort order changes; conversation list `Obx()` watches this

**Key methods:**
- `updateChat(Chat, {override})` — merges a chat update into its `ChatState` and repositions if needed
- `getChatState(String guid)` → `ChatState?` — the standard way to get reactive state for a chat
- `setAllInactive()` — marks all chats as not active (called when navigating away)
- `getActiveChat()` → `ChatState?` — the currently open chat

**Loading:** Chats are loaded in batches of 100 (`loadChats()`). After the initial load, incremental updates come through `updateChat()`.

Committed thread-key changes emit the logical `chat_threads` DbChanges topic,
including regrouping that inserts no new chat. ChatsService projects one
consistent all-chat snapshot when that topic arrives, preserving existing state
objects, removing stored folded copies and restoring stored split copies. The
topic is not a schema table and ordinary message writes do not trigger a full
refresh. Newer requests/reset/close invalidate pending projection; live preview
changes also invalidate an in-flight snapshot. Exact stored regroup pointers
may move backwards when native origins separate again.

**Rules:**
- Never write to a `ChatState` directly from UI — always call a `ChatsService` method
- Never sort the chat list manually — call `updateChat()` and let the service reposition
- To read the chat list in a widget: `Obx(() => ChatsSvc.sortedChats)` gated on `chatListVersion`

---

## ConversationViewController (`conversation_view_controller.dart`)

GetX controller, one instance per open chat. Accessed via `cvc(chat)` helper or `Get.find<ConversationViewController>(tag: chat.guid)`.

**What it owns:**
- `pickedAttachments` — files staged for sending
- `replyToMessage` — the message being replied to
- `editing` mode flag
- `AutoScrollController` for the message list scroll position
- Media caches: sticker widgets, video players, audio players (keyed by attachment GUID)

**Key properties:**
- `isAlive` — `RxBool`; false when the view is popped. Check this before posting to the controller.
- `sendFunc` — callback registered by `SendAnimation`; call `controller.send(...)` to trigger it. The persisted row in `MessagesView` owns the sole visual transition.

**Lifecycle:** Created when a conversation opens, closed when it pops. A conversation can remain "alive" in the background when in tablet mode.

**Rule:** Never hold a direct reference to `ConversationViewController` across navigations — always re-fetch via `cvc(chat)`.

Video cache ownership ends through `invalidateVideoPlayer`, `disposeVideoPlayers`
or controller close. These remove entries before release and emit
`kVideoPlayersEvictedEvent` with the exact released `VideoController` instance.
Consumers match identity, so one attachment cannot invalidate another player.
Inline consumers return to the lazy state; fullscreen borrowers detach and offer
reload. Cache-wide release deduplicates shared controller instances.

---

## Committed latest-message content

Message/attachment invalidations refresh only affected mounted latest parents.
A child-only write can change the preview without moving the stored latest
pointer. Owner lookup handles newly arriving children and metadata-only changes;
known child IDs also cover deletion. Hydrate the unchanged current parent from
the store, including its complete child set, so authoritative removals can clear
content. Per-chat request tokens and service-lifetime invalidation prevent stale
reads from overwriting newer live pointers or publishing after reset/close.
Ordinary same-GUID DTO updates merge known content; authoritative stored-parent
refresh and explicit deletion/recovery paths can clear it. No recipient-specific
rule, guessed photo count or whole-list database reload is used.

Initial startup presentation observes `loadedFirstChatBatch`, including an empty
list, rather than waiting for `loadedAllChats`. Before the first batch, a failed
load sets `initialLoadFailure`; Home renders failure content and releases the
overlay after paint. Target conversation readiness and lock/setup/error screens
also release presentation independently of the full chat-list load.

State removal, reset and close cancel owned unread subscriptions and retire
ChatStates without disposing borrowed conversation controllers. Lazy states
reconcile initial unread counts through the accepted async store read. Initial
load/add results cannot publish across reset/close. Watcher restart cancels the
previous subscription while preserving already-admitted work in the same service
lifetime; reset/close invalidate that work.
