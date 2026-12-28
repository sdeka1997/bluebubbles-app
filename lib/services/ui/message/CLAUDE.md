# services/ui/message/ — Message State

## Files
| File | Purpose |
|------|---------|
| `messages_service.dart` | Per-chat message cache, `MessageState` map, update triggers |

Per-message widget state (parts, edits, audio) lives directly on `MessageState` (`lib/app/state/message_state.dart`) — the old standalone `MessageWidgetController` was merged into it.

---

## MessagesService (`messages_service.dart`)

One instance per chat GUID. Accessed via `MessagesSvc(chatGuid)`.

**What it owns:**
- `messageStates` — `Map<String, MessageState>` keyed by message GUID
- `messageUpdateTrigger` — `RxMap<String, int>` revision counters; widgets watch a message's entry here to know when to rebuild
- `struct` — in-memory `MessageStruct` for ordered access and range queries

**Key methods:**
- `updateMessage(Message, {String? oldGuid})` — the main write path; merges changes into `MessageState` and handles tempGuid → realGuid remapping
- `addMessages(List<Message>)` — bulk-inserts into the struct and creates `MessageState` entries
- `getMessage(String guid)` → `Message?` — fast in-memory lookup
- `getOrCreateState(Message)` → `MessageState` — lazily creates or retrieves a `MessageState` for a message
- `getOrCreateMessageState(String guid)` → `MessageState` — same but keyed by GUID
- `getMessageStateIfExists(String guid)` → `MessageState?` — non-creating lookup

**Convenience getters:**
- `mostRecentSent` — the most recently sent outgoing message
- `mostRecent` — the most recent message in the thread
- `mostRecentReceived` — the most recent incoming message

**Rules:**
- Never write `MessageState` fields directly from UI — always go through `MessagesService.updateMessage()`
- Widgets should observe `messageUpdateTrigger[guid]` in an `Obx()` to know when to re-query state
- For bulk initial load, use `addMessages()` which skips per-field update overhead

**For the full update flow**, see `docs/MESSAGE_RECEIVE_FLOW.md`.

## Reply parent availability

Live arrivals and history pages share persisted parent hydration. A parent loaded
only for quoting is held as a thread originator, not inserted into the timeline.
Late parent arrival and relation metadata invalidate dependent reply rows through
their revision counters; MessageHolder observes that revision even when its own
text/parts are unchanged. Sparse snapshots retain known reply GUID/part metadata
through both persistence and cache merges. Closing/recovery invalidates pending
hydration before it can recreate state or publish stale work.

## Older history fallback

SQLite keyset pages remain the source of displayed history after a server fetch.
Server pagination has its own raw-row offset, starts at zero (cache size cannot
prove a contiguous raw prefix), and advances by accepted response length.
Duplicate-only and hidden-only responses are progress, not exhaustion; only an
empty response ends server history. Failure retains the position for explicit
retry. Recovery, around-window replacement and close reset the scan; stale
responses cannot publish progress or enter persistence after a generation change.
This can reread cached server pages at the local boundary. The server still uses
positional pagination, so concurrent native deletions are not snapshot isolation.

## UI ownership

Each mounted view owns a callback binding. The newest drives the service; its
release restores the preceding live view. Final owning views force registry
release only after all views/clients finish. Composer fields retain explicit
clients, release on recipient change/cancel and reserve transfer before draft
setter awaits. Receiver attachment consumes the reservation; navigation/write
errors cancel it without hiding the error. Content reload resets data/generation
while preserving registry and live bindings. Explicit close clears all ownership.
