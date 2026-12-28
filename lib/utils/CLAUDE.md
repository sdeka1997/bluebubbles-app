# lib/utils/ — Low-Level Pure Utilities

No business logic. No service dependencies. No GetX.

## Logger (`logger/`)
- `logger.dart` — `Logger.debug/info/warn/error(msg, tag: 'Tag')` — **always use this, never `print()`**
- `task_logger.dart` — task-scoped logging with start/complete/fail lifecycle
- `outputs/debug_console_output.dart` — console sink
- `outputs/rotating_file_output.dart` — rotating file sink implementation
- `outputs/file_output_wrapper.dart` — wraps `rotating_file_output.dart`, strips ANSI codes before writing
- `outputs/log_stream_output.dart` — stream sink (consumed by in-app log viewer)

## Color Engine (`color_engine/`) → `color_engine/CLAUDE.md`
Advanced color space math for theme generation — not for direct use in widgets.

## Parsers (`parsers/event_payload/`)
- `api_payload_parser.dart` — deserializes server API event envelopes into typed objects

## Standalone Utils
- `composer_editor_diagnostics.dart` — numeric-only sparse native editor ring, exported separately from v2 composer samples
- `string_utils.dart` — string manipulation (trim, case conversion, etc.)
- `file_utils.dart` — file I/O wrappers (copy, delete, exists)
- `crypto_utils.dart` — hashing and encryption
- `emoji.dart` — emoji data and character utilities
- `emoticons.dart` — text emoticon → emoji conversion table
- `share.dart` — system share sheet wrapper
- `startup_timeline.dart` — `StartupTimeline.mark(step)`: launch/chat-list/sync timeline in logcat under `BBTIME` (Android only), read by the phone timing scripts
- `window_effects.dart` — desktop window transparency (Mica, acrylic) via `flutter_acrylic`
- `media_kit_hot_restart_fix.dart` / `media_kit_hot_restart_fix_web.dart` — workaround for `media_kit` player state surviving Flutter hot restart

`startup_presentation.dart` is a platform presentation coordinator without service
dependencies: usable content → after-frame callback → native overlay removal
acknowledgment. Activity epochs fence old frames/acknowledgments and focus
waiters follow the current epoch. It imposes no animation-duration delay.
`target_message_export.dart` requires the compile-time `BB_MESSAGE_DIAGNOSTICS`
opt-in for ordinary thread-header controls; supplying targets alone is insufficient.

## Always-on performance evidence

`performance_diagnostics.dart` owns a numeric-only,128-event pending ring and
at most64 active anonymous operation tokens. Frame callbacks aggregate counters;
no per-frame disk writes or payload/identifier strings enter this recorder.
`services/backend/lifecycle/performance_monitor.dart` installs the normal main
UI frame/lifecycle/heartbeat hooks and async retained storage. Its versioned
schema and data are included by ordinary log export independently of log level.
