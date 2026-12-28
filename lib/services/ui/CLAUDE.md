# services/ui/ — UI State Services

All are GetX singletons. Shorthand getters live in `lib/services/services.dart`.

## Chat → `chat/CLAUDE.md`
- `chat/chats_service.dart` (`ChatsSvc`) — sorted chat list, unread count, `ChatState` map, active chat tracking; loads in batches of 100
- `chat/conversation_view_controller.dart` — state for the currently open conversation (text, attachments, reply, scroll position)

## Messages → `message/CLAUDE.md`
- `message/messages_service.dart` (`MessagesSvc`) — per-chat service tagged by GUID; owns `MessageState` map for granular widget reactivity. Per-message controller state now lives directly on `MessageState` (`lib/app/state/message_state.dart`) — the old `MessageWidgetController` was merged into it.

## Contacts
- `contact_service_v2.dart` (`ContactsSvcV2`) — desktop sync (requires server v42+)

## Handles & Typing
- `handle_service.dart` — owns the `HandleState` map, mirrors `handle_state.dart` reactive fields
- `typing_indicator_service.dart` — typing indicator state per chat

## Other
- `theme/themes_service.dart` (`ThemeSvc`) — theme switching, custom theme management, preset themes
- `navigator/navigator_service.dart` (`NavigationSvc`) — GetX-based app routing; always use this over `Navigator.of(context)` directly
- `attachments_service.dart` — tracks file attachments in the composer + send progress state
- `unifiedpush.dart` — push notification provider abstraction (UnifiedPush protocol)
- `cache/cache_service.dart` (`CacheSvc`) — registry of clearable in-memory caches plus per-level purge policies; `LifecycleService` purges on background and on memory pressure → `cache/CLAUDE.md`

## Key Separation Rule
`ChatState` / `MessageState` (in `lib/app/state/`) are what widgets **read**.
`ChatsService` / `MessagesService` call `updateXxxInternal()` on state — **widgets never write state directly**.

## Attachment lookup on message rendering

`AttachmentsService.getContentForRendering` keeps cached files and active
transfers immediate, but returns a Future for the last-resort missing-temp-file
directory search. `MessagesService` handles that branch and checks current
message/attachment identity before accepting it. Synchronous `getContent` callers
keep their existing contract, including the legacy fallback. Do not assume every
result is a Future or change menu/gallery callers to asynchronous values blindly.
