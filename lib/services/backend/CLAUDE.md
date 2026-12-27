# services/backend/ — Server Interaction

## Request Pattern
Each resource has an interface and a concrete action file → `interfaces/CLAUDE.md` + `actions/CLAUDE.md`
- `interfaces/chat_interface.dart` → `actions/chat_actions.dart`
- `interfaces/message_interface.dart` → `actions/message_actions.dart`
- (same for: app, attachment, contact_v2, handle, image, log, prefs, send_message, server, sync, test)

## Sync System (`sync/`) → `sync/CLAUDE.md`
- `sync_service.dart` — coordinator
- `full_sync_manager.dart` — initial full data sync
- `incremental_sync_manager.dart` — delta updates
- `handle_sync_manager.dart` — contact handle sync

## Outgoing Message Handler
- `outgoing_message_handler.dart` — `OutgoingMessageHandler` / `OutgoingMsgHandler` GetIt getter
- Owns the complete outbound send pipeline: serial queue, `_buildOutgoingMessages` / `_persistOutgoingMessages` / `prepAttachment`, HTTP + socket race via `_sendWithRace()`, send-progress trackers, GUID swap (`_matchMessageWithExisting()`), and error marking

## Incoming Message Handler
- `incoming_message_handler.dart` — `IncomingMessageHandler` / `IncomingMsgHandler` GetIt getter
- Owns the inbound message pipeline: FIFO queue, configurable concurrency, per-GUID serialization, deduplication, chat hydration, DB write, notification dispatch, and UI reactivity

## Other Key Files
- `settings/` — `SettingsService` + `SharedPreferencesService` → `settings/CLAUDE.md`
- `notifications/notifications_service.dart` — local notification dispatch
- `java_dart_interop/` — Android method channel bridge → `java_dart_interop/CLAUDE.md`
- `lifecycle/` — foreground/background lifecycle → `lifecycle/CLAUDE.md`
- `filesystem/` — file I/O, attachment path resolution → `filesystem/CLAUDE.md`
- `setup/` — first-run server connection orchestration → `setup/CLAUDE.md`
- `web/listeners.dart` — web-platform socket listeners (exported from `services.dart`)
- `descriptors/attachment_query_descriptor.dart` — typed query descriptor for attachment lookups

## Attachment cancellation

Single-file and multipart sends share exact-parent cancellation ownership in
OutgoingMessageHandler and SendMessageActions. The interface dispatches
`cancelAttachmentMessage` to the isolate. A cancellation never targets a global
latest token. Remove tokens only for the settling operation; unknown or late
cancellation is a no-op. Preserve queued-message cancellation before dispatch.
`attachment_cancellation_contract_test.dart` exercises preparation through the
actual HTTP request token, without live requests.

## Multipart acceptance identity

When a native snapshot wins before HTTP confirmation, the echoed `tempGuid`
establishes the exact temporary-to-permanent parent alias. Local preparation
timestamps and bodies are not alias witnesses. Exact source-slot membership,
outgoing direction, live parent and same shown-chat checks still
apply transactionally. Missing or mismatched identity does not authorize a
merge. A local reconciliation exception after an HTTP success is ambiguous,
never a terminal transport failure or a failure-notification trigger.

Permanent native attachment identities may already belong to another legitimate
message. Add the confirmed association without stealing that message's link;
another parent's asset alone cannot substitute for a missing local upload slot.
Move staged multipart files to their permanent paths before publishing local
completion, because consumers resolve those paths immediately.

`multipart_echo_race_test.dart` exercises both arrival orders through real
upload/send actions, sync, SQLite, the mounted viewer cache and synthetic
file-backed reopen, with negative confirmation-identity controls.
