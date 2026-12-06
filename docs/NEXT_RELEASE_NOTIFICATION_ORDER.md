# Queued for next release: notification action order

Status: local changes only; include in the next normal release. Do not publish a separate release for this change.

Approved order: **Reply · Mark As Read · Archive** (left to right).
- Reordered Android notification drawer and wearable action additions only.
- Updated Notification Actions settings text to match.
- No action semantics, seq77 editor diagnostics, version, or release configuration changes.

Base on Air: `877b82aa70` (seq78 Archive implementation). Halo already had the seq78 mirror changes; those and unrelated audit files were preserved.

Verification on Air (`~/BlueBubbles-Alpha-Build/experiments/seq1`):
- RED: updated order source-contract test failed as expected: expected 2 matching action sequences, actual 0.
- GREEN: `flutter test --no-pub test/services/backend/java_dart_interop/archive_notification_test.dart test/services/backend/java_dart_interop/notification_delete_callers_test.dart --reporter expanded` — 7 tests passed.
- `git diff --check` passed.

The order regression checks Kotlin source and settings copy, not Android device rendering. No phone/server actions, APK build, release build, publication, or installation performed. Full suite and native/device validation not run for this bounded order-only change.
