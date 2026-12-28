# services/backend/lifecycle/ — App Lifecycle Service

## File
`lifecycle_service.dart` — `AppLifecycleService` (registered with GetIt)

## Responsibilities
- Listens to Flutter `AppLifecycleState` changes (resumed, paused, detached, inactive)
- On **resume**: reconnects socket, triggers incremental sync, refreshes contact sync state
- On **pause**: records last-active timestamp, optionally disconnects socket (configurable), drains the global isolate (Android), and purges rebuildable caches via `CacheSvc.onAppBackgrounded()` (mobile)
- On **memory pressure** (`didHaveMemoryPressure`): `CacheSvc.onMemoryPressure()` — aggressive purge unless the signal is the echo of an engine purge the cache service requested itself
- Drives the `isActive` flag on `ChatState` for the currently open conversation

## Usage
Initialized at startup via `StartupTasks`. Do not instantiate; access via `GetIt.I<AppLifecycleService>()` if needed.

## Related
- Socket reconnect: `lib/services/network/socket_service.dart`
- Incremental sync trigger: `lib/services/backend/sync/incremental_sync_manager.dart`
- Android foreground service: `lib/helpers/backend/foreground_service_helpers.dart`

## Performance diagnostics (normal release)

`performance_monitor.dart` observes the main application UI (not headless or
bubble engines), with display-budget frame summaries, event-loop lag,15-second
RSS/image-cache samples, lifecycle and memory-pressure events. Five-second async
flushes retain eight1MiB segments in `logs/performance`; a small atomic cursor
preserves rotation across app restarts. `performance_log_store.dart` serializes
writes/snapshot/clear operations and invalidates pre-clear work. Storage failure
is contained and counted in the export schema health data. Ordinary log export
includes this history even with normal verbosity; Clear Logs clears it too.

Chat open/close, scrolling, local/chunk history, attachment lookup, foreground
send admission and actual send-transport response timing use fixed numeric
operation categories. No chat IDs, message content, attachment names or paths
are diagnostic payloads. Retention is bounded by bytes, not a guaranteed number
of days. The newest unflushed seconds can be lost on abrupt process death; an
indefinitely blocked/killed process does not produce a retrospective stack trace.
